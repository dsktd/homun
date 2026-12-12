//! `homund approve`: the PermissionRequest hook (what `container/permission-hook.sh` did). Reads
//! the hook input on stdin, writes `approve/requests/<id>.json` {id, tool, summary, input, agent,
//! since, timeout} (temp + rename), waits up to `APPROVE_TIMEOUT` seconds (default 60) for
//! `approve/answers/<id>` holding `deny` or {"behavior":"deny","message":REASON}, and prints the
//! decision. The record also carries `cwd`, its worktree `root`, the asking agent's `agent_name`
//! and the `risk` class (`crate::risk`). Answers can only deny: every process in a container can
//! write `answers/`, so an `allow` there would let an agent approve its own prompt; allowing is
//! the terminal's or askd's. askd, the verifier on the host (`crate::ask`, `crate::askd`), is
//! asked for an ask over `NEOMOON_ASK_SOCK` (default /run/neomoon/ask.sock); its id goes in the
//! record as `ask`, and an allow is taken only from its verdict in `NEOMOON_ASK_DIR` (default
//! /run/neomoon/ask, a read-only mount): it must name this tool and input hash, be unexpired, and
//! the directory must be the launcher's read-only mount at its own path (`trusted`; a path moved
//! by either variable gives a deny at most). The ask is made to expire
//! after `APPROVE_TIMEOUT`, when this hook stops waiting. Without askd nothing changes. The
//! marker `answers/auto-deny` denies every request at once (journaled `via "auto"`, answer
//! `deny`) telling the agent to use an MCP tool (`AUTO_DENY`). Permission cooldown
//! (`crate::cooldown`): a subagent that keeps prompting is denied for a while, the Manager never.
//! No answer in time, or anything else wrong: no output and exit 0, so the terminal prompt
//! appears. Only the Manager's own session answers (`NEOMOON_IS_ROLE` script,
//! default /opt/homun/is-role.sh, with `primary`); a headless one is answered by its broker.
//! The request file is removed on every exit but SIGKILL; SIGTERM, SIGINT and SIGHUP end the wait
//! with exit 0, as the legacy shell trap did.

use std::fs;
use std::io::Read;
use std::path::Path;
use std::path::PathBuf;
use std::process::Command;
use std::process::ExitCode;
use std::sync::atomic::AtomicBool;
use std::sync::atomic::Ordering;
use std::time::Duration;

use serde_json::Value;
use serde_json::json;

use crate::session::write_atomic_mode;

const DOC: &str = "homund approve   (PermissionRequest hook: hook input on stdin, decision on stdout)\n\
APPROVE_DIR, APPROVE_TIMEOUT, NEOMOON_IS_ROLE and NEOMOON_HEADLESS are read from the environment.\n";

fn cut(
    text: &str,
    n: usize,
) -> String {
    text.chars().take(n).collect()
}

/// The request record for the hook input `hook`, or None when it cannot be shown.
pub fn request(
    hook: &Value,
    id: &str,
    since: u64,
    timeout: u64,
) -> Option<Value> {
    let input = match &hook["tool_input"] {
        Value::Null => json!({}),
        v @ Value::Object(_) => v.clone(),
        _ => return None,
    };
    let text = |v: &Value| match v {
        Value::String(s) => s.clone(),
        other => other.to_string(),
    };
    let summary = ["command", "file_path", "url", "pattern"]
        .iter()
        .map(|k| &input[*k])
        .find(|v| !v.is_null() && **v != Value::Bool(false))
        .map_or_else(|| input.to_string(), text);
    let cutdown: Value = input
        .as_object()?
        .iter()
        .map(|(k, v)| {
            let v = v
                .as_str()
                .map_or_else(|| v.clone(), |s| Value::String(cut(s, 4000)));
            (k.clone(), v)
        })
        .collect::<serde_json::Map<_, _>>()
        .into();
    let input = if cutdown.to_string().chars().count() > 6000 {
        json!({})
    } else {
        cutdown
    };
    let cwd = PathBuf::from(hook["cwd"].as_str().unwrap_or("/"));
    let root = crate::risk::worktree_root(&cwd);
    let tool = hook["tool_name"].as_str().unwrap_or("?");
    let risk = crate::risk::classify(tool, &hook["tool_input"], &cwd, &root);
    let agent_type = hook["agent_type"].as_str().filter(|t| !t.is_empty());
    let agent = hook["agent_id"]
        .as_str()
        .filter(|a| !a.is_empty())
        .map(|a| json!({"id": a, "type": hook["agent_type"].as_str().unwrap_or("")}));
    Some(json!({
        "id": id,
        "tool": tool,
        "summary": cut(&summary, 400),
        "input": input,
        "agent": agent,
        "since": since,
        "timeout": timeout,
        "cwd": cwd,
        "root": root,
        "agent_name": agent_type.unwrap_or("main"),
        "risk": risk.name(),
    }))
}

/// The hook's stdout for an answer file's text, or None while it says nothing usable. Only a
/// deny counts: any agent could have written an `allow` there.
pub fn decision(answer: &str) -> Option<Value> {
    let out = |d: Value| json!({"hookSpecificOutput": {"hookEventName": "PermissionRequest", "decision": d}});
    match answer {
        "deny" => Some(out(
            json!({"behavior": "deny", "message": "The user denied this in Emacs"}),
        )),
        _ if answer.starts_with("{\"behavior\":\"deny\"") => {
            let row: Value = serde_json::from_str(answer).ok()?;
            let why = match &row["message"] {
                Value::Null => String::new(),
                Value::String(s) => s.clone(),
                other => other.to_string(),
            };
            Some(out(
                json!({"behavior": "deny", "message": format!("The user denied this: {}", cut(&why, 1000))}),
            ))
        }
        _ => None,
    }
}

/// The reason an auto-denied request is told (the marker `answers/auto-deny`).
const AUTO_DENY: &str = "Auto-denied by the user's setting: use an MCP tool for this (the homun emacs MCP tools, or other MCP servers listed in your tools), or, if none fits, stop and report which MCP tool you need (name, inputs, what it should do) so Tally can request one.";

/// Journals the hook's own `answer` ("deny") of `record`.
fn auto_answer(
    dir: &Path,
    record: &Value,
    answer: &str,
) {
    let line = json!({
        "time": chrono::Utc::now().format("%FT%TZ").to_string(),
        "id": record["id"], "answer": answer, "via": "auto",
        "tool": record["tool"], "summary": cut(record["summary"].as_str().unwrap_or(""), 120),
        "agent": record["agent_name"],
    });
    let _ = fs::OpenOptions::new()
        .create(true)
        .append(true)
        .open(dir.join("journal.jsonl"))
        .and_then(|mut f| std::io::Write::write_all(&mut f, format!("{line}\n").as_bytes()));
}

static STOP: AtomicBool = AtomicBool::new(false);

unsafe extern "C" {
    fn signal(
        signum: i32,
        handler: extern "C" fn(i32),
    ) -> usize;
}

extern "C" fn on_signal(_: i32) {
    STOP.store(true, Ordering::Relaxed);
}

/// Makes SIGHUP, SIGINT and SIGTERM set `STOP` instead of killing the process.
fn catch_signals() {
    for sig in [1, 2, 15] {
        // SAFETY: the handler only stores to an atomic, which is async-signal-safe.
        unsafe { signal(sig, on_signal) };
    }
}

struct Pending(PathBuf);

impl Drop for Pending {
    fn drop(&mut self) {
        let _ = fs::remove_file(&self.0);
    }
}

/// The hook's stdout for askd's `verdict` on the call `tool`/`input` at `now`, or None. A deny
/// always counts; an allow only when the verdict names this exact call, has not expired, and
/// `trusted` (its directory is not writable from here, so askd wrote it).
pub fn verdict_decision(
    verdict: &crate::ask::Verdict,
    tool: &str,
    input: &Value,
    now: i64,
    trusted: bool,
) -> Option<Value> {
    let out = |d: Value| json!({"hookSpecificOutput": {"hookEventName": "PermissionRequest", "decision": d}});
    match verdict.choice.as_str() {
        "deny" => Some(out(json!({"behavior": "deny", "message": "The user denied this"}))),
        "allow"
            if trusted
                && verdict.tool == tool
                && verdict.input_sha256 == crate::ask::input_sha256(tool, input)
                && now <= verdict.expires =>
        {
            Some(out(json!({"behavior": "allow"})))
        }
        _ => None,
    }
}

/// Where the launcher mounts askd's socket and its state (`ask-mounts` in run.nu). An allow is
/// taken only from these: `NEOMOON_ASK_SOCK` and `NEOMOON_ASK_DIR` move them for tests, and a
/// moved one is never trusted, since whoever sets them could name a socket and a directory of
/// its own.
const ASK_SOCK: &str = "/run/neomoon/ask.sock";
const ASK_DIR: &str = "/run/neomoon/ask";

/// Whether `dir` is, in the mount table `mountinfo` (the text of /proc/self/mountinfo), a mount
/// point whose topmost mount is read-only.
pub fn ro_mount_point(
    mountinfo: &str,
    dir: &str,
) -> bool {
    // Fields 5 and 6 of a line: the mount point, then the mount's own options
    mountinfo
        .lines()
        .filter_map(|line| {
            let mut fields = line.split(' ').skip(4);
            Some((fields.next()?, fields.next()?))
        })
        .filter(|(point, _)| *point == dir)
        .last()
        .is_some_and(|(_, options)| options.split(',').any(|o| o == "ro"))
}

/// Whether `dir` is out of this process's reach: a write there fails (askd's read-only mount).
fn read_only(dir: &Path) -> bool {
    let Ok(path) = std::ffi::CString::new(dir.as_os_str().as_encoded_bytes()) else {
        return false;
    };
    // SAFETY: `path` is a valid C string for the call's duration.
    dir.is_dir() && unsafe { libc::access(path.as_ptr(), libc::W_OK) } != 0
}

/// Whether a verdict in `state`, for an ask made at `socket`, is askd's: both are the launcher's
/// own paths, and `state` is itself a read-only mount in this process's mount namespace, reached
/// through no symlink. That a write fails is not enough: a process in a container can make a
/// directory of its own fail it (a read-only bind mount in a mount namespace it made, reached
/// through /proc/<pid>/root; a mode, for a hook that is not root) and link to it.
fn trusted(
    socket: &Path,
    state: &Path,
) -> bool {
    socket == Path::new(ASK_SOCK)
        && state == Path::new(ASK_DIR)
        && fs::canonicalize(state).is_ok_and(|real| real == state)
        && fs::read_to_string("/proc/self/mountinfo").is_ok_and(|table| ro_mount_point(&table, ASK_DIR))
        && read_only(state)
}

/// The ask askd made for this call, when askd is there: (its id, askd's socket, the verdict
/// directory).
fn open_ask(
    hook: &Value,
    record: &Value,
) -> Option<(String, PathBuf, PathBuf)> {
    let var = |k, d: &str| std::env::var_os(k).filter(|v| !v.is_empty()).map_or_else(|| PathBuf::from(d), PathBuf::from);
    let socket = var("NEOMOON_ASK_SOCK", ASK_SOCK);
    let state = var("NEOMOON_ASK_DIR", ASK_DIR);
    // The ask lives as long as this hook waits: one answered later would be written and unused
    let req = json!({"op": "create", "tool": record["tool"], "input": hook["tool_input"],
                     "ttl": record["timeout"],
                     "origin": {"agent": record["agent_name"], "cwd": record["cwd"]}});
    let reply = crate::askd::call(&socket, &req, Duration::from_secs(2))?;
    let id = reply["id"].as_str().filter(|id| crate::ask::valid_id(id))?;
    Some((id.to_string(), socket, state))
}

fn read_answer(path: &Path) -> Option<String> {
    let mut buf = vec![];
    fs::File::open(path)
        .ok()?
        .take(4000)
        .read_to_end(&mut buf)
        .ok()?;
    Some(String::from_utf8_lossy(&buf).into_owned())
}

pub fn run(args: &[String]) -> ExitCode {
    if args.first().is_some_and(|a| a == "help" || a == "--help") {
        print!("{DOC}");
        return ExitCode::SUCCESS;
    }
    let mut raw = String::new();
    let _ = std::io::stdin().read_to_string(&mut raw);
    let role = crate::env2::env2("NEOMOON_IS_ROLE", "HOMUN_IS_ROLE").unwrap_or("/opt/homun/is-role.sh".into());
    if !Command::new("sh")
        .args([&role, "primary"])
        .status()
        .is_ok_and(|s| s.success())
        || crate::env2::env2("NEOMOON_HEADLESS", "HOMUN_HEADLESS").is_some()
    {
        return ExitCode::SUCCESS;
    }
    let dir = std::env::var_os("APPROVE_DIR")
        .filter(|v| !v.is_empty())
        .map_or_else(
            || {
                PathBuf::from(std::env::var_os("HOME").unwrap_or_default())
                    .join("claude/.services/approve")
            },
            PathBuf::from,
        );
    let timeout: u64 = std::env::var("APPROVE_TIMEOUT")
        .ok()
        .and_then(|v| v.parse().ok())
        .unwrap_or(60);
    let (requests, answers) = (dir.join("requests"), dir.join("answers"));
    let now = crate::clock::since_epoch();
    let id = format!("{}-{}", now.as_nanos(), std::process::id());
    let Ok(hook) = serde_json::from_str::<Value>(&raw) else {
        return ExitCode::SUCCESS;
    };
    let Some(mut record) = request(&hook, &id, now.as_secs(), timeout) else {
        return ExitCode::SUCCESS;
    };
    let marker = answers.join("auto-deny");
    if marker.exists() {
        let why: String = std::fs::read_to_string(&marker)
            .unwrap_or_default()
            .trim()
            .chars()
            .take(200)
            .collect();
        let message = if why.is_empty() {
            AUTO_DENY.to_string()
        } else {
            format!("Auto-denied: {why}")
        };
        auto_answer(&dir, &record, "deny");
        println!(
            "{}",
            json!({"hookSpecificOutput": {"hookEventName": "PermissionRequest",
                "decision": {"behavior": "deny", "message": message}}})
        );
        return ExitCode::SUCCESS;
    }
    let settings = crate::cooldown::Settings::load(&answers);
    if let Some(why) = crate::cooldown::check(&dir, &settings, &record, now.as_secs()) {
        auto_answer(&dir, &record, "deny");
        let events = std::env::var_os("EVENTS_DIR").map_or_else(
            || dir.parent().unwrap_or(&dir).join("events"),
            PathBuf::from,
        );
        crate::cooldown::log_event(&events, &record, now.as_secs());
        println!(
            "{}",
            json!({"hookSpecificOutput": {"hookEventName": "PermissionRequest",
                "decision": {"behavior": "deny", "message": why}}})
        );
        return ExitCode::SUCCESS;
    }
    let ask = open_ask(&hook, &record);
    if let Some((ask_id, ..)) = &ask {
        record["ask"] = json!(ask_id);
    }
    let tool = record["tool"].as_str().unwrap_or("?").to_string();
    let req = requests.join(format!("{id}.json"));
    if fs::create_dir_all(&requests)
        .and_then(|()| fs::create_dir_all(&answers))
        .and_then(|()| write_atomic_mode(&req, &record.to_string(), 0o666))
        .is_err()
    {
        return ExitCode::SUCCESS;
    }
    let _pending = Pending(req);
    catch_signals();
    for _ in 0..timeout * 2 {
        if STOP.load(Ordering::Relaxed) {
            return ExitCode::SUCCESS;
        }
        if let Some(out) = read_answer(&answers.join(&id)).and_then(|a| decision(&a)) {
            println!("{out}");
            return ExitCode::SUCCESS;
        }
        let from_askd = ask.as_ref().and_then(|(ask_id, socket, state)| {
            let verdict = crate::ask::read_verdict(state, ask_id)?;
            verdict_decision(&verdict, &tool, &hook["tool_input"], crate::clock::secs(), trusted(socket, state))
        });
        if let Some(out) = from_askd {
            println!("{out}");
            return ExitCode::SUCCESS;
        }
        std::thread::sleep(Duration::from_millis(500));
    }
    ExitCode::SUCCESS
}

#[cfg(test)]
mod test {
    use super::*;

    #[test]
    fn test_request_summary_and_agent() {
        let hook = json!({"tool_name": "Bash", "tool_input": {"command": "ls", "x": "y"},
                          "agent_id": "a1", "agent_type": "Explore"});
        let r = request(&hook, "1-2", 5, 60).unwrap();
        assert_eq!(r["summary"], "ls");
        assert_eq!(r["agent"], json!({"id": "a1", "type": "Explore"}));
        let r = request(&json!({"tool_input": {"n": 1}}), "i", 0, 60).unwrap();
        assert_eq!(r["tool"], "?");
        assert_eq!(r["summary"], "{\"n\":1}");
        assert!(r["agent"].is_null());
        assert!(request(&json!({"tool_input": "s"}), "i", 0, 60).is_none());
        let hook =
            json!({"tool_name": "Bash", "tool_input": {"command": "rm -rf x"}, "cwd": "/tmp"});
        let r = request(&hook, "i", 0, 60).unwrap();
        assert_eq!(
            (r["risk"].as_str(), r["agent_name"].as_str()),
            (Some("destructive"), Some("main"))
        );
        assert_eq!(r["cwd"], "/tmp");
    }

    #[test]
    fn test_decisions() {
        let d = |a| decision(a).map(|v| v["hookSpecificOutput"]["decision"].clone());
        assert_eq!(d("allow"), None, "an allow in answers/ is never honoured");
        assert_eq!(d("deny").unwrap()["behavior"], "deny");
        let why = d("{\"behavior\":\"deny\",\"message\":\"no\"}").unwrap();
        assert_eq!(why["message"], "The user denied this: no");
        assert_eq!(d("allow\n"), None);
        assert_eq!(d(""), None);
    }

    #[test]
    fn test_an_allow_comes_only_from_a_trusted_verdict_for_this_call() {
        let input = json!({"command": "ls"});
        let v = crate::ask::Verdict {
            v: 1,
            ask: "ask-01".into(),
            choice: "allow".into(),
            tool: "Bash".into(),
            input_sha256: crate::ask::input_sha256("Bash", &input),
            device: "desktop".into(),
            ts: 10,
            expires: 100,
        };
        let d = |v: &crate::ask::Verdict, tool, input: &Value, now, trusted| {
            verdict_decision(v, tool, input, now, trusted).map(|o| o["hookSpecificOutput"]["decision"]["behavior"].clone())
        };
        assert_eq!(d(&v, "Bash", &input, 50, true), Some(json!("allow")));
        assert_eq!(d(&v, "Bash", &input, 50, false), None, "a verdict a container could write");
        assert_eq!(d(&v, "Bash", &json!({"command": "rm -rf /"}), 50, true), None, "another command");
        assert_eq!(d(&v, "Write", &input, 50, true), None, "another tool");
        assert_eq!(d(&v, "Bash", &input, 101, true), None, "expired");
        let deny = crate::ask::Verdict { choice: "deny".into(), ..v.clone() };
        assert_eq!(d(&deny, "Bash", &input, 500, false), Some(json!("deny")));
        let odd = crate::ask::Verdict { choice: "always".into(), ..v };
        assert_eq!(d(&odd, "Bash", &input, 50, true), None);
    }

    #[test]
    fn test_only_the_read_only_mount_at_the_launchers_path_is_trusted() {
        let table = "36 25 0:31 / /run rw,nosuid,nodev - tmpfs tmpfs rw\n\
                     611 36 0:52 /neomoon-ask /run/neomoon ro,relatime - tmpfs tmpfs rw\n\
                     612 611 259:2 /home/u/.local/state/neomoon/ask /run/neomoon/ask ro,relatime - ext4 /dev/x rw\n";
        assert!(ro_mount_point(table, "/run/neomoon/ask"));
        assert!(!ro_mount_point(table, "/run"), "a writable mount");
        assert!(!ro_mount_point(table, "/run/neomoon/as"), "not a mount point");
        assert!(!ro_mount_point(table, "/home/u/.local/state/neomoon/ask"), "a source, not a mount point");
        let over = format!("{table}700 612 0:60 / /run/neomoon/ask rw,relatime - tmpfs tmpfs rw\n");
        assert!(!ro_mount_point(&over, "/run/neomoon/ask"), "the topmost mount counts");
        let rw = "612 611 259:2 /x /run/neomoon/ask rw,relatime - ext4 /dev/x ro\n";
        assert!(!ro_mount_point(rw, "/run/neomoon/ask"), "the mount's options, not the filesystem's");
        assert!(!ro_mount_point("", "/run/neomoon/ask"));
        // What the variables can name is never trusted, whatever a write there does
        let dir = std::env::temp_dir();
        assert!(!trusted(Path::new(ASK_SOCK), &dir), "a state directory that is not the launcher's");
        assert!(!trusted(&dir.join("ask.sock"), Path::new(ASK_DIR)), "a socket that is not the launcher's");
    }

    #[test]
    fn test_read_only_sees_a_writable_dir() {
        let dir = std::env::temp_dir().join(format!("approve-ro-{}", std::process::id()));
        fs::create_dir_all(&dir).unwrap();
        assert!(!read_only(&dir));
        assert!(!read_only(&dir.join("missing")), "a missing dir is not trusted");
        let _ = fs::remove_dir_all(&dir);
    }
}
