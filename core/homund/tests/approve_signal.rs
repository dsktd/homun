use std::io::Write;
use std::process::Command;
use std::process::Stdio;
use std::path::Path;
use std::process::Child;
use std::time::Duration;

/// The hook on spool `dir`, as the primary session, given `input` on stdin.
fn hook(
    dir: &Path,
    timeout: &str,
    input: &[u8],
) -> Child {
    let mut child = Command::new(env!("CARGO_BIN_EXE_homund"))
        .arg("approve")
        .env("APPROVE_DIR", dir)
        .env("APPROVE_TIMEOUT", timeout)
        .env("NEOMOON_IS_ROLE", "/dev/null")
        .env_remove("NEOMOON_HEADLESS")
        .env_remove("HOMUN_HEADLESS")
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .spawn()
        .unwrap();
    child.stdin.take().unwrap().write_all(input).unwrap();
    child
}

#[test]
fn test_sigterm_removes_pending_request() {
    let dir = std::env::temp_dir().join(format!("approve-sig-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    let mut child = hook(&dir, "60", br#"{"tool_name":"Bash","tool_input":{"command":"ls"}}"#);
    let requests = dir.join("requests");
    let count = || std::fs::read_dir(&requests).map_or(0, |d| d.count());
    for _ in 0..100 {
        if count() == 1 {
            break;
        }
        std::thread::sleep(Duration::from_millis(50));
    }
    assert_eq!(count(), 1, "request never appeared");
    Command::new("kill")
        .args(["-TERM", &child.id().to_string()])
        .status()
        .unwrap();
    assert!(child.wait().unwrap().success());
    assert_eq!(count(), 0, "request file left behind");
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn test_auto_deny_marker_denies_and_journals() {
    let dir = std::env::temp_dir().join(format!("approve-deny-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(dir.join("answers")).unwrap();
    std::fs::write(dir.join("answers/auto-deny"), "").unwrap();
    let child = hook(&dir, "60", br#"{"tool_name":"Bash","tool_input":{"command":"make thing"}}"#);
    let out = child.wait_with_output().unwrap();
    let text = String::from_utf8_lossy(&out.stdout);
    assert!(text.contains(r#""behavior":"deny""#) && text.contains("MCP tool"), "{text}");
    let journal = std::fs::read_to_string(dir.join("journal.jsonl")).unwrap();
    assert!(journal.contains(r#""answer":"deny""#) && journal.contains("make thing"), "{journal}");
    let _ = std::fs::remove_dir_all(&dir);
}

/// Runs the hook for one Bash call, writes `answer` to answers/<id> once the request shows,
/// and returns its stdout. APPROVE_TIMEOUT is 2 s.
fn answered(
    tag: &str,
    answer: &str,
) -> String {
    let dir = std::env::temp_dir().join(format!("approve-{tag}-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(dir.join("answers")).unwrap();
    std::fs::write(dir.join("answers/quiet"), "").unwrap();
    let child = hook(&dir, "2", br#"{"tool_name":"Bash","tool_input":{"command":"ls"},"agent_id":"a1"}"#);
    let requests = dir.join("requests");
    for _ in 0..100 {
        let id = std::fs::read_dir(&requests)
            .ok()
            .and_then(|mut d| d.next())
            .and_then(|e| e.ok())
            .map(|e| e.file_name().to_string_lossy().trim_end_matches(".json").to_owned());
        if let Some(id) = id.filter(|i| !i.ends_with(".tmp")) {
            std::fs::write(dir.join("answers").join(id), answer).unwrap();
            break;
        }
        std::thread::sleep(Duration::from_millis(50));
    }
    let out = child.wait_with_output().unwrap();
    let _ = std::fs::remove_dir_all(&dir);
    String::from_utf8_lossy(&out.stdout).into_owned()
}

#[test]
fn test_allow_answer_and_quiet_marker_allow_nothing() {
    // An agent can write answers/: neither `allow` nor the old quiet marker may allow a call.
    // No decision means the terminal prompt appears.
    let out = answered("allow", "allow");
    assert!(!out.contains(r#""allow""#) && out.trim().is_empty(), "{out}");
}

#[test]
fn test_deny_answer_still_denies() {
    let out = answered("deny", "deny");
    assert!(out.contains(r#""behavior":"deny""#), "{out}");
}
