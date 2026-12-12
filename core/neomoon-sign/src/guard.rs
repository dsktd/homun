//! The signer answers only while no container can make input on the desktop. A client of the
//! compositor's own Wayland socket may bind the virtual pointer and hold Allow, so the containers
//! get a filtered socket (`lib/wayland.nu`, `core/neomoon-wayland`). The signer checks that for
//! itself, before every popup, and refuses when it does not hold: the opt-out is set in the host
//! config, or the containers' socket offers a privileged global (the doctor row
//! `neomoon.wayland`, done here on the host). Anything it cannot read counts as not holding.

use std::io;
use std::io::Read;
use std::io::Write;
use std::os::unix::fs::MetadataExt;
use std::os::unix::net::UnixStream;
use std::path::Path;
use std::path::PathBuf;
use std::time::Duration;

use serde_json::Value;

/// The globals no container may reach: the list of the doctor row `neomoon.wayland`.
pub const PRIVILEGED: [&str; 8] = [
    "zwlr_virtual_pointer_manager_v1",
    "zwp_virtual_keyboard_manager_v1",
    "zwlr_screencopy_manager_v1",
    "ext_image_copy_capture_manager_v1",
    "zwp_input_method_manager_v2",
    "wp_security_context_manager_v1",
    // With these a client draws over the signer's popup or the whole screen. niri and sway hide
    // both from a security context, as they do the ones above.
    "zwlr_layer_shell_v1",
    "ext_session_lock_manager_v1",
];
/// The most a registry listing may send (bytes).
const LISTING_MAX: usize = 1 << 20;

/// The paths the check reads.
pub struct Paths {
    /// The host config (`lib/hostcfg.nu`).
    pub config: PathBuf,
    /// The socket the containers mount (`wayland-0` of `claude-wayland.d`).
    pub containers: PathBuf,
    /// The compositor's own socket, when known.
    pub compositor: Option<PathBuf>,
}

impl Paths {
    /// From the environment, as the launcher finds them: `NEOMOON_CONFIG`, else
    /// `~/.config/claude/config.json`; `$XDG_RUNTIME_DIR/claude-wayland.d/wayland-0`;
    /// `WAYLAND_DISPLAY`. None without a runtime directory or a home. (The old name of the config
    /// variable is not read: under an opt-out it hides, the socket itself still fails the check.)
    pub fn from_env(env: &dyn Fn(&str) -> Option<String>) -> Option<Self> {
        let var = |k: &str| env(k).filter(|v| !v.is_empty());
        let runtime = PathBuf::from(var("XDG_RUNTIME_DIR")?);
        let config = match var("NEOMOON_CONFIG") {
            Some(file) => PathBuf::from(file),
            None => PathBuf::from(var("HOME")?).join(".config/claude/config.json"),
        };
        Some(Self {
            config,
            containers: runtime.join("claude-wayland.d/wayland-0"),
            compositor: var("WAYLAND_DISPLAY").map(|name| runtime.join(name)),
        })
    }
}

/// Whether the host config at `file` sets the opt-out `wayland_unfiltered`. No file is no
/// opt-out; a file that cannot be read or is not a JSON object is an error.
pub fn opted_out(file: &Path) -> Result<bool, String> {
    let text = match std::fs::read_to_string(file) {
        Ok(text) => text,
        Err(e) if e.kind() == io::ErrorKind::NotFound => return Ok(false),
        Err(e) => return Err(format!("cannot read {}: {e}", file.display())),
    };
    match serde_json::from_str::<Value>(&text) {
        Ok(Value::Object(map)) => Ok(!matches!(map.get("wayland_unfiltered"), None | Some(Value::Null | Value::Bool(false)))),
        _ => Err(format!("{} is not a JSON object", file.display())),
    }
}

/// The interfaces the Wayland socket at `socket` offers: the registry only, no surface.
pub fn globals(socket: &Path) -> io::Result<Vec<String>> {
    const DISPLAY: u32 = 1;
    const REGISTRY: u32 = 2;
    const DONE: u32 = 3;
    let request = |opcode: u32, new_id: u32| [DISPLAY, 12 << 16 | opcode, new_id].map(u32::to_ne_bytes).concat();
    let mut stream = UnixStream::connect(socket)?;
    stream.set_read_timeout(Some(Duration::from_secs(5)))?;
    stream.set_write_timeout(Some(Duration::from_secs(5)))?;
    // wl_display.get_registry, then wl_display.sync: its callback ends the list
    stream.write_all(&[request(1, REGISTRY), request(0, DONE)].concat())?;
    let bad = |why: &str| io::Error::new(io::ErrorKind::InvalidData, why.to_string());
    let word = |bytes: &[u8], at: usize| bytes.get(at..at + 4).map(|b| u32::from_ne_bytes([b[0], b[1], b[2], b[3]]));
    let mut names = Vec::new();
    let mut read = 0;
    loop {
        let mut head = [0u8; 8];
        stream.read_exact(&mut head)?;
        let (object, info) = (word(&head, 0).unwrap_or(0), word(&head, 4).unwrap_or(0));
        let (opcode, size) = (info & 0xffff, (info >> 16) as usize);
        read += size;
        if size < 8 || read > LISTING_MAX {
            return Err(bad("not a Wayland registry listing"));
        }
        let mut body = vec![0u8; size - 8];
        stream.read_exact(&mut body)?;
        match (object, opcode) {
            (DONE, _) => return Ok(names),
            (DISPLAY, 0) => return Err(bad("the compositor answered with a protocol error")),
            (REGISTRY, 0) => {
                let length = word(&body, 4).ok_or_else(|| bad("a short global"))? as usize;
                let name = body.get(8..(8 + length).saturating_sub(1)).ok_or_else(|| bad("a short global"))?;
                names.push(String::from_utf8_lossy(name).into_owned());
            }
            _ => {}
        }
    }
}

/// Why the signer must not answer now, if it must not.
pub fn refusal(paths: &Paths) -> Option<String> {
    match opted_out(&paths.config) {
        Ok(false) => {}
        Ok(true) => {
            return Some(format!(
                "wayland_unfiltered is set in {}: the containers hold the compositor's own Wayland socket and can make input",
                paths.config.display()
            ));
        }
        Err(why) => return Some(format!("{why}: cannot tell whether wayland_unfiltered is set")),
    }
    let socket = &paths.containers;
    let Ok(theirs) = std::fs::metadata(socket) else {
        // No socket: the containers have no display at all.
        return None;
    };
    let own = paths.compositor.as_ref().and_then(|p| std::fs::metadata(p).ok());
    if own.is_some_and(|own| (own.dev(), own.ino()) == (theirs.dev(), theirs.ino())) {
        return Some(format!("{} is the compositor's own Wayland socket, not a filtered one", socket.display()));
    }
    match globals(socket) {
        Ok(names) => {
            let open: Vec<&str> = names.iter().map(String::as_str).filter(|n| PRIVILEGED.contains(n)).collect();
            (!open.is_empty()).then(|| {
                format!(
                    "the containers' Wayland socket {} is unfiltered: a container can make input and read the screen ({})",
                    socket.display(),
                    open.join(", ")
                )
            })
        }
        // Nobody listens there: the containers have no display.
        Err(e) if e.kind() == io::ErrorKind::ConnectionRefused => None,
        Err(e) => Some(format!("cannot check the containers' Wayland socket {}: {e}", socket.display())),
    }
}

#[cfg(test)]
mod test {
    use std::fs;
    use std::os::unix::net::UnixListener;

    use super::*;

    fn dir(name: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!("sign-guard-{name}-{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).unwrap();
        dir
    }

    /// A compositor that offers `names` at `socket`, for `clients` connections.
    fn compositor(
        socket: &Path,
        names: &[&str],
        clients: usize,
    ) {
        let listener = UnixListener::bind(socket).unwrap();
        let names: Vec<String> = names.iter().map(|n| n.to_string()).collect();
        std::thread::spawn(move || {
            for mut stream in listener.incoming().flatten().take(clients) {
                let mut requests = [0u8; 24];
                stream.read_exact(&mut requests).unwrap();
                let mut out = Vec::new();
                for (i, name) in names.iter().enumerate() {
                    let padded = (name.len() + 1).div_ceil(4) * 4;
                    let size = 8 + 4 + 4 + padded + 4;
                    for w in [2u32, (size as u32) << 16, i as u32 + 1, name.len() as u32 + 1] {
                        out.extend(w.to_ne_bytes());
                    }
                    out.extend(name.bytes());
                    out.extend(std::iter::repeat_n(0u8, padded - name.len()));
                    out.extend(1u32.to_ne_bytes());
                }
                for w in [3u32, 12 << 16, 0] {
                    out.extend(w.to_ne_bytes());
                }
                stream.write_all(&out).unwrap();
            }
        });
    }

    fn paths(dir: &Path) -> Paths {
        Paths { config: dir.join("config.json"), containers: dir.join("wayland-0"), compositor: Some(dir.join("wayland-1")) }
    }

    #[test]
    fn test_a_filtered_socket_or_none_is_fine() {
        let d = dir("ok");
        assert_eq!(refusal(&paths(&d)), None, "no config, no socket");
        fs::write(d.join("config.json"), r#"{"wayland_unfiltered": false, "gpu": true}"#).unwrap();
        compositor(&d.join("wayland-0"), &["wl_compositor", "wl_shm", "xdg_wm_base", "wl_seat"], 2);
        assert_eq!(globals(&d.join("wayland-0")).unwrap(), ["wl_compositor", "wl_shm", "xdg_wm_base", "wl_seat"]);
        assert_eq!(refusal(&paths(&d)), None);
    }

    #[test]
    fn threat_the_opt_out_stops_the_signer() {
        let d = dir("optout");
        for (config, refused) in [
            (r#"{"wayland_unfiltered": true}"#, true),
            (r#"{"wayland_unfiltered": "yes"}"#, true),
            (r#"{"wayland_unfiltered": 1}"#, true),
            (r#"{"wayland_unfiltered": null}"#, false),
            (r#"{}"#, false),
            // A config that cannot be understood is not taken for "filtered".
            (r#"{"wayland_unfiltered": tru"#, true),
            (r#"[]"#, true),
            ("", true),
        ] {
            fs::write(d.join("config.json"), config).unwrap();
            assert_eq!(refusal(&paths(&d)).is_some(), refused, "{config}");
        }
        fs::write(d.join("config.json"), r#"{"wayland_unfiltered": true}"#).unwrap();
        assert!(refusal(&paths(&d)).unwrap().contains("wayland_unfiltered is set"));
    }

    #[test]
    fn threat_a_socket_with_a_privileged_global_stops_the_signer() {
        for global in PRIVILEGED {
            let d = dir(global);
            compositor(&d.join("wayland-0"), &["wl_compositor", global, "wl_seat"], 1);
            let why = refusal(&paths(&d)).expect(global);
            assert!(why.contains("unfiltered") && why.contains(global), "{why}");
        }
    }

    #[test]
    fn threat_the_compositors_own_socket_stops_the_signer() {
        // What an older launcher or the opt-out leaves: a hard link to the compositor's socket.
        let d = dir("link");
        compositor(&d.join("wayland-1"), &["wl_compositor"], 0);
        fs::hard_link(d.join("wayland-1"), d.join("wayland-0")).unwrap();
        assert!(refusal(&paths(&d)).unwrap().contains("the compositor's own"));
    }

    #[test]
    fn threat_a_socket_that_cannot_be_checked_stops_the_signer() {
        // Something that is not a compositor answers.
        let d = dir("garbage");
        let listener = UnixListener::bind(d.join("wayland-0")).unwrap();
        std::thread::spawn(move || {
            let (mut stream, _) = listener.accept().unwrap();
            stream.write_all(&[0xff; 64]).unwrap();
        });
        assert!(refusal(&paths(&d)).unwrap().contains("cannot check"));
        // A file that is not a socket.
        let d = dir("file");
        fs::write(d.join("wayland-0"), "").unwrap();
        let why = refusal(&paths(&d));
        assert!(why.is_none() || why.unwrap().contains("cannot check"), "refused connection or an error");
        // A socket nobody listens on gives the containers nothing: fine.
        let d = dir("dead");
        drop(UnixListener::bind(d.join("wayland-0")).unwrap());
        assert_eq!(refusal(&paths(&d)), None);
    }

    #[test]
    fn test_paths_follow_the_environment() {
        let env = |k: &str| match k {
            "XDG_RUNTIME_DIR" => Some("/run/user/1000".to_string()),
            "HOME" => Some("/home/u".to_string()),
            "WAYLAND_DISPLAY" => Some("wayland-1".to_string()),
            _ => None,
        };
        let p = Paths::from_env(&env).unwrap();
        assert_eq!(p.config, Path::new("/home/u/.config/claude/config.json"));
        assert_eq!(p.containers, Path::new("/run/user/1000/claude-wayland.d/wayland-0"));
        assert_eq!(p.compositor.as_deref(), Some(Path::new("/run/user/1000/wayland-1")));
        assert_eq!(Paths::from_env(&|k| (k == "NEOMOON_CONFIG").then(|| "/c.json".to_string())).map(|p| p.config), None);
        assert!(Paths::from_env(&|_| None).is_none(), "no runtime directory: nothing can be checked");
    }
}
