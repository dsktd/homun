//! `ask serve [<socket>]`: askd, the host verifier's request socket (design/ask, ALLOW-PLAN
//! step 1). Runs on the host as the user; the socket is bind-mounted into the containers.
//!
//! One JSON object per line in, one per line out. The verbs are `create` {tool, input, origin?,
//! ttl?} -> {ok, id, qhash, display, expires} (`ttl`: the seconds the asker waits, so the ask
//! expires when nobody takes its verdict any more; at most `ask::TTL`, the default), `get` {id}
//! -> {ok, ask} and `wait` {id, timeout?} -> {ok, verdict} (null when none came within `timeout`
//! seconds, at most `WAIT_MAX`). A `create` is refused while `OPEN_MAX` asks are open, and each
//! one first prunes the asks, verdicts and nonces past use (`ask::Store::prune`). There is no answer verb: nothing that reaches this socket can
//! write a verdict. Answers come from the host popup (`core/neomoon-sign`) through
//! `ask::Store::answer`, never from here.
//!
//! The socket is `NEOMOON_ASK_SOCK`, else `$XDG_RUNTIME_DIR/neomoon-ask/ask.sock`: a directory
//! of its own, which the launcher mounts read-only at `/run/neomoon` in the container that runs
//! the hook (a socket takes connections through a read-only mount, and a restart of askd, which
//! makes a new socket file, stays visible there). The state is `ask::Store::from_env`.

use std::io::BufRead;
use std::io::BufReader;
use std::io::Read;
use std::io::Write;
use std::os::unix::fs::PermissionsExt;
use std::os::unix::net::UnixListener;
use std::os::unix::net::UnixStream;
use std::path::Path;
use std::path::PathBuf;
use std::process::ExitCode;
use std::sync::Arc;
use std::time::Duration;

use serde_json::Value;
use serde_json::json;

use crate::ask::Store;

/// The longest a `wait` blocks (seconds).
pub const WAIT_MAX: u64 = 120;
/// The most asks open at once. One more `create` is refused, and its asker falls back to the
/// terminal prompt: a client cannot queue popups without end, nor fill the state directory.
/// The cap is for all clients together: every one is the same user through the one mounted
/// socket (the primary role's container), so the peer's credentials tell none apart.
pub const OPEN_MAX: usize = 8;
/// The longest request line (bytes).
const LINE_MAX: u64 = 64 * 1024;

const DOC: &str = "ask serve [<socket>]   askd: the host verifier's request socket (create, get, wait)\n\
NEOMOON_ASK_SOCK, NEOMOON_ASK_STATE and XDG_RUNTIME_DIR / XDG_STATE_HOME are read from the environment.\n";

pub fn socket_from_env() -> PathBuf {
    let var = |k| std::env::var_os(k).filter(|v| !v.is_empty()).map(PathBuf::from);
    var("NEOMOON_ASK_SOCK").unwrap_or_else(|| {
        var("XDG_RUNTIME_DIR")
            .unwrap_or_else(|| PathBuf::from("/tmp"))
            .join("neomoon-ask/ask.sock")
    })
}

/// The reply to one request line.
pub fn handle(
    store: &Store,
    line: &str,
    now: i64,
) -> Value {
    let fail = |e: &str| json!({"ok": false, "error": e});
    let Ok(req) = serde_json::from_str::<Value>(line) else {
        return fail("bad json");
    };
    let id = req["id"].as_str().unwrap_or("");
    match req["op"].as_str().unwrap_or("") {
        "create" => {
            let (Some(tool), Value::Object(_)) = (req["tool"].as_str(), &req["input"]) else {
                return fail("create needs tool and an input object");
            };
            let ttl = req["ttl"].as_i64().unwrap_or(crate::ask::TTL);
            store.prune(now);
            // Not audited: a refused flood must not fill the log either
            if store.pending(now).len() >= OPEN_MAX {
                return fail("too many open asks");
            }
            match store.create_for(tool, &req["input"], req["origin"].clone(), now, ttl) {
                Ok(ask) => json!({"ok": true, "id": ask.id, "qhash": ask.qhash,
                                  "display": ask.display, "expires": ask.expires}),
                Err(e) => fail(&format!("store: {e}")),
            }
        }
        "get" => match store.get(id) {
            Some(ask) => json!({"ok": true, "ask": ask}),
            None => fail("no such ask"),
        },
        "wait" => {
            if store.get(id).is_none() {
                return fail("no such ask");
            }
            let secs = req["timeout"].as_u64().unwrap_or(WAIT_MAX).min(WAIT_MAX);
            let mut verdict = store.verdict(id);
            for _ in 0..secs * 4 {
                if verdict.is_some() {
                    break;
                }
                std::thread::sleep(Duration::from_millis(250));
                verdict = store.verdict(id);
            }
            json!({"ok": true, "verdict": verdict})
        }
        _ => fail("unknown op (create, get, wait)"),
    }
}

fn serve_one(
    store: &Store,
    stream: UnixStream,
) {
    let _ = stream.set_read_timeout(Some(Duration::from_secs(10)));
    let Ok(mut out) = stream.try_clone() else { return };
    let mut reader = BufReader::new(stream.take(LINE_MAX));
    let mut line = String::new();
    while reader.read_line(&mut line).is_ok_and(|n| n > 0) {
        let reply = handle(store, line.trim(), crate::clock::secs());
        if out.write_all(format!("{reply}\n").as_bytes()).is_err() {
            return;
        }
        line.clear();
    }
}

/// Binds `socket` (mode 0600, a stale one replaced) and serves it until killed.
pub fn serve(
    store: Store,
    socket: &Path,
) -> std::io::Result<()> {
    if let Some(dir) = socket.parent() {
        std::fs::create_dir_all(dir)?;
    }
    let _ = std::fs::remove_file(socket);
    let listener = UnixListener::bind(socket)?;
    std::fs::set_permissions(socket, std::fs::Permissions::from_mode(0o600))?;
    let store = Arc::new(store);
    for stream in listener.incoming().flatten() {
        let store = Arc::clone(&store);
        std::thread::spawn(move || serve_one(&store, stream));
    }
    Ok(())
}

pub fn run(args: &[String]) -> ExitCode {
    match args.first().map(String::as_str) {
        Some("serve") => {
            let socket = args.get(1).map_or_else(socket_from_env, PathBuf::from);
            match serve(Store::from_env(), &socket) {
                Ok(()) => ExitCode::SUCCESS,
                Err(e) => {
                    eprintln!("ask serve: {}: {e}", socket.display());
                    ExitCode::FAILURE
                }
            }
        }
        _ => {
            print!("{DOC}");
            ExitCode::from(2)
        }
    }
}

/// One request to askd at `socket`: the reply, or None when askd is not there or says nothing.
pub fn call(
    socket: &Path,
    request: &Value,
    timeout: Duration,
) -> Option<Value> {
    let mut stream = UnixStream::connect(socket).ok()?;
    stream.set_read_timeout(Some(timeout)).ok()?;
    stream.set_write_timeout(Some(timeout)).ok()?;
    stream.write_all(format!("{request}\n").as_bytes()).ok()?;
    let mut line = String::new();
    BufReader::new(stream.take(LINE_MAX)).read_line(&mut line).ok()?;
    serde_json::from_str(&line).ok()
}

#[cfg(test)]
mod test {
    use super::*;
    use crate::ask::Answer;
    use crate::ask::V;

    fn store(name: &str) -> Store {
        let dir = std::env::temp_dir().join(format!("askd-{name}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        Store::new(dir)
    }

    #[test]
    fn test_create_get_wait() {
        let s = store("verbs");
        let r = handle(&s, r#"{"op":"create","tool":"Bash","input":{"command":"ls"},"origin":{"session":"m"}}"#, 50);
        assert_eq!(r["ok"], true);
        let id = r["id"].as_str().unwrap();
        let got = handle(&s, &json!({"op": "get", "id": id}).to_string(), 51);
        assert_eq!(got["ask"]["display"], "ls");
        let ask = s.get(id).unwrap();
        let wait = handle(&s, &json!({"op": "wait", "id": id, "timeout": 0}).to_string(), 51);
        assert_eq!(wait, json!({"ok": true, "verdict": null}));
        let answer = Answer { v: V, ask: ask.id.clone(), nonce: ask.nonce.clone(), qhash: ask.qhash.clone(),
                              choice: "deny".into(), device: "desktop".into(), ts: 52 };
        s.answer(&answer, 52).unwrap();
        let wait = handle(&s, &json!({"op": "wait", "id": id, "timeout": 0}).to_string(), 53);
        assert_eq!(wait["verdict"]["choice"], "deny");
        let short = handle(&s, r#"{"op":"create","tool":"Bash","input":{"command":"ls"},"ttl":60}"#, 50);
        assert_eq!(short["expires"], 110);
        assert_eq!(handle(&s, r#"{"op":"get","id":"../x"}"#, 0)["ok"], false);
        assert_eq!(handle(&s, r#"{"op":"create","tool":"Bash","input":"ls"}"#, 0)["ok"], false);
    }

    #[test]
    fn test_open_asks_are_capped() {
        let s = store("cap");
        let create = |now, ttl| handle(&s, &json!({"op": "create", "tool": "Bash", "input": {"command": "ls"}, "ttl": ttl}).to_string(), now);
        let first = create(50, 600);
        for _ in 1..OPEN_MAX {
            assert_eq!(create(50, 60)["ok"], true);
        }
        assert_eq!(create(51, 60), json!({"ok": false, "error": "too many open asks"}));
        assert_eq!(s.pending(51).len(), OPEN_MAX, "a refused create stores nothing");
        let audit = std::fs::read_to_string(s.dir.join("audit.jsonl")).unwrap();
        assert_eq!(audit.lines().count(), OPEN_MAX, "and writes no audit line");
        // An answered ask makes room, and so do expired ones
        let ask = s.get(first["id"].as_str().unwrap()).unwrap();
        let answer = Answer { v: V, ask: ask.id.clone(), nonce: ask.nonce.clone(), qhash: ask.qhash.clone(),
                              choice: "deny".into(), device: "desktop".into(), ts: 52 };
        s.answer(&answer, 52).unwrap();
        assert_eq!(create(53, 60)["ok"], true);
        assert_eq!(create(54, 60)["ok"], false);
        assert_eq!(create(120, 60)["ok"], true, "the asks of 50 have expired");
    }

    #[test]
    fn test_create_prunes_old_state() {
        let s = store("prunes");
        let now = crate::clock::secs();
        let old = handle(&s, r#"{"op":"create","tool":"Bash","input":{"command":"ls"}}"#, now);
        let file = s.dir.join("asks").join(format!("{}.json", old["id"].as_str().unwrap()));
        let past = std::time::Duration::from_secs(u64::try_from(crate::ask::TTL + crate::ask::GRACE).unwrap() + 60);
        std::fs::File::options().write(true).open(&file).unwrap().set_modified(std::time::SystemTime::now() - past).unwrap();
        assert_eq!(handle(&s, r#"{"op":"create","tool":"Bash","input":{"command":"ls"}}"#, now)["ok"], true);
        assert!(!file.exists());
        assert_eq!(std::fs::read_dir(s.dir.join("asks")).unwrap().count(), 1);
    }

    #[test]
    fn test_the_socket_cannot_write_a_verdict() {
        // A container process holds only this socket: no request it can send writes a verdict.
        let s = store("noanswer");
        let r = handle(&s, r#"{"op":"create","tool":"Bash","input":{"command":"ls"}}"#, 50);
        let id = r["id"].as_str().unwrap();
        let ask = s.get(id).unwrap();
        let signed = json!({"v": V, "ask": id, "nonce": ask.nonce, "qhash": ask.qhash,
                            "choice": "allow", "device": "desktop", "ts": 51});
        for op in ["answer", "verdict", "allow", "approve", "confirm", "sign", ""] {
            let mut req = signed.clone();
            req["op"] = json!(op);
            assert_eq!(handle(&s, &req.to_string(), 51)["ok"], false, "{op}");
        }
        assert!(s.verdict(id).is_none());
        assert!(!s.dir.join("verdicts").exists());
    }

    #[test]
    fn test_serve_over_a_socket() {
        let s = store("sock");
        let sock = s.dir.join("ask.sock");
        let dir = s.dir.clone();
        let path = sock.clone();
        std::thread::spawn(move || serve(Store::new(dir), &path));
        let mut reply = None;
        for _ in 0..100 {
            reply = call(&sock, &json!({"op": "create", "tool": "Read", "input": {"file_path": "/x"}}), Duration::from_secs(2));
            if reply.is_some() {
                break;
            }
            std::thread::sleep(Duration::from_millis(20));
        }
        let reply = reply.expect("askd answers");
        assert_eq!(reply["display"], "/x");
        let mode = std::fs::metadata(&sock).unwrap().permissions().mode() & 0o777;
        assert_eq!(mode, 0o600);
        assert!(call(&s.dir.join("none.sock"), &json!({"op": "get"}), Duration::from_secs(1)).is_none());
    }
}
