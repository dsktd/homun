//! `session docs [<dir>]`: the documents that belong to no one session, served in the shim's
//! socket form (design/neomoon-next, step 9a). Each has a socket of its own, `<dir>/<name>.sock`
//! (default `~/claude/.services/docs`, mode 0600), and the protocol of `shim.rs`: `hello` with
//! `v:[1]` and an optional `since:"<epoch>-<seq>"` answers a snapshot or the deltas after it;
//! `{"op":"snapshot"}` asks for a new snapshot; every other op answers `ok:false, error:"unknown op"`,
//! since these documents take no input.
//!
//! - `tasks`: `{"tasks": {<id>: <task record>}}` from the task store (`task::Store`).
//! - `inbox`: `{"items": {<id>: <item>}}`, what waits on the user: the review entries that are not
//!   done (`source:"review"`, the entry as `neom review` wrote it) and the permission requests still
//!   inside their timeout (`source:"permission"`, without the tool's input).
//!
//! A document is a map of sections, each a map by id, so a delta is `set` or `remove` of
//! `/<section>/<id>`. The sources are read once a second; a change becomes deltas, no change nothing.
//! The epoch is new at every start, so a client of a restarted daemon takes a snapshot.

use std::collections::BTreeMap;
use std::collections::VecDeque;
use std::fs;
use std::io::BufReader;
use std::io::Write;
use std::os::unix::net::UnixStream;
use std::path::Path;
use std::path::PathBuf;
use std::process::ExitCode;
use std::sync::Arc;
use std::sync::Mutex;
use std::sync::MutexGuard;
use std::sync::PoisonError;
use std::sync::mpsc::sync_channel;
use std::thread;
use std::time::Duration;

use serde_json::Map;
use serde_json::Value;
use serde_json::json;

use super::caps;
use super::caps::Kind;
use super::caps::Line;
use super::caps::Out;
use super::home;
use super::now;
use super::shim::REQUEST_LINE;
use super::shim::bind_private;
use super::shim::raw_lines;
use super::state::VERSION;
use super::uuid4;

const RING: usize = 2048;
const QUEUE: usize = 4096;
const EVERY: Duration = Duration::from_secs(1);
const WRITE_TIMEOUT: Duration = Duration::from_secs(10);

struct Conn {
    out: Out,
    sock: UnixStream,
}

struct Doc {
    epoch: String,
    seq: u64,
    state: Value,
    ring: VecDeque<(u64, Line)>,
    clients: Vec<Conn>,
}

/// One served document.
pub struct DocHub(Mutex<Doc>);

/// A JSON pointer segment.
fn esc(key: &str) -> String {
    key.replace('~', "~0").replace('/', "~1")
}

/// The `set` and `remove` deltas that turn `old` into `next`: both are maps of sections, each a map by id.
fn diff(
    old: &Value,
    next: &Value,
) -> Vec<(Kind, String, Value)> {
    let empty = Map::new();
    let (old, next) = (old.as_object().unwrap_or(&empty), next.as_object().unwrap_or(&empty));
    let mut out = Vec::new();
    for (section, items) in next {
        let items = items.as_object().unwrap_or(&empty);
        let before = old.get(section).and_then(Value::as_object).unwrap_or(&empty);
        for (id, value) in items {
            if before.get(id) != Some(value) {
                out.push((Kind::DeltaSet,format!("/{}/{}", esc(section), esc(id)), value.clone()));
            }
        }
        for id in before.keys().filter(|id| !items.contains_key(*id)) {
            out.push((Kind::DeltaRemove,format!("/{}/{}", esc(section), esc(id)), Value::Null));
        }
    }
    out
}

impl DocHub {
    pub fn new(initial: Value) -> Arc<DocHub> {
        Arc::new(DocHub(Mutex::new(Doc {
            epoch: uuid4(),
            seq: 0,
            state: initial,
            ring: VecDeque::new(),
            clients: Vec::new(),
        })))
    }

    fn lock(&self) -> MutexGuard<'_, Doc> {
        self.0.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// Make the document `next`: its deltas are numbered, kept in the ring and sent to every client.
    pub fn update(
        &self,
        next: Value,
    ) {
        let mut doc = self.lock();
        for (kind, path, value) in diff(&doc.state, &next) {
            doc.seq += 1;
            let line = caps::line(kind, json!({"epoch": doc.epoch, "seq": doc.seq, "path": path, "value": value}));
            let seq = doc.seq;
            doc.ring.push_back((seq, line.clone()));
            if doc.ring.len() > RING {
                doc.ring.pop_front();
            }
            doc.clients.retain(|c| {
                let sent = c.out.send(&line);
                if !sent {
                    let _ = c.sock.shutdown(std::net::Shutdown::Both); // it must resync, not wait
                }
                sent
            });
        }
        doc.state = next;
    }

    fn snapshot(doc: &Doc) -> Line {
        caps::line(Kind::Snapshot, json!({"v": VERSION, "epoch": doc.epoch, "seq": doc.seq, "state": doc.state}))
    }

    /// The lines that bring a client holding `since` up to date, or a snapshot.
    fn catch_up(
        doc: &Doc,
        since: Option<&str>,
    ) -> Vec<Line> {
        let held = since
            .and_then(|s| s.rsplit_once('-'))
            .filter(|(epoch, _)| *epoch == doc.epoch)
            .and_then(|(_, n)| n.parse::<u64>().ok())
            .filter(|n| *n <= doc.seq)
            .filter(|n| *n == doc.seq || doc.ring.front().is_some_and(|(first, _)| *first <= n + 1));
        match held {
            Some(n) => doc.ring.iter().filter(|(s, _)| *s > n).map(|(_, l)| l.clone()).collect(),
            None => vec![Self::snapshot(doc)],
        }
    }

    fn request(
        &self,
        line: &str,
        out: &Out,
        sock: &UnixStream,
        joined: &mut bool,
    ) -> bool {
        let reply = |l: Line| {
            let _ = out.send(&l);
        };
        let Ok(op) = serde_json::from_str::<Value>(line) else {
            reply(caps::error("not json"));
            return true;
        };
        let mut doc = self.lock();
        match op.get("op").and_then(Value::as_str).unwrap_or("") {
            "hello" => {
                let versions = op.get("v").and_then(Value::as_array).cloned().unwrap_or_default();
                if !versions.iter().any(|v| v.as_u64() == Some(u64::from(VERSION))) {
                    reply(caps::error(&format!("only v{VERSION} is spoken")));
                    return false;
                }
                out.hello(&op);
                for l in Self::catch_up(&doc, op.get("since").and_then(Value::as_str)) {
                    reply(l);
                }
                if !*joined {
                    if let Ok(sock) = sock.try_clone() {
                        doc.clients.push(Conn { out: out.clone(), sock });
                    }
                    *joined = true;
                }
            }
            _ if !*joined => reply(caps::error("hello first")),
            "snapshot" => reply(Self::snapshot(&doc)),
            _ => reply(caps::line(Kind::Ack, json!({"id": op.get("id"), "ok": false, "error": "unknown op"}))),
        }
        true
    }

    fn client(
        self: &Arc<Self>,
        stream: UnixStream,
    ) {
        let Ok(mut out) = stream.try_clone() else { return };
        let _ = out.set_write_timeout(Some(WRITE_TIMEOUT));
        let (tx, rx) = sync_channel::<String>(QUEUE);
        thread::spawn(move || {
            for line in rx {
                if writeln!(out, "{line}").is_err() {
                    break;
                }
            }
            let _ = out.shutdown(std::net::Shutdown::Both);
        });
        let out = Out::new(tx);
        let mut joined = false;
        for line in raw_lines(BufReader::new(&stream), REQUEST_LINE) {
            if !self.request(&String::from_utf8_lossy(&line), &out, &stream, &mut joined) {
                break;
            }
        }
    }

    /// Listen on `path` (mode 0600); the accept loop runs in a thread of its own.
    pub fn serve(
        self: &Arc<Self>,
        path: &Path,
    ) -> std::io::Result<()> {
        let listener = bind_private(path)?;
        let hub = Arc::clone(self);
        thread::spawn(move || {
            for stream in listener.incoming().flatten() {
                let hub = Arc::clone(&hub);
                thread::spawn(move || hub.client(stream));
            }
        });
        Ok(())
    }
}

/// The `tasks` document: every task record by id.
pub fn tasks_doc(store: &crate::task::Store) -> Value {
    let by_id: BTreeMap<String, Value> = store
        .list()
        .into_iter()
        .map(|r| (r.id.clone(), serde_json::to_value(&r).unwrap_or_default()))
        .collect();
    json!({"tasks": by_id})
}

/// The `inbox` document: unfinished reviews and permission requests that can still be answered.
pub fn inbox_doc(
    reviews: &Path,
    requests: &Path,
    at: f64,
) -> Value {
    let mut items = Map::new();
    for line in fs::read_to_string(reviews).unwrap_or_default().lines() {
        let Ok(Value::Object(mut e)) = serde_json::from_str::<Value>(line) else { continue };
        let Some(id) = e.get("id").and_then(Value::as_str).map(str::to_owned) else { continue };
        if e.get("status").and_then(Value::as_str) == Some("done") {
            items.remove(&id);
            continue;
        }
        e.insert("source".into(), "review".into());
        items.insert(id, Value::Object(e));
    }
    let files = fs::read_dir(requests).into_iter().flatten().flatten().map(|e| e.path());
    for path in files.filter(|p| p.extension().is_some_and(|x| x == "json")) {
        let Ok(Value::Object(mut e)) = fs::read_to_string(&path).map_err(drop).and_then(|t| serde_json::from_str(&t).map_err(drop)) else {
            continue;
        };
        let Some(id) = e.get("id").and_then(Value::as_str).map(str::to_owned) else { continue };
        let since = e.get("since").and_then(Value::as_f64).unwrap_or(0.0);
        let timeout = e.get("timeout").and_then(Value::as_f64).unwrap_or(0.0);
        if since + timeout < at {
            continue; // nobody waits for it any more
        }
        e.remove("input"); // what the tool would run is not the inbox's to carry
        e.insert("source".into(), "permission".into());
        items.insert(id, Value::Object(e));
    }
    json!({"items": items})
}

fn dir_of(args: &[String]) -> PathBuf {
    args.first().map_or_else(|| home().join("claude/.services/docs"), PathBuf::from)
}

fn env_path(
    name: &str,
    fallback: &str,
) -> PathBuf {
    std::env::var_os(name).filter(|v| !v.is_empty()).map_or_else(|| home().join(fallback), PathBuf::from)
}

/// `session docs [<dir>]`: serve `tasks` and `inbox` until killed.
pub fn main(args: &[String]) -> ExitCode {
    let dir = dir_of(args);
    if let Err(e) = fs::create_dir_all(&dir) {
        eprintln!("session docs: {}: {e}", dir.display());
        return ExitCode::FAILURE;
    }
    let store = crate::task::Store::from_env();
    let reviews = env_path("REVIEWS_FILE", "claude/.services/reviews/reviews.jsonl");
    let approve = env_path("APPROVE_DIR", "claude/.services/approve").join("requests");
    let tasks = DocHub::new(tasks_doc(&store));
    let inbox = DocHub::new(inbox_doc(&reviews, &approve, now()));
    for (hub, name) in [(&tasks, "tasks"), (&inbox, "inbox")] {
        if let Err(e) = hub.serve(&dir.join(format!("{name}.sock"))) {
            eprintln!("session docs: {name}: {e}");
            return ExitCode::FAILURE;
        }
    }
    loop {
        thread::sleep(EVERY);
        tasks.update(tasks_doc(&store));
        inbox.update(inbox_doc(&reviews, &approve, now()));
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::BufRead;

    fn tmp(name: &str) -> PathBuf {
        let d = std::env::temp_dir().join(format!("docs-{}-{name}", std::process::id()));
        let _ = fs::remove_dir_all(&d);
        fs::create_dir_all(&d).unwrap();
        d
    }

    fn lines(sock: &Path, hello: Value, n: usize) -> Vec<Value> {
        let s = UnixStream::connect(sock).unwrap();
        s.set_read_timeout(Some(Duration::from_secs(5))).unwrap();
        writeln!(&s, "{hello}").unwrap();
        let mut r = BufReader::new(s);
        (0..n)
            .map(|_| {
                let mut l = String::new();
                r.read_line(&mut l).unwrap();
                serde_json::from_str(&l).unwrap()
            })
            .collect()
    }

    #[test]
    fn a_change_is_deltas_with_a_cursor_and_a_snapshot_for_a_stranger() {
        let hub = DocHub::new(json!({"tasks": {"a": {"n": 1}, "b": {"n": 1}}}));
        let dir = tmp("deltas");
        let sock = dir.join("t.sock");
        hub.serve(&sock).unwrap();
        let snap = &lines(&sock, json!({"op": "hello", "v": [1]}), 1)[0];
        assert_eq!(snap["type"], "snapshot");
        assert_eq!(snap["seq"], 0);
        let cursor = format!("{}-0", snap["epoch"].as_str().unwrap());
        hub.update(json!({"tasks": {"a": {"n": 2}, "c/x": {"n": 1}}}));
        let got = lines(&sock, json!({"op": "hello", "v": [1], "since": cursor}), 3);
        let shown: Vec<(&str, &str)> = got.iter().map(|d| (d["op"].as_str().unwrap(), d["path"].as_str().unwrap())).collect();
        assert_eq!(shown, [("set", "/tasks/a"), ("set", "/tasks/c~1x"), ("remove", "/tasks/b")]);
        assert_eq!(got[2]["seq"], 3);
        // another epoch, or a cursor past the end, is a snapshot
        for since in ["other-0", &format!("{}-99", snap["epoch"].as_str().unwrap())] {
            assert_eq!(lines(&sock, json!({"op": "hello", "v": [1], "since": since}), 1)[0]["type"], "snapshot");
        }
        // a higher version is refused, an input op is not taken
        assert_eq!(lines(&sock, json!({"op": "hello", "v": [2]}), 1)[0]["type"], "error");
        let s = UnixStream::connect(&sock).unwrap();
        s.set_read_timeout(Some(Duration::from_secs(5))).unwrap();
        writeln!(&s, "{}", json!({"op": "hello", "v": [1]})).unwrap();
        writeln!(&s, "{}", json!({"op": "say", "id": "x", "text": "hi"})).unwrap();
        let mut r = BufReader::new(s);
        let mut l = String::new();
        r.read_line(&mut l).unwrap();
        l.clear();
        r.read_line(&mut l).unwrap();
        assert!(l.contains("unknown op"), "{l}");
        assert_eq!(fs::metadata(&sock).unwrap().permissions().mode() & 0o777, 0o600);
    }

    use std::os::unix::fs::PermissionsExt;

    #[test]
    fn a_followed_client_gets_the_next_delta_as_it_happens() {
        let hub = DocHub::new(json!({"items": {}}));
        let dir = tmp("live");
        let sock = dir.join("i.sock");
        hub.serve(&sock).unwrap();
        let s = UnixStream::connect(&sock).unwrap();
        s.set_read_timeout(Some(Duration::from_secs(5))).unwrap();
        writeln!(&s, "{}", json!({"op": "hello", "v": [1]})).unwrap();
        let mut r = BufReader::new(s);
        let mut l = String::new();
        r.read_line(&mut l).unwrap();
        hub.update(json!({"items": {"r1": {"title": "t"}}}));
        l.clear();
        r.read_line(&mut l).unwrap();
        assert!(l.contains(r#""path":"/items/r1""#), "{l}");
    }

    #[test]
    fn the_inbox_is_unfinished_reviews_and_open_permission_requests() {
        let dir = tmp("inbox");
        let reviews = dir.join("reviews.jsonl");
        fs::write(
            &reviews,
            concat!(
                r#"{"id":"r1","title":"one","status":"unread"}"#, "\n",
                r#"{"id":"r2","title":"two","status":"done"}"#, "\n",
                "not json\n",
            ),
        )
        .unwrap();
        let requests = dir.join("requests");
        fs::create_dir_all(&requests).unwrap();
        fs::write(requests.join("p1.json"), r#"{"id":"p1","tool":"Bash","summary":"ls","input":{"command":"secret"},"since":100,"timeout":60}"#).unwrap();
        fs::write(requests.join("p2.json"), r#"{"id":"p2","tool":"Bash","since":1,"timeout":60}"#).unwrap();
        let doc = inbox_doc(&reviews, &requests, 120.0);
        let items = doc["items"].as_object().unwrap();
        assert_eq!(items.keys().collect::<Vec<_>>(), ["r1", "p1"]);
        assert_eq!(items["r1"]["source"], "review");
        assert_eq!(items["p1"]["source"], "permission");
        assert!(items["p1"].get("input").is_none(), "the tool's input stays out of the inbox");
    }
}
