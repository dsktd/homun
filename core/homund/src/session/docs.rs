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
//! - `queue`: `{"queue": {<id>: <entry>}}`, the `NEXT` entries of the tracker file (title, repo, id,
//!   order, agent, model, go); the client sorts by `order`, then id.
//! - `doctor`: `{"info": {"state": {"where"}}, "checks": {<id>: <check>}}` from `neomoon-doctor json`,
//!   run every 30 s in a thread of its own.
//!
//! - `look`: `{<section>: {<id>: <value>}}` as the desktop's editor wrote it to `LOOK_FILE` (default
//!   `~/claude/.services/look/look.json`): theme, faces, font and settings, for a remote client to look
//!   like it. Only an object of objects is served; anything else is an empty document.
//!
//! - `resolved`: `{"sigs": {<sig>: {"at"}}}` from `RESOLVED_FILE` (default
//!   `~/claude/.services/warnings/resolved.json`), the warnings that are handled; a client removes them
//!   from its *Warnings* buffer (app `nm-warnings`). Served like `look`.
//!
//! - `role-colours`: `{"colours": {<role>: "#rrggbb"}}` from the role registry (`ROLES_FILE`, default
//!   `/dev/shm/homun/roles.json`), the roles' own colours; a remote client fits them to its palette.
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
const DOCTOR_EVERY: Duration = Duration::from_secs(30);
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

/// The `queue` document: the `** NEXT` entries of the Org file `tracker`, by id.
pub fn queue_doc(tracker: &Path) -> Value {
    let text = fs::read_to_string(tracker).unwrap_or_default();
    let mut entries = Map::new();
    let mut repo: Option<String> = None;
    let mut cur: Option<Map<String, Value>> = None;
    let flush = |cur: &mut Option<Map<String, Value>>, entries: &mut Map<String, Value>| {
        if let Some(e) = cur.take()
            && let Some(id) = e.get("id").and_then(Value::as_str).map(str::to_owned)
        {
            entries.insert(id, Value::Object(e));
        }
    };
    for line in text.lines() {
        if line.starts_with('*') {
            flush(&mut cur, &mut entries);
            if let Some(r) = line.strip_prefix("* ") {
                repo = Some(r.trim().to_owned());
            } else if let Some(t) = line.strip_prefix("** NEXT ") {
                let t = t.trim_start();
                let t = if t.starts_with("[#") && t.as_bytes().get(3) == Some(&b']') { t[4..].trim_start() } else { t };
                let t = t.rsplit_once(" :").filter(|(_, tags)| tags.ends_with(':')).map_or(t, |(a, _)| a);
                let mut e = Map::new();
                e.insert("title".into(), t.trim().into());
                if let Some(r) = &repo {
                    e.insert("repo".into(), r.clone().into());
                }
                cur = Some(e);
            }
        } else if let Some(e) = cur.as_mut()
            && let Some((k, v)) = line.trim_start().strip_prefix(':').and_then(|l| l.split_once(':'))
            && ["ID", "ORDER", "AGENT", "MODEL", "GO"].contains(&k)
        {
            let key = k.to_lowercase();
            e.insert(key.clone(), if key == "go" { true.into() } else { v.trim().into() });
        }
    }
    flush(&mut cur, &mut entries);
    json!({"queue": entries})
}

/// The `doctor` document from the output of `neomoon-doctor json`, or None when it is not one.
pub fn doctor_doc(out: &str) -> Option<Value> {
    let v: Value = serde_json::from_str(out).ok()?;
    let checks: Map<String, Value> = v
        .get("checks")?
        .as_array()?
        .iter()
        .filter_map(|c| Some((c.get("id")?.as_str()?.to_owned(), c.clone())))
        .collect();
    let state = json!({"where": v.get("where").cloned().unwrap_or(Value::Null)});
    Some(json!({"info": {"state": state}, "checks": checks}))
}

/// The `look` document from the file `file`: its sections, each an object, or empty.
pub fn look_doc(file: &Path) -> Value {
    let sections = fs::read_to_string(file)
        .ok()
        .and_then(|t| serde_json::from_str::<Map<String, Value>>(&t).ok())
        .unwrap_or_default();
    Value::Object(sections.into_iter().filter(|(_, v)| v.is_object()).collect())
}

/// `{"colours": {<role>: "#rrggbb"}}` from the role registry file: the roles' own colours, for a
/// remote client that has no registry. A role without a three-number colour is left out.
pub fn role_colours_doc(file: &Path) -> Value {
    let roles = fs::read_to_string(file)
        .ok()
        .and_then(|t| serde_json::from_str::<Map<String, Value>>(&t).ok())
        .unwrap_or_default();
    let colours: Map<String, Value> = roles
        .into_iter()
        .filter_map(|(key, role)| {
            let rgb: Vec<u8> = role.get("colour")?.as_array()?.iter().filter_map(|v| u8::try_from(v.as_u64()?).ok()).collect();
            (rgb.len() == 3).then(|| (key, Value::String(format!("#{:02x}{:02x}{:02x}", rgb[0], rgb[1], rgb[2]))))
        })
        .collect();
    json!({"colours": colours})
}

fn roles_file() -> PathBuf {
    std::env::var_os("ROLES_FILE").filter(|v| !v.is_empty()).map_or_else(|| PathBuf::from("/dev/shm/homun/roles.json"), PathBuf::from)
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
    let tracker = env_path("TRACKER_FILE", "claude/context/tracker.org");
    let queue = DocHub::new(queue_doc(&tracker));
    let doctor = DocHub::new(json!({"info": {}, "checks": {}}));
    let look_file = env_path("LOOK_FILE", "claude/.services/look/look.json");
    let look = DocHub::new(look_doc(&look_file));
    let resolved_file = env_path("RESOLVED_FILE", "claude/.services/warnings/resolved.json");
    let resolved = DocHub::new(look_doc(&resolved_file));
    let roles_file = roles_file();
    let colours = DocHub::new(role_colours_doc(&roles_file));
    let tasks = DocHub::new(tasks_doc(&store));
    let inbox = DocHub::new(inbox_doc(&reviews, &approve, now()));
    for (hub, name) in [
        (&tasks, "tasks"),
        (&inbox, "inbox"),
        (&queue, "queue"),
        (&doctor, "doctor"),
        (&look, "look"),
        (&resolved, "resolved"),
        (&colours, "role-colours"),
    ] {
        if let Err(e) = hub.serve(&dir.join(format!("{name}.sock"))) {
            eprintln!("session docs: {name}: {e}");
            return ExitCode::FAILURE;
        }
    }
    let probe = Arc::clone(&doctor);
    thread::spawn(move || {
        loop {
            let out = std::process::Command::new("neomoon-doctor").arg("json").output();
            if let Some(doc) = out.ok().and_then(|o| doctor_doc(&String::from_utf8_lossy(&o.stdout))) {
                probe.update(doc);
            }
            thread::sleep(DOCTOR_EVERY);
        }
    });
    loop {
        thread::sleep(EVERY);
        queue.update(queue_doc(&tracker));
        tasks.update(tasks_doc(&store));
        inbox.update(inbox_doc(&reviews, &approve, now()));
        look.update(look_doc(&look_file));
        resolved.update(look_doc(&resolved_file));
        colours.update(role_colours_doc(&roles_file));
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
    fn the_look_is_the_files_sections_and_nothing_else() {
        let d = tmp("look");
        let f = d.join("look.json");
        assert_eq!(look_doc(&f), json!({}));
        fs::write(&f, r#"{"theme":{"a":{"order":0}},"faces":{},"bad":3}"#).unwrap();
        assert_eq!(look_doc(&f), json!({"theme": {"a": {"order": 0}}, "faces": {}}));
        fs::write(&f, "[1]").unwrap();
        assert_eq!(look_doc(&f), json!({}));
    }

    #[test]
    fn the_role_colours_are_hex_and_a_bad_role_is_left_out() {
        let d = tmp("colours");
        let f = d.join("roles.json");
        assert_eq!(role_colours_doc(&f), json!({"colours": {}}));
        fs::write(&f, r#"{"a":{"colour":[255,0,16]},"b":{"colour":[1,2]},"c":{}}"#).unwrap();
        assert_eq!(role_colours_doc(&f), json!({"colours": {"a": "#ff0010"}}));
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
    fn the_queue_is_the_next_entries_by_id_and_the_doctor_its_checks() {
        let dir = tmp("queue");
        let f = dir.join("tracker.org");
        fs::write(
            &f,
            "* launcher\n** TODO [#A] later\n   :ID: 1\n** NEXT [#B] Do it :tag:\n   :PROPERTIES:\n   :ID: 7\n   :ORDER: 3\n   :GO: t\n   :END:\n* other\n** NEXT Plain\n   :ID: 9\n   :AGENT: reviewer\n",
        )
        .unwrap();
        let q = queue_doc(&f);
        let e = q["queue"].as_object().unwrap();
        assert_eq!(e.keys().collect::<Vec<_>>(), ["7", "9"]);
        assert_eq!(e["7"], json!({"title": "Do it", "repo": "launcher", "id": "7", "order": "3", "go": true}));
        assert_eq!(e["9"]["agent"], "reviewer");
        assert_eq!(e["9"]["repo"], "other");
        let d = doctor_doc(r#"{"where":"m","checks":[{"id":"a.b","status":"ok"},{"status":"x"}]}"#).unwrap();
        assert_eq!(d["checks"]["a.b"]["status"], "ok");
        assert_eq!(d["info"]["state"]["where"], "m");
        assert!(doctor_doc("nope").is_none());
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
