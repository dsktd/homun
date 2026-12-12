//! File access that does not follow a planted symlink. The editor container and other roles can
//! write into the directories the session broker uses, and rootless Podman maps their root to the
//! owner's uid, so file modes do not stop a symlink planted where the broker writes or reads.

use std::ffi::CString;
use std::fs::File;
use std::io::Write;
use std::os::fd::AsRawFd;
use std::os::fd::FromRawFd;
use std::os::fd::OwnedFd;
use std::os::unix::ffi::OsStrExt;
use std::path::Path;
use std::sync::atomic::AtomicU64;
use std::sync::atomic::Ordering;

fn c(p: &std::ffi::OsStr) -> std::io::Result<CString> {
    CString::new(p.as_bytes()).map_err(|_| std::io::Error::other("a NUL in the path"))
}

fn check(n: libc::c_int) -> std::io::Result<libc::c_int> {
    if n < 0 { Err(std::io::Error::last_os_error()) } else { Ok(n) }
}

/// The directory of `path` as an fd, refusing a symlink in its place.
fn parent_fd(path: &Path) -> std::io::Result<OwnedFd> {
    let dir = path.parent().filter(|p| !p.as_os_str().is_empty()).unwrap_or(Path::new("."));
    let dir = c(dir.as_os_str())?;
    // SAFETY: open(2) on a NUL-terminated path.
    let fd = check(unsafe { libc::open(dir.as_ptr(), libc::O_RDONLY | libc::O_DIRECTORY | libc::O_NOFOLLOW | libc::O_CLOEXEC) })?;
    // SAFETY: a fresh fd that nothing else owns.
    Ok(unsafe { OwnedFd::from_raw_fd(fd) })
}

fn name_of(path: &Path) -> std::io::Result<CString> {
    c(path.file_name().ok_or_else(|| std::io::Error::other("no file name"))?)
}

fn open_at(
    dir: &OwnedFd,
    name: &CString,
    flags: libc::c_int,
    mode: u32,
) -> std::io::Result<File> {
    // SAFETY: openat(2) on a live dir fd and a NUL-terminated name.
    let fd = check(unsafe { libc::openat(dir.as_raw_fd(), name.as_ptr(), flags | libc::O_NOFOLLOW | libc::O_CLOEXEC, mode) })?;
    // SAFETY: a fresh fd that nothing else owns.
    Ok(unsafe { File::from_raw_fd(fd) })
}

/// Replace `path` with `text`: a fresh exclusive temp file in the same directory, then `renameat`.
/// A symlink at the temp name, at `path` or as its directory is never followed. `mode` is the
/// file's mode, before the umask.
pub fn write_atomic_mode(
    path: &Path,
    text: &str,
    mode: u32,
) -> std::io::Result<()> {
    static COUNT: AtomicU64 = AtomicU64::new(0);
    let dir = parent_fd(path)?;
    let name = name_of(path)?;
    let temp = c(std::ffi::OsStr::new(&format!(
        ".{}.{}.{}.tmp",
        path.file_name().unwrap_or_default().to_string_lossy(),
        std::process::id(),
        COUNT.fetch_add(1, Ordering::Relaxed)
    )))?;
    let mut file = open_at(&dir, &temp, libc::O_WRONLY | libc::O_CREAT | libc::O_EXCL, mode)?;
    let put = file.write_all(text.as_bytes()).and_then(|()| file.flush());
    drop(file);
    // SAFETY: renameat(2) of two names inside one live dir fd.
    let moved = put.and_then(|()| check(unsafe { libc::renameat(dir.as_raw_fd(), temp.as_ptr(), dir.as_raw_fd(), name.as_ptr()) }).map(drop));
    if moved.is_err() {
        // SAFETY: unlinkat(2) of our own temp name.
        unsafe { libc::unlinkat(dir.as_raw_fd(), temp.as_ptr(), 0) };
    }
    moved
}

/// `write_atomic_mode` with the private mode, 0600.
pub fn write_atomic(
    path: &Path,
    text: &str,
) -> std::io::Result<()> {
    write_atomic_mode(path, text, 0o600)
}

/// Open `path` for appending (created 0600 when missing); a symlink or a non-regular file is refused.
pub fn open_append(path: &Path) -> std::io::Result<File> {
    let dir = parent_fd(path)?;
    let file = open_at(&dir, &name_of(path)?, libc::O_WRONLY | libc::O_APPEND | libc::O_CREAT | libc::O_NONBLOCK, 0o600)?;
    if !file.metadata()?.is_file() {
        return Err(std::io::Error::other("not a regular file"));
    }
    Ok(file)
}

/// Open `path` for reading: no symlink, no blocking on a FIFO, a regular file only.
pub fn open_read(path: &Path) -> std::io::Result<File> {
    let dir = parent_fd(path)?;
    let file = open_at(&dir, &name_of(path)?, libc::O_RDONLY | libc::O_NONBLOCK, 0)?;
    if !file.metadata()?.is_file() {
        return Err(std::io::Error::other("not a regular file"));
    }
    Ok(file)
}

/// The first `max` bytes of the regular file at `path`, read without following a symlink.
pub fn read_bounded(
    path: &Path,
    max: u64,
) -> std::io::Result<Vec<u8>> {
    use std::io::Read;
    let mut out = Vec::new();
    open_read(path)?.take(max).read_to_end(&mut out)?;
    Ok(out)
}

/// The last byte of the regular file at `path`, if it has one.
pub fn last_byte(path: &Path) -> std::io::Result<Option<u8>> {
    use std::io::Read;
    use std::io::Seek;
    let mut file = open_read(path)?;
    if file.metadata()?.len() == 0 {
        return Ok(None);
    }
    file.seek(std::io::SeekFrom::End(-1))?;
    let mut b = [0u8; 1];
    file.read_exact(&mut b)?;
    Ok(Some(b[0]))
}

/// Move `from` over `to`, two names in one directory, through the directory's fd.
pub fn rename_in_dir(
    from: &Path,
    to: &Path,
) -> std::io::Result<()> {
    let dir = parent_fd(from)?;
    let (a, b) = (name_of(from)?, name_of(to)?);
    // SAFETY: renameat(2) of two names inside one live dir fd.
    check(unsafe { libc::renameat(dir.as_raw_fd(), a.as_ptr(), dir.as_raw_fd(), b.as_ptr()) }).map(drop)
}

/// One read of `next_line`.
#[derive(Debug, PartialEq)]
pub enum Line {
    Eof,
    /// A line longer than the cap: it was skipped up to its newline, never held in memory.
    Long,
    /// A line with its newline (if it had one).
    Text(Vec<u8>),
}

/// The next line of `reader`, at most `max` bytes held at a time.
pub fn next_line(
    reader: &mut impl std::io::BufRead,
    max: usize,
) -> std::io::Result<Line> {
    let mut buf = Vec::new();
    let (mut long, mut any) = (false, false);
    loop {
        let chunk = reader.fill_buf()?;
        if chunk.is_empty() {
            break;
        }
        any = true;
        let (take, done) = chunk.iter().position(|b| *b == b'\n').map_or((chunk.len(), false), |i| (i + 1, true));
        if !long {
            if buf.len() + take > max + 1 {
                long = true;
                buf.clear();
            } else {
                buf.extend_from_slice(&chunk[..take]);
            }
        }
        reader.consume(take);
        if done {
            break;
        }
    }
    Ok(match (any, long) {
        (false, _) => Line::Eof,
        (true, true) => Line::Long,
        (true, false) => Line::Text(buf),
    })
}

#[cfg(test)]
pub mod tests {
    use super::*;
    use std::fs;
    use std::os::unix::fs::symlink;

    pub fn scratch(name: &str) -> std::path::PathBuf {
        let dir = std::env::temp_dir().join(format!("safe-test-{}-{name}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).unwrap();
        dir
    }

    #[test]
    fn next_line_skips_a_long_line_and_goes_on() {
        let mut r = std::io::BufReader::with_capacity(4, &b"ab\nxxxxxxxxxxxxxxxxxxxx\ncd"[..]);
        assert_eq!(next_line(&mut r, 8).unwrap(), Line::Text(b"ab\n".to_vec()));
        assert_eq!(next_line(&mut r, 8).unwrap(), Line::Long);
        assert_eq!(next_line(&mut r, 8).unwrap(), Line::Text(b"cd".to_vec()));
        assert_eq!(next_line(&mut r, 8).unwrap(), Line::Eof);
    }

    #[test]
    fn read_refuses_a_symlink_a_fifo_and_caps_the_size() {
        let dir = scratch("read");
        let real = dir.join("real");
        fs::write(&real, "0123456789").unwrap();
        symlink(&real, dir.join("link")).unwrap();
        assert!(read_bounded(&dir.join("link"), 100).is_err());
        let fifo = dir.join("fifo");
        let c = CString::new(fifo.to_str().unwrap()).unwrap();
        assert_eq!(unsafe { libc::mkfifo(c.as_ptr(), 0o600) }, 0);
        assert!(read_bounded(&fifo, 100).is_err());
        assert_eq!(read_bounded(&real, 4).unwrap(), b"0123");
    }

    #[test]
    fn write_atomic_ignores_a_symlink_at_the_old_temp_name() {
        let dir = scratch("tmp");
        let victim = dir.join("victim");
        fs::write(&victim, "mine").unwrap();
        symlink(&victim, dir.join("live.json.tmp")).unwrap();
        write_atomic(&dir.join("live.json"), "new").unwrap();
        assert_eq!(fs::read_to_string(&victim).unwrap(), "mine");
        assert_eq!(fs::read_to_string(dir.join("live.json")).unwrap(), "new");
    }

    #[test]
    fn write_atomic_replaces_a_symlink_at_the_target_without_writing_through() {
        let dir = scratch("target");
        let victim = dir.join("victim");
        fs::write(&victim, "mine").unwrap();
        symlink(&victim, dir.join("live.json")).unwrap();
        write_atomic(&dir.join("live.json"), "new").unwrap();
        assert_eq!(fs::read_to_string(&victim).unwrap(), "mine");
        assert_eq!(fs::read_to_string(dir.join("live.json")).unwrap(), "new");
    }

    #[test]
    fn write_atomic_refuses_a_symlinked_directory() {
        let dir = scratch("dir");
        let elsewhere = scratch("elsewhere");
        symlink(&elsewhere, dir.join("requests")).unwrap();
        assert!(write_atomic(&dir.join("requests/card.json"), "x").is_err());
        assert!(!elsewhere.join("card.json").exists());
    }
}
