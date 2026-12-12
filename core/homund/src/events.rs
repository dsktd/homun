//! `homund events emit|read|cursor`: Neomoon's event log, `bus/events/cockpit.jsonl`, one
//! line `{seq, ts, src, kind, key, data}` per event. Only homund appends (under the journal's
//! lock); it assigns a monotonic `seq`, persisted in `bus/events/seq` before the line is
//! appended, so a crash between the two leaves a gap, never a reused number. Delivery is
//! at-least-once: a consumer keeps the last seq it handled (`bus/events/cursors/<consumer>`)
//! and handles a seq twice harmlessly.
//!
//! A read is by seq (`since`), over the rotated files and the current one, all under the lock,
//! so a rotation never loses a line to a reader. It parses only the files whose last line is
//! past `since` (seqs grow with the files' order): a week of rotated files held every reader,
//! and the task store's writers behind them, for a second per read. A rotated file is kept until every registered
//! cursor has passed its last seq, or until it is older than the max age (7 days).

use std::path::Path;
use std::path::PathBuf;
use std::process::ExitCode;
use std::time::Duration;
use std::time::SystemTime;

use anyhow::Result;
use anyhow::bail;
use serde_json::Value;
use serde_json::json;

use crate::journal::Journal;
use crate::session::write_atomic_mode;

const MAX_AGE: Duration = Duration::from_secs(7 * 24 * 3600);

pub fn dir() -> PathBuf {
    let root = crate::env2::env2("NEOMOON_BUS_DIR", "HOMUN_BUS_DIR").map_or_else(
        || PathBuf::from(std::env::var_os("HOME").unwrap_or_default()).join("claude/.services/bus"),
        PathBuf::from,
    );
    root.join("events")
}

pub struct Events {
    pub journal: Journal,
    pub max_age: Duration,
}

impl Events {
    pub fn open(dir: impl Into<PathBuf>) -> Result<Events> {
        let dir = dir.into();
        std::fs::create_dir_all(dir.join("cursors"))?;

        Ok(Events {
            journal: Journal {
                dir,
                stem: "cockpit".into(),
                rotate_at: 1 << 20,
            },
            max_age: MAX_AGE,
        })
    }

    fn seq_file(&self) -> PathBuf {
        self.journal.dir.join("seq")
    }

    /// Rotated files, oldest first by modification time.
    fn rotated(&self) -> Vec<PathBuf> {
        let prefix = format!("{}.", self.journal.stem);
        let mut files: Vec<(SystemTime, PathBuf)> = std::fs::read_dir(&self.journal.dir)
            .into_iter()
            .flatten()
            .flatten()
            .filter(|e| {
                let name = e.file_name().to_string_lossy().into_owned();
                name.starts_with(&prefix)
                    && name.ends_with(".jsonl")
                    && e.path() != self.journal.path()
            })
            .filter_map(|e| Some((e.metadata().ok()?.modified().ok()?, e.path())))
            .collect();
        files.sort();

        files.into_iter().map(|(_, p)| p).collect()
    }

    fn parse(path: &Path) -> Vec<Value> {
        std::fs::read_to_string(path)
            .unwrap_or_default()
            .lines()
            .filter_map(|l| serde_json::from_str::<Value>(l).ok())
            .filter(|v| v["seq"].is_u64())
            .collect()
    }

    /// The seq of the last line of `path` that has one, read from its end; None when it has none.
    fn tail_seq(path: &Path) -> Option<u64> {
        use std::io::Read;
        use std::io::Seek;

        let mut file = std::fs::File::open(path).ok()?;
        let len = file.metadata().ok()?.len();
        let mut back = 64 * 1024;
        loop {
            let start = len.saturating_sub(back);
            file.seek(std::io::SeekFrom::Start(start)).ok()?;
            let mut buf = Vec::new();
            file.read_to_end(&mut buf).ok()?;
            let text = String::from_utf8_lossy(&buf);
            // the first line of a window that does not start the file may be cut
            let lines = text.lines().skip(usize::from(start > 0));
            if let Some(seq) = lines.filter_map(|l| serde_json::from_str::<Value>(l).ok()?["seq"].as_u64()).last() {
                return Some(seq);
            }
            if start == 0 {
                return None;
            }
            back *= 4;
        }
    }

    /// The highest seq on disk: the seq file, or the newest line when that file is lost.
    fn last_seq(&self) -> u64 {
        let stored = std::fs::read_to_string(self.seq_file())
            .ok()
            .and_then(|t| t.trim().parse().ok())
            .unwrap_or(0);
        let on_disk = std::iter::once(self.journal.path())
            .chain(self.rotated().into_iter().rev())
            .find_map(|p| Self::tail_seq(&p))
            .unwrap_or(0);

        stored.max(on_disk)
    }

    /// Append an event and return its seq.
    pub fn emit(
        &self,
        src: &str,
        kind: &str,
        key: &str,
        data: Value,
    ) -> Result<u64> {
        self.emit_with(src, kind, key, data, || Ok(()))
    }

    /// `emit`, with a hook between the seq write and the append (a crash point for tests).
    fn emit_with(
        &self,
        src: &str,
        kind: &str,
        key: &str,
        data: Value,
        between: impl FnOnce() -> Result<()>,
    ) -> Result<u64> {
        self.journal.locked(|| {
            let seq = self.last_seq() + 1;
            write_atomic_mode(&self.seq_file(), &format!("{seq}\n"), 0o666)?;
            between()?;
            let ts = chrono::Utc::now().to_rfc3339_opts(chrono::SecondsFormat::Millis, true);
            let line = json!({"seq": seq, "ts": ts, "src": src, "kind": kind, "key": key, "data": data});
            let before = self.rotated().len();
            self.journal.append_unlocked(&line.to_string())?;
            if self.rotated().len() != before {
                self.prune()?;
            }

            Ok(seq)
        })
    }

    /// Events with seq above `since`, oldest first, at most `limit`.
    pub fn read(
        &self,
        since: u64,
        limit: usize,
    ) -> Result<Vec<Value>> {
        self.journal.locked(|| {
            let mut out: Vec<Value> = Vec::new();
            // a rotated file whose last line is at or before `since` has nothing for this read
            let rotated = self.rotated().into_iter().filter(|p| Self::tail_seq(p).is_none_or(|last| last > since));
            for path in rotated.chain([self.journal.path()]) {
                out.extend(
                    Self::parse(&path)
                        .into_iter()
                        .filter(|v| v["seq"].as_u64().is_some_and(|s| s > since)),
                );
            }
            out.sort_by_key(|v| v["seq"].as_u64());
            out.truncate(limit);

            Ok(out)
        })
    }

    fn cursor_file(
        &self,
        consumer: &str,
    ) -> Result<PathBuf> {
        if consumer.is_empty()
            || !consumer
                .chars()
                .all(|c| c.is_ascii_alphanumeric() || "-_.".contains(c))
            || consumer.starts_with('.')
        {
            bail!("a consumer name is letters, digits, - _ . (got `{consumer}`)");
        }

        Ok(self.journal.dir.join("cursors").join(consumer))
    }

    pub fn cursor(
        &self,
        consumer: &str,
    ) -> Result<u64> {
        Ok(std::fs::read_to_string(self.cursor_file(consumer)?)
            .ok()
            .and_then(|t| t.trim().parse().ok())
            .unwrap_or(0))
    }

    /// Register or move a consumer's cursor (it only ever moves forward).
    pub fn set_cursor(
        &self,
        consumer: &str,
        seq: u64,
    ) -> Result<u64> {
        let file = self.cursor_file(consumer)?;
        self.journal.locked(|| {
            let seq = seq.max(self.cursor(consumer)?);
            write_atomic_mode(&file, &format!("{seq}\n"), 0o666)?;
            self.prune()?;

            Ok(seq)
        })
    }

    /// Remove rotated files every cursor has passed, and any older than the max age.
    pub fn prune(&self) -> Result<()> {
        let cursors: Vec<u64> = std::fs::read_dir(self.journal.dir.join("cursors"))?
            .flatten()
            .filter(|e| e.path().extension().is_none())
            .filter_map(|e| self.cursor(&e.file_name().to_string_lossy()).ok())
            .collect();
        let floor = cursors.iter().min().copied();
        for path in self.rotated() {
            let old = std::fs::metadata(&path)
                .and_then(|m| m.modified())
                .ok()
                .and_then(|t| t.elapsed().ok())
                .is_some_and(|age| age > self.max_age);
            let last = Self::tail_seq(&path).unwrap_or(0);
            if old || floor.is_some_and(|f| f >= last) {
                std::fs::remove_file(path)?;
            }
        }

        Ok(())
    }
}

const HELP: &str = "homund events emit <src> <kind> <key> [<data json>] | emit - (JSON {src,kind,key,data} on stdin): prints the seq
homund events read [since <seq>] [limit <n>]: events as JSON lines
homund events cursor <consumer> [set <seq> | read [limit <n>]]: a consumer's seq; read gives what is after it";

pub fn run(args: &[String]) -> ExitCode {
    match go(args) {
        Ok(()) => ExitCode::SUCCESS,
        Err(err) => {
            eprintln!("homund events: {err}\n{HELP}");
            ExitCode::FAILURE
        }
    }
}

fn number(s: &str) -> Result<u64> {
    Ok(s.parse()?)
}

/// `since N` / `limit N` pairs.
fn options(args: &[String]) -> Result<(u64, usize)> {
    let (mut since, mut limit) = (0, 1000);
    for pair in args.chunks(2) {
        match pair {
            [k, v] if k == "since" => since = number(v)?,
            [k, v] if k == "limit" => limit = number(v)? as usize,
            _ => bail!("expected `since <seq>` or `limit <n>`"),
        }
    }

    Ok((since, limit))
}

fn print(events: &[Value]) {
    for e in events {
        println!("{e}");
    }
}

fn go(args: &[String]) -> Result<()> {
    let events = Events::open(dir())?;
    let args: Vec<&str> = args.iter().map(String::as_str).collect();
    match args.as_slice() {
        ["emit", "-"] => {
            let v: Value = serde_json::from_reader(std::io::stdin())?;
            let field = |k: &str| v[k].as_str().map(String::from);
            let (Some(src), Some(kind), Some(key)) = (field("src"), field("kind"), field("key"))
            else {
                bail!("src, kind and key are strings");
            };
            println!("{}", events.emit(&src, &kind, &key, v["data"].clone())?);
        }
        ["emit", src, kind, key] => println!("{}", events.emit(src, kind, key, Value::Null)?),
        ["emit", src, kind, key, data] => {
            println!("{}", events.emit(src, kind, key, serde_json::from_str(data)?)?)
        }
        ["read", rest @ ..] => {
            let rest: Vec<String> = rest.iter().map(|s| s.to_string()).collect();
            let (since, limit) = options(&rest)?;
            print(&events.read(since, limit)?);
        }
        ["cursor", consumer] => println!("{}", events.cursor(consumer)?),
        ["cursor", consumer, "set", seq] => println!("{}", events.set_cursor(consumer, number(seq)?)?),
        ["cursor", consumer, "read", rest @ ..] => {
            let rest: Vec<String> = rest.iter().map(|s| s.to_string()).collect();
            let (_, limit) = options(&rest)?;
            print(&events.read(events.cursor(consumer)?, limit)?);
        }
        _ => bail!("unknown command"),
    }

    Ok(())
}

#[cfg(test)]
mod test {
    use super::*;

    fn open(name: &str, rotate_at: u64) -> Events {
        let dir = std::env::temp_dir().join(format!("homund-events-{name}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        let mut e = Events::open(dir).unwrap();
        e.journal.rotate_at = rotate_at;

        e
    }

    fn seqs(events: &[Value]) -> Vec<u64> {
        events.iter().map(|v| v["seq"].as_u64().unwrap()).collect()
    }

    #[test]
    fn rotation_in_the_middle_of_a_read_loses_nothing() {
        let e = open("rotate", 200);
        let mut got = Vec::new();
        let mut since = 0;
        for i in 0..40 {
            e.emit("t", "k", &format!("key{i}"), json!({"i": i})).unwrap();
            if i % 7 == 0 {
                let batch = e.read(since, 3).unwrap();
                since = seqs(&batch).last().copied().unwrap_or(since);
                got.extend(seqs(&batch));
            }
        }
        got.extend(seqs(&e.read(since, 1000).unwrap()));

        assert!(!e.rotated().is_empty(), "the test must rotate");
        assert_eq!(got, (1..=40).collect::<Vec<_>>());
    }

    #[test]
    fn a_read_skips_the_rotated_files_it_is_past_and_keeps_the_rest() {
        let e = open("skip", 200);
        for i in 0..40 {
            e.emit("t", "k", &format!("{i}"), json!({"pad": "x".repeat(40)})).unwrap();
        }
        let files = e.rotated();
        assert!(files.len() > 3, "the test must rotate a few times");
        // a read past the oldest file never parses it: a line in it that a parse would return
        // (999, impossible there) stays unseen, since its last line is at or before `since`
        let oldest_last = Events::tail_seq(&files[0]).unwrap();
        let since = Events::tail_seq(&files[1]).unwrap();
        std::fs::write(&files[0], format!("{{\"seq\":999}}\n{{\"seq\":{oldest_last}}}\n")).unwrap();
        let seqs: Vec<u64> = e.read(since, 1000).unwrap().iter().filter_map(|v| v["seq"].as_u64()).collect();
        assert_eq!(seqs, ((since + 1)..=40).collect::<Vec<u64>>());
        assert_eq!(e.last_seq(), 40);
    }

    #[test]
    fn tail_seq_finds_a_last_line_longer_than_its_window() {
        let e = open("tail", 1 << 30);
        e.emit("t", "k", "a", Value::Null).unwrap();
        e.emit("t", "k", "b", json!({"pad": "y".repeat(200 * 1024)})).unwrap();
        assert_eq!(Events::tail_seq(&e.journal.path()), Some(2));
    }

    #[test]
    fn concurrent_emits_have_unique_increasing_seqs() {
        let e = std::sync::Arc::new(open("concurrent", 1 << 20));
        let handles: Vec<_> = (0..8)
            .map(|_| {
                let e = e.clone();
                std::thread::spawn(move || {
                    (0..25)
                        .map(|_| e.emit("t", "k", "x", Value::Null).unwrap())
                        .collect::<Vec<_>>()
                })
            })
            .collect();
        for h in handles {
            let mine = h.join().unwrap();
            assert!(mine.windows(2).all(|w| w[0] < w[1]));
        }
        let all = seqs(&e.read(0, 1000).unwrap());

        assert_eq!(all, (1..=200).collect::<Vec<_>>());
    }

    #[test]
    fn a_cursor_resumes_after_a_restart() {
        let e = open("resume", 1 << 20);
        for _ in 0..5 {
            e.emit("t", "k", "x", Value::Null).unwrap();
        }
        e.set_cursor("phone", 3).unwrap();
        let again = Events::open(e.journal.dir.clone()).unwrap();
        let cursor = again.cursor("phone").unwrap();

        assert_eq!(cursor, 3);
        assert_eq!(seqs(&again.read(cursor, 10).unwrap()), vec![4, 5]);
        assert_eq!(again.set_cursor("phone", 1).unwrap(), 3, "never backwards");
    }

    #[test]
    fn the_seq_survives_a_crash_between_the_seq_write_and_the_append() {
        let e = open("crash", 1 << 20);
        e.emit("t", "k", "a", Value::Null).unwrap();
        let crashed = e.emit_with("t", "k", "b", Value::Null, || bail!("crash"));
        assert!(crashed.is_err());
        let next = e.emit("t", "k", "c", Value::Null).unwrap();
        assert_eq!(next, 3, "seq 2 is a gap, never reused");

        std::fs::remove_file(e.seq_file()).unwrap();
        assert_eq!(e.emit("t", "k", "d", Value::Null).unwrap(), 4, "recovered from the log");
    }

    #[test]
    fn retention_keeps_the_files_a_lagging_cursor_needs() {
        let e = open("retain", 200);
        e.set_cursor("lagging", 2).unwrap();
        e.set_cursor("fast", 0).unwrap();
        for i in 0..30 {
            e.emit("t", "k", &format!("{i}"), Value::Null).unwrap();
        }
        e.set_cursor("fast", 30).unwrap();
        assert_eq!(seqs(&e.read(2, 1000).unwrap()), (3..=30).collect::<Vec<_>>());

        e.set_cursor("lagging", 30).unwrap();
        assert!(e.rotated().is_empty(), "every cursor passed them");
    }

    #[test]
    fn retention_drops_a_file_past_the_max_age_whatever_the_cursors_say() {
        let mut e = open("age", 200);
        e.set_cursor("stuck", 0).unwrap();
        for i in 0..10 {
            e.emit("t", "k", &format!("{i}"), Value::Null).unwrap();
        }
        assert!(!e.rotated().is_empty());
        e.max_age = Duration::ZERO;
        std::thread::sleep(Duration::from_millis(5));
        e.prune().unwrap();

        assert!(e.rotated().is_empty());
    }
}
