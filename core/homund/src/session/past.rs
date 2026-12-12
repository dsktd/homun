//! The `sessions` document of a role: the sessions it has had, read only, served by its broker on
//! `<stream dir>/sessions.sock` in the shim's socket form (`docs.rs`: a snapshot, then deltas).
//!
//! `{"sessions": {<id>: {"id", "started", "ended", "bytes", "title", "current"}}}`: a session is
//! an id the role's `start.log` names (every pin, rotation and rewind writes one there) whose file
//! exists under `~/.claude/projects/*/`, and the one pinned now. `started` is the time of its
//! first entry and `ended` the file's last change (epoch seconds), `title` the first words the
//! user said in it. Only the owner reads session files: a client searches this list.

use std::collections::HashMap;
use std::fs;
use std::path::Path;
use std::path::PathBuf;
use std::sync::Arc;
use std::thread;
use std::time::Duration;
use std::time::UNIX_EPOCH;

use serde_json::Map;
use serde_json::Value;
use serde_json::json;

use super::broker::fifo_user;
use super::cut;
use super::docs::DocHub;
use super::home;
use super::safe;

const EVERY: Duration = Duration::from_secs(10);
/// The most of a start log and of a session file's start that is read.
const LOG_MAX: u64 = 512 * 1024;
const HEAD_MAX: u64 = 256 * 1024;
const TITLE_CHARS: usize = 120;

fn is_id(token: &str) -> bool {
    let b = token.as_bytes();
    b.len() == 36
        && b.iter().enumerate().all(|(i, c)| match i {
            8 | 13 | 18 | 23 => *c == b'-',
            _ => c.is_ascii_digit() || (b'a'..=b'f').contains(c),
        })
}

/// The session ids `log` names, each once, in the order it names them.
pub fn ids(log: &str) -> Vec<String> {
    let mut out: Vec<String> = Vec::new();
    for token in log.split(|c: char| !(c.is_ascii_hexdigit() || c == '-')).filter(|t| is_id(t)) {
        if !out.iter().any(|id| id == token) {
            out.push(token.to_owned());
        }
    }
    out
}

/// When the session file's text `head` starts, and the first words the user said in it (one line,
/// without a channel's tag; a line that is only markup, such as a command's output, is not words).
pub fn head_of(head: &str) -> (Option<f64>, String) {
    let (mut started, mut title) = (None, String::new());
    for entry in head.lines().filter_map(|l| serde_json::from_str::<Value>(l).ok()) {
        if started.is_none() {
            started = entry
                .get("timestamp")
                .and_then(Value::as_str)
                .and_then(|t| chrono::DateTime::parse_from_rfc3339(t).ok())
                .map(|t| t.timestamp_millis() as f64 / 1000.0);
        }
        let flag = |k: &str| entry.get(k).and_then(Value::as_bool).unwrap_or(false);
        if title.is_empty() && entry["type"] == "user" && !flag("isMeta") && !flag("isSidechain") {
            let (said, _) = fifo_user(&entry);
            let words = said.split_whitespace().collect::<Vec<_>>().join(" ");
            if !words.is_empty() && !words.starts_with('<') {
                title = cut(&words, TITLE_CHARS).to_owned();
            }
        }
        if started.is_some() && !title.is_empty() {
            break;
        }
    }
    (started, title)
}

/// A role's past sessions, with what was read of each file's start.
pub struct Past {
    log: PathBuf,
    projects: PathBuf,
    heads: HashMap<String, (Option<f64>, String)>,
}

impl Past {
    pub fn new(
        log: PathBuf,
        projects: PathBuf,
    ) -> Past {
        Past { log, projects, heads: HashMap::new() }
    }

    fn file(
        &self,
        id: &str,
    ) -> Option<PathBuf> {
        let name = format!("{id}.jsonl");
        let dirs = fs::read_dir(&self.projects).into_iter().flatten().flatten();
        dirs.map(|d| d.path().join(&name)).find(|f| fs::symlink_metadata(f).is_ok_and(|m| m.is_file()))
    }

    /// The document now; `current` is the session the role is pinned to (empty: none).
    pub fn doc(
        &mut self,
        current: &str,
    ) -> Value {
        let log = safe::read_bounded(&self.log, LOG_MAX).unwrap_or_default();
        let mut all = ids(&String::from_utf8_lossy(&log));
        if is_id(current) && !all.iter().any(|id| id == current) {
            all.push(current.to_owned());
        }
        let mut sessions = Map::new();
        for id in all {
            let Some(file) = self.file(&id) else { continue };
            let Ok(meta) = fs::metadata(&file) else { continue };
            let known = self.heads.get(&id).filter(|(_, title)| !title.is_empty()).cloned();
            let (started, title) = known.unwrap_or_else(|| {
                let text = safe::read_bounded(&file, HEAD_MAX).unwrap_or_default();
                let head = head_of(&String::from_utf8_lossy(&text));
                self.heads.insert(id.clone(), head.clone());
                head
            });
            let ended = meta.modified().ok().and_then(|t| t.duration_since(UNIX_EPOCH).ok()).map(|d| d.as_secs());
            let entry = json!({"id": id, "started": started, "ended": ended, "bytes": meta.len(),
                "title": title, "current": id == current});
            sessions.insert(id, entry);
        }
        json!({"sessions": sessions})
    }
}

/// Serve the `sessions` document of `role` on `<dir>/sessions.sock`, read again every ten seconds
/// in a thread of its own; `pin` is the file that names the role's current session.
pub fn serve(
    dir: &Path,
    role: &str,
    pin: PathBuf,
) -> std::io::Result<()> {
    let log = home().join("claude/.services").join(role).join("start.log");
    let mut past = Past::new(log, home().join(".claude/projects"));
    let current = move || {
        let read = safe::read_bounded(&pin, 200).unwrap_or_default();
        String::from_utf8_lossy(&read).trim().to_owned()
    };
    let hub = DocHub::new(past.doc(&current()));
    hub.serve(&dir.join("sessions.sock"))?;
    let hub = Arc::clone(&hub);
    thread::spawn(move || {
        loop {
            thread::sleep(EVERY);
            hub.update(past.doc(&current()));
        }
    });
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    const A: &str = "11111111-1111-4111-8111-111111111111";
    const B: &str = "22222222-2222-4222-8222-222222222222";
    const C: &str = "33333333-3333-4333-8333-333333333333";

    #[test]
    fn the_ids_of_a_start_log_are_each_named_once_in_order() {
        let log = format!(
            "1.0 start.sh: begin\n2.0 role-pin: session resume ({A})\n3.0 start.sh: rotating {A} to {B}\n\
             4.0 start.sh: rewound to {C}\n5.0 not one: 1111-22 {}\n",
            A.to_uppercase()
        );
        assert_eq!(ids(&log), [A, B, C]);
    }

    #[test]
    fn the_head_is_the_first_time_and_the_first_words_of_the_user() {
        let head = concat!(
            r#"{"type":"summary","summary":"x"}"#, "\n",
            r#"{"type":"user","isMeta":true,"timestamp":"2026-01-02T03:04:05.500Z","message":{"content":"meta"}}"#, "\n",
            r#"{"type":"user","message":{"content":"<local-command-stdout>out</local-command-stdout>"}}"#, "\n",
            r#"{"type":"user","message":{"content":[{"type":"tool_result","content":"r"}]}}"#, "\n",
            r#"{"type":"user","message":{"content":"<channel source=\"user\" device=\"d\" ts=\"t\">fix the\n  login</channel>"}}"#, "\n",
            r#"{"type":"user","message":{"content":"later"}}"#, "\n",
            "{\"type\":\"user\",\"mess",
        );
        assert_eq!(head_of(head), (Some(1767323045.5), "fix the login".to_owned()));
        assert_eq!(head_of(""), (None, String::new()));
        let long = format!(r#"{{"type":"user","message":{{"content":"{}"}}}}"#, "é".repeat(200));
        assert_eq!(head_of(&long).1.chars().count(), TITLE_CHARS);
    }

    #[test]
    fn the_document_lists_the_sessions_that_have_a_file_and_marks_the_current_one() {
        let dir = safe::tests::scratch("past");
        let project = dir.join("projects/-w");
        fs::create_dir_all(&project).unwrap();
        fs::write(dir.join("start.log"), format!("1 role-pin: session startup ({A})\n2 rotating {A} to {B}\n")).unwrap();
        fs::write(project.join(format!("{A}.jsonl")), "{\"type\":\"user\",\"message\":{\"content\":\"first\"}}\n").unwrap();
        fs::write(project.join(format!("{C}.jsonl")), "{}\n").unwrap();
        let mut past = Past::new(dir.join("start.log"), dir.join("projects"));
        let doc = past.doc(C);
        let sessions = doc["sessions"].as_object().unwrap();
        assert_eq!(sessions.keys().collect::<Vec<_>>(), [A, C], "B has no file");
        assert_eq!((&sessions[A]["title"], &sessions[A]["current"], &sessions[A]["bytes"]), (&json!("first"), &json!(false), &json!(46)));
        assert_eq!((&sessions[C]["title"], &sessions[C]["current"]), (&json!(""), &json!(true)));
        assert!(sessions[A]["ended"].as_u64().is_some_and(|t| t > 0));
        // a title that came later is read; one that is known is kept
        fs::write(project.join(format!("{C}.jsonl")), "{\"type\":\"user\",\"message\":{\"content\":\"now\"}}\n").unwrap();
        fs::write(project.join(format!("{A}.jsonl")), "{}\n").unwrap();
        let doc = past.doc(C);
        assert_eq!(doc["sessions"][C]["title"], "now");
        assert_eq!(doc["sessions"][A]["title"], "first");
        // a session the log does not name is listed only while it is the current one
        assert_eq!(past.doc("")["sessions"].as_object().unwrap().keys().collect::<Vec<_>>(), [A]);
        assert_eq!(Past::new(dir.join("none"), dir.join("none")).doc(""), json!({"sessions": {}}));
    }
}
