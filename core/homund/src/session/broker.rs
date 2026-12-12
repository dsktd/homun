//! `homund session broker <dir> [claude arguments...]`: one long-lived headless `claude -p` on
//! stream-json, what container/session-broker does, with the same files and environment
//! (BROKER_SESSION_FILE, BROKER_SESSION, BROKER_WORKDIR, BROKER_PROMPT, BROKER_FRESH,
//! BROKER_COMPACT, BROKER_ROLE, BROKER_ROTATE_BYTES, BROKER_PERMIT_TIMEOUT, BROKER_STATUSLINE,
//! APPROVE_DIR, COMPACT_DIR). Every line claude prints goes to <dir>/stream.jsonl; each line of
//! the FIFO <dir>/in is a message for it; <dir>/turns indexes the turn ends, and the stream
//! rotates to stream.jsonl.1 only at a turn end, so a rotation asked for mid-turn waits for the
//! turn and drops nothing. Permission prompts become approve cards, `/compact` is sent for the
//! Emacs request while idle, the status line is fed, tasks.json is kept, and claude is started
//! again (--resume) whenever it exits.

use std::collections::HashMap;
use std::fs;
use std::fs::File;
use std::fs::OpenOptions;
use std::io::BufRead;
use std::io::BufReader;
use std::io::Write;
use std::path::Path;
use std::path::PathBuf;
use std::process::Child;
use std::process::ChildStdin;
use std::process::Command;
use std::process::ExitCode;
use std::process::Stdio;
use std::sync::Arc;
use std::sync::Mutex;
use std::sync::atomic::AtomicBool;
use std::sync::atomic::AtomicI32;
use std::sync::atomic::Ordering;
use std::thread;
use std::time::Duration;
use std::time::Instant;

use serde_json::Map;
use serde_json::Value;
use serde_json::json;

use super::cut;
use super::home;
use super::now;
use super::safe;
use super::uuid4;
use super::write_atomic;

/// A new claude drops channel events until its first turn, so a start without a BROKER_PROMPT
/// still opens with one.
pub const FIRST_TURN: &str = "Session started. Reply with one word: ready.";
/// A resumed process drops channel events until its first turn as well (after a container restart
/// every wake on the bus was marked read and lost), so a resume opens with this short turn.
pub const RESUME_TURN: &str = "Session resumed after a restart of its process. Reply with one word: ready.";
const METER_EVERY: f64 = 20.0;
const COMPACT_WAIT: f64 = 20.0;
const STREAM_FLAGS: [&str; 12] = [
    "-p",
    "--input-format",
    "stream-json",
    "--output-format",
    "stream-json",
    "--include-partial-messages",
    "--verbose",
    "--replay-user-messages",
    "--forward-subagent-text",
    "--permission-prompt-tool",
    "stdio",
    "",
];

fn env(key: &str) -> Option<String> {
    std::env::var(key).ok().filter(|v| !v.is_empty())
}

fn env_num(
    key: &str,
    fallback: u64,
) -> u64 {
    env(key).and_then(|v| v.parse().ok()).unwrap_or(fallback)
}

fn services(
    key: &str,
    name: &str,
) -> PathBuf {
    env(key).map_or_else(|| home().join("claude/.services").join(name), PathBuf::from)
}

/// The append-only output file with its index of turn ends, rotated between turns.
pub struct Stream {
    path: PathBuf,
    turns: PathBuf,
    rotate: u64,
    file: Mutex<File>,
}

impl Stream {
    pub fn open(
        dir: &Path,
        rotate: u64,
    ) -> std::io::Result<Self> {
        let path = dir.join("stream.jsonl");
        let mut file = safe::open_append(&path)?;
        // A crash can leave the last line torn: end it, so the next line does not join it.
        if safe::last_byte(&path).is_ok_and(|c| c.is_some_and(|c| c != b'\n')) {
            file.write_all(b"\n")?;
        }
        Ok(Self {
            turns: dir.join("turns"),
            path,
            rotate,
            file: Mutex::new(file),
        })
    }

    pub fn write(
        &self,
        line: &[u8],
        turn_end: bool,
    ) {
        let mut file = self.file.lock().unwrap();
        let _ = file.write_all(line);
        let _ = file.flush();
        if !turn_end {
            return;
        }
        let size = file.metadata().map_or(0, |m| m.len());
        if size > self.rotate {
            let _ = safe::rename_in_dir(&self.path, &self.path.with_file_name("stream.jsonl.1"));
            if let Ok(f) = safe::open_append(&self.path) {
                *file = f;
            }
            let _ = write_atomic(&self.turns, "0\n");
        } else if let Ok(mut index) = safe::open_append(&self.turns) {
            let _ = writeln!(index, "{size}");
        }
    }

    /// A line of the broker's own, told apart by its type.
    pub fn note(
        &self,
        subtype: &str,
        fields: Value,
    ) {
        let mut event = Map::new();
        event.insert("type".into(), "broker".into());
        event.insert("subtype".into(), subtype.into());
        event.insert("ts".into(), now().into());
        if let Value::Object(more) = fields {
            event.extend(more);
        }
        let mut line = Value::Object(event).to_string().into_bytes();
        line.push(b'\n');
        self.write(&line, subtype == "exit");
    }
}

/// Claude's line with `"at":<time>` added as its last key, so a restart of the broker folds the
/// journal with the times the live hub saw. `None` leaves the line as it was: not a JSON object, or
/// one that has an `at` already. Other readers of the journal ignore a key they do not know.
fn stamped(
    line: &[u8],
    parsed: Option<&Value>,
    at: f64,
) -> Option<Vec<u8>> {
    let object = parsed?.as_object().filter(|o| !o.contains_key("at"))?;
    let end = line.iter().rposition(|b| *b == b'}')?;
    let mut out = line[..end].to_vec();
    if !object.is_empty() {
        out.push(b',');
    }
    out.extend_from_slice(format!("\"at\":{at}").as_bytes());
    out.extend_from_slice(&line[end..]);
    Some(out)
}

/// Python's truth of a JSON value.
fn truthy(v: &Value) -> bool {
    match v {
        Value::Null => false,
        Value::Bool(b) => *b,
        Value::Number(n) => n.as_f64() != Some(0.0),
        Value::String(s) => !s.is_empty(),
        Value::Array(a) => !a.is_empty(),
        Value::Object(o) => !o.is_empty(),
    }
}

/// One permission prompt: its card in requests/ and the wait for answers/<id>.
pub struct Permit {
    tool: String,
    input: Map<String, Value>,
    agent: Option<Value>,
    id: String,
    file: PathBuf,
    answer: PathBuf,
    timeout: u64,
    cancelled: AtomicBool,
    /// The decision a shim client gave, set once: the first answer wins.
    shim: Mutex<Option<Value>>,
    /// True when the wait ran out, so the document says `expired` and not `denied`.
    expired: AtomicBool,
}

impl Permit {
    /// The decision of a shim client: deny, or the answers to an AskUserQuestion. Any other allow is
    /// refused, as in answers/: only the terminal allows. A refused decision leaves the prompt open.
    pub fn answer_from_shim(
        &self,
        decision: super::shim::Decision,
    ) -> Result<(), String> {
        let decided = match decision {
            super::shim::Decision::Allow(updated) => {
                let answers = updated.as_ref().and_then(|u| u.get("answers")).filter(|a| a.is_object());
                match answers {
                    Some(answers) if self.tool == "AskUserQuestion" => {
                        let mut merged = self.input.clone();
                        merged.insert("answers".into(), answers.clone());
                        json!({"behavior": "allow", "updatedInput": merged})
                    }
                    _ => return Err("allowing works only in the terminal".into()),
                }
            }
            super::shim::Decision::Deny(message) => {
                json!({"behavior": "deny", "message": message.filter(|m| !m.is_empty()).unwrap_or_else(|| "The user denied this in Neomoon".into())})
            }
        };
        let mut slot = self.shim.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        if slot.is_some() || self.cancelled.load(Ordering::SeqCst) || self.expired.load(Ordering::SeqCst) {
            return Err("answered".into());
        }
        *slot = Some(decided);
        Ok(())
    }

    pub fn new(
        request: &Value,
        role: &str,
        approve: &Path,
        timeout: u64,
    ) -> Self {
        let tool = request
            .get("tool_name")
            .filter(|v| truthy(v))
            .map_or("?".into(), |v| {
                v.as_str().map_or(v.to_string(), str::to_owned)
            });
        let input = request
            .get("input")
            .and_then(Value::as_object)
            .cloned()
            .unwrap_or_default();
        let agent = request
            .get("agent_id")
            .filter(|v| truthy(v))
            .cloned()
            .or_else(|| (role != "manager").then(|| Value::from(role)));
        let id = format!(
            "{}-{}",
            crate::clock::since_epoch().as_nanos(),
            std::process::id()
        );
        Self {
            tool,
            input,
            agent,
            file: approve.join("requests").join(format!("{id}.json")),
            answer: approve.join("answers").join(&id),
            id,
            timeout,
            cancelled: AtomicBool::new(false),
            shim: Mutex::new(None),
            expired: AtomicBool::new(false),
        }
    }

    pub fn summary(&self) -> String {
        let i = &self.input;
        let found = ["command", "file_path", "url", "pattern"]
            .iter()
            .filter_map(|k| i.get(*k))
            .find(|v| truthy(v));
        let text = match found {
            Some(Value::String(s)) => s.clone(),
            Some(v) => v.to_string(),
            None => Value::Object(i.clone()).to_string(),
        };
        cut(&text, 400).to_owned()
    }

    /// What the approve card reads; long strings cut as the hook cuts them.
    pub fn card(&self) -> Value {
        let shown: Map<String, Value> = self
            .input
            .iter()
            .map(|(k, v)| match v {
                Value::String(s) => (k.clone(), Value::from(cut(s, 4000))),
                _ => (k.clone(), v.clone()),
            })
            .collect();
        let shown = Value::Object(shown);
        let cwd = std::env::current_dir().unwrap_or_default();
        let root = crate::risk::worktree_root(&cwd);
        let input = if shown.to_string().len() <= 6000 {
            shown
        } else {
            json!({})
        };
        json!({
            "id": self.id,
            "tool": self.tool,
            "summary": self.summary(),
            "input": input,
            "agent": self.agent.as_ref().map(|a| json!({"id": a, "type": a})),
            "since": now() as i64,
            "timeout": self.timeout,
            "cwd": cwd,
            "root": root,
            "agent_name": self.agent.as_ref().and_then(Value::as_str).unwrap_or("main"),
            "risk": crate::risk::classify(&self.tool, &input, &cwd, &root).name(),
        })
    }

    /// The decision claude expects, after waiting for the user's answer.
    pub fn decide(&self) -> Value {
        let made = self
            .file
            .parent()
            .map_or(Ok(()), fs::create_dir_all)
            .and_then(|()| write_atomic(&self.file, &self.card().to_string()));
        if let Err(e) = made {
            return json!({"behavior": "deny", "message": format!("Could not ask the user: {e}")});
        }
        let decision = self.wait();
        let _ = fs::remove_file(&self.file);
        decision
    }

    fn wait(&self) -> Value {
        let deadline = Instant::now() + Duration::from_secs(self.timeout);
        while Instant::now() < deadline && !self.cancelled.load(Ordering::SeqCst) {
            if let Some(decision) = self.shim.lock().unwrap_or_else(std::sync::PoisonError::into_inner).clone() {
                return decision;
            }
            let answer = safe::read_bounded(&self.answer, 100_000).unwrap_or_default();
            let answer = String::from_utf8_lossy(&answer);
            let answer = answer.trim();
            if answer == "deny" {
                return json!({"behavior": "deny", "message": "The user denied this in Neomoon"});
            }
            if answer.starts_with('{') {
                return self.custom(answer);
            }
            for _ in 0..10 {
                if self.cancelled.load(Ordering::SeqCst) {
                    break;
                }
                thread::sleep(Duration::from_millis(50));
            }
        }
        if self.cancelled.load(Ordering::SeqCst) {
            return json!({"behavior": "deny", "message": "The prompt was withdrawn"});
        }
        {
            // under the slot's lock, so an answer is either taken here or refused as late
            let slot = self.shim.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
            if let Some(decision) = slot.clone() {
                return decision;
            }
            self.expired.store(true, Ordering::SeqCst);
        }
        let message = format!(
            "Nobody answered the permission prompt within {} s; it is denied",
            self.timeout
        );
        json!({"behavior": "deny", "message": message})
    }

    fn custom(
        &self,
        answer: &str,
    ) -> Value {
        let Ok(given) = serde_json::from_str::<Value>(answer) else {
            return json!({"behavior": "deny", "message": "The answer was not readable"});
        };
        if given.get("behavior").and_then(Value::as_str) != Some("allow") {
            let message = given
                .get("message")
                .filter(|m| truthy(m))
                .map_or("The user denied this".into(), |m| {
                    m.as_str().map_or(m.to_string(), str::to_owned)
                });
            return json!({"behavior": "deny", "message": message});
        }
        // Any agent can write answers/, so an allow is honoured only as the answers to an
        // AskUserQuestion (plain data); a permission is allowed in no way from here.
        match given.get("answers").or_else(|| given.pointer("/updatedInput/answers")) {
            Some(answers @ Value::Object(_)) if self.tool == "AskUserQuestion" => {
                let mut merged = self.input.clone();
                merged.insert("answers".into(), answers.clone());
                json!({"behavior": "allow", "updatedInput": merged})
            }
            _ => json!({"behavior": "deny", "message": "Allowing works only in the terminal"}),
        }
    }
}

impl Session {
    /// A control request to claude (`request` holds its subtype and fields), refused while it is down.
    fn control(
        &self,
        request: Value,
    ) -> Result<(), String> {
        if self.stdin.lock().unwrap_or_else(std::sync::PoisonError::into_inner).is_none() {
            return Err("claude is not running".into());
        }
        self.send(&json!({"type": "control_request", "request_id": uuid4().replace('-', ""), "request": request}));
        Ok(())
    }
}

/// What a client of the shim socket may do, once the role allows input (`session.shim_input`).
impl super::shim::Actor for Session {
    fn say(
        &self,
        text: &str,
        device: &str,
    ) -> Result<(), String> {
        if text.len() > SAY_MAX {
            return Err("too long".into());
        }
        let text = clean(text);
        if text.trim().is_empty() {
            return Err("text required".into());
        }
        if self.stdin.lock().unwrap_or_else(std::sync::PoisonError::into_inner).is_none() {
            return Err("claude is not running".into());
        }
        self.shim(json!({"type": "shim_user", "text": text, "device": cut(&clean(device), 64)}));
        self.send(&json!({"type": "user", "message": {"role": "user", "content": text}}));
        Ok(())
    }

    /// The request goes to the role's start script, which ends this broker and starts one on the
    /// cut copy; the note says so in the transcript, where the blocks after the cut stay as history.
    fn rewind(
        &self,
        entry: &str,
    ) -> Result<(), String> {
        let file = match env("BROKER_REWIND_FILE") {
            Some(file) => PathBuf::from(file),
            None => super::shim::rewind_file(&self.role)?,
        };
        super::shim::ask_rewind(&file, entry)?;
        self.shim(json!({"type": "shim_note", "text": "Rewind asked: the session restarts on a copy cut before that message"}));
        Ok(())
    }

    fn interrupt(&self) -> Result<(), String> {
        self.control(json!({"subtype": "interrupt"}))
    }

    fn background(&self) -> Result<(), String> {
        self.control(json!({"subtype": "background_tasks"}))
    }

    fn stop(
        &self,
        task: &str,
    ) -> Result<(), String> {
        self.control(json!({"subtype": "stop_task", "task_id": task}))
    }

    fn answer(
        &self,
        permission: &str,
        decision: super::shim::Decision,
        _device: &str,
    ) -> Result<(), String> {
        let permit = {
            let permits = self.permits.lock().unwrap();
            permits
                .iter()
                .find(|(k, _)| {
                    // the id the document shows: a string as is, anything else as its JSON
                    serde_json::from_str::<Value>(k).ok().map(|v| v.as_str().map_or_else(|| v.to_string(), str::to_owned)).as_deref() == Some(permission)
                })
                .map(|(_, p)| Arc::clone(p))
        };
        match permit {
            None => Err("answered".into()),
            Some(p) => p.answer_from_shim(decision),
        }
    }
}

/// The status line's input, rebuilt from the stream: claude -p runs no status line.
#[derive(Default)]
struct Meter {
    windows: Map<String, Value>,
    model: Option<Value>,
    cost: Option<Value>,
    /// The context in use: the last main-thread turn's prompt.
    tokens: u64,
    /// The model's context window, from the last result.
    window: Option<u64>,
    /// Milliseconds, summed over the session's results.
    duration: u64,
    last: Option<Instant>,
}

impl Meter {
    fn see(
        &mut self,
        event: &Value,
        statusline: &Path,
    ) {
        let kind = event.get("type").and_then(Value::as_str);
        match kind {
            Some("rate_limit_event") => {
                if let Some(Value::Object(w)) = event.pointer("/rate_limit_info/unifiedWindows") {
                    self.windows.extend(w.clone());
                }
            }
            Some("system") if event.get("subtype").and_then(Value::as_str) == Some("init") => {
                self.model = Some(json!({
                    "id": event.get("model"),
                    "version": event.get("claude_code_version"),
                    "cwd": event.get("cwd"),
                }));
                return; // the next rate limit or result takes the sample
            }
            Some("assistant") if !event.get("parent_tool_use_id").is_some_and(truthy) => {
                let usage = event.pointer("/message/usage");
                let count = |k: &str| usage.and_then(|u| u.get(k)).and_then(Value::as_u64).unwrap_or(0);
                self.tokens = count("input_tokens")
                    + count("cache_read_input_tokens")
                    + count("cache_creation_input_tokens");
                return; // the next rate limit or result takes the sample
            }
            Some("result") if !event.get("parent_tool_use_id").is_some_and(truthy) => {
                self.cost = event.get("total_cost_usd").cloned();
                self.duration += event.get("duration_ms").and_then(Value::as_u64).unwrap_or(0);
                if let Some(Value::Object(models)) = event.get("modelUsage") {
                    let window = models
                        .values()
                        .find_map(|m| m.get("contextWindow").and_then(Value::as_u64));
                    self.window = window.or(self.window);
                }
            }
            _ => return,
        }
        if self
            .last
            .is_none_or(|t| t.elapsed().as_secs_f64() >= METER_EVERY)
        {
            self.last = Some(Instant::now());
            self.feed(event.get("session_id"), statusline);
        }
    }

    fn limit(
        &self,
        name: &str,
    ) -> Value {
        let window = self.windows.get(name);
        let used = window
            .and_then(|w| w.get("utilization"))
            .and_then(Value::as_f64);
        json!({
            "used_percentage": used.map(|u| (u * 100.0).round() as i64),
            "resets_at": window.and_then(|w| w.get("resetsAt")),
        })
    }

    fn feed(
        &self,
        session: Option<&Value>,
        statusline: &Path,
    ) {
        let model = self.model.clone().unwrap_or_default();
        let status = json!({
            "session_id": session,
            "model": {"id": model.get("id")},
            "version": model.get("version"),
            "cwd": model.get("cwd"),
            "rate_limits": {"five_hour": self.limit("five_hour"), "seven_day": self.limit("seven_day")},
            "cost": {"total_cost_usd": self.cost, "total_duration_ms": (self.duration > 0).then_some(self.duration)},
            "context_window": {
                "context_window_size": self.window,
                "used_percentage": self.window.filter(|_| self.tokens > 0)
                    .map(|w| (self.tokens as f64 * 100.0 / w as f64).round() as i64),
            },
        });
        let Ok(mut child) = Command::new("sh")
            .arg(statusline)
            .stdin(Stdio::piped())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .spawn()
        else {
            return; // the samples are advisory
        };
        if let Some(mut stdin) = child.stdin.take() {
            let _ = stdin.write_all(status.to_string().as_bytes());
        }
        let deadline = Instant::now() + Duration::from_secs(10);
        while matches!(child.try_wait(), Ok(None)) {
            if Instant::now() >= deadline {
                let _ = child.kill();
                break;
            }
            thread::sleep(Duration::from_millis(20));
        }
        let _ = child.wait();
    }
}

const LIVE_EVERY: Duration = Duration::from_millis(100);
pub(crate) const LIVE_CHARS: usize = 6000;

pub(crate) fn tail(text: &str, n: usize) -> String {
    text.chars().skip(text.chars().count().saturating_sub(n)).collect()
}

/// The reply being written, folded from the stream's deltas into live.json (as the Python
/// broker's `Live`): {turn, text, state, tool, thinking, at}.
#[derive(Default)]
struct Live {
    turn: u64,
    text: String,
    state: String,
    tool: String,
    think: bool,
    at: f64,
    dirty: bool,
}

impl Live {
    fn set(&mut self, text: String, state: &str, tool: &str, think: bool) {
        if (&text, state, tool, think) == (&self.text, &self.state, &self.tool, self.think) {
            return;
        }
        if self.state == "idle" && state != "idle" {
            self.turn += 1;
        }
        (self.text, self.state, self.tool, self.think) = (text, state.into(), tool.into(), think);
        (self.at, self.dirty) = (now(), true);
    }

    fn fold(&mut self, event: &Value) {
        let s = |v: &Value, k: &str| v.get(k).and_then(Value::as_str).unwrap_or("").to_owned();
        if !s(event, "parent_tool_use_id").is_empty() {
            return;
        }
        let base = if self.state == "streaming" { self.text.clone() } else { String::new() };
        match s(event, "type").as_str() {
            "stream_event" => {
                let inner = event.get("event").cloned().unwrap_or_default();
                let block = inner.get("content_block").cloned().unwrap_or_default();
                let delta = inner.get("delta").cloned().unwrap_or_default();
                match s(&inner, "type").as_str() {
                    "message_start" => self.set(String::new(), "streaming", "", false),
                    "content_block_start" if s(&block, "type") == "tool_use" => {
                        self.set(base, "streaming", &s(&block, "name"), false);
                    }
                    "content_block_start" => {
                        let think = s(&block, "type") == "thinking";
                        let sep = if base.is_empty() { "" } else { "\n" };
                        let mark = if think { "∴ " } else { "" };
                        self.set(format!("{base}{sep}{mark}"), "streaming", "", think);
                    }
                    "content_block_stop" if self.state == "streaming" => {
                        self.set(base, "streaming", "", false);
                    }
                    "content_block_delta" => {
                        let more = Some(s(&delta, "text"))
                            .filter(|t| !t.is_empty())
                            .unwrap_or_else(|| s(&delta, "thinking"));
                        if !more.is_empty() {
                            let (tool, think) = (self.tool.clone(), self.think);
                            let text = tail(&format!("{base}{more}"), LIVE_CHARS * 2);
                            self.set(text, "streaming", &tool, think);
                        }
                    }
                    _ => {}
                }
            }
            "assistant" if self.state == "streaming" => {
                let text = self.text.clone();
                self.set(text, "done", "", false);
            }
            "result" => self.set(String::new(), "idle", "", false),
            "system" if s(event, "subtype") == "init" => {
                self.set(String::new(), "idle", "", false);
            }
            _ => {}
        }
    }

    /// The file's text when something changed since the last call.
    fn take(&mut self) -> Option<String> {
        let body = json!({"turn": self.turn, "text": tail(&self.text, LIVE_CHARS),
            "state": self.state, "tool": self.tool, "thinking": self.think, "at": self.at});
        std::mem::take(&mut self.dirty).then(|| body.to_string())
    }
}

/// The claude process of one session, restarted whenever it exits.
pub struct Session {
    live: Mutex<Live>,
    pub hub: Arc<super::shim::Hub>,
    dir: PathBuf,
    arguments: Vec<String>,
    pub stream: Stream,
    role: String,
    id_file: PathBuf,
    prompt: String,
    fresh: Option<PathBuf>,
    approve: PathBuf,
    statusline: PathBuf,
    permit_timeout: u64,
    child: Mutex<Option<Child>>,
    stdin: Mutex<Option<ChildStdin>>,
    permits: Mutex<HashMap<String, Arc<Permit>>>,
    seen: Mutex<HashMap<String, f64>>,
    stopping: AtomicBool,
    busy: AtomicBool,
    meter: Mutex<Meter>,
}

impl Session {
    pub fn new(
        dir: &Path,
        arguments: Vec<String>,
    ) -> std::io::Result<Self> {
        let rotate = env_num("BROKER_ROTATE_BYTES", 20 * 1024 * 1024);
        let role = env("BROKER_ROLE").or_else(|| env("CLAUDE_ROLE")).unwrap_or_default();
        Ok(Self {
            hub: super::shim::Hub::restore(&role, &dir.join("stream.jsonl")),
            live: Mutex::new(Live {
                state: "idle".into(),
                at: now(),
                dirty: true,
                ..Live::default()
            }),
            stream: Stream::open(dir, rotate)?,
            dir: dir.to_owned(),
            arguments,
            role: env("BROKER_ROLE")
                .or_else(|| env("CLAUDE_ROLE"))
                .unwrap_or_default(),
            id_file: env("BROKER_SESSION_FILE").map_or_else(|| dir.join("session"), PathBuf::from),
            prompt: env("BROKER_PROMPT").unwrap_or(FIRST_TURN.into()),
            fresh: env("BROKER_FRESH").map(PathBuf::from),
            approve: services("APPROVE_DIR", "approve"),
            statusline: env("BROKER_STATUSLINE")
                .map_or_else(|| "/opt/homun/statusline.sh".into(), PathBuf::from),
            permit_timeout: env_num("BROKER_PERMIT_TIMEOUT", 300),
            child: Mutex::new(None),
            stdin: Mutex::new(None),
            permits: Mutex::new(HashMap::new()),
            seen: Mutex::new(HashMap::new()),
            stopping: AtomicBool::new(false),
            busy: AtomicBool::new(false),
            meter: Mutex::new(Meter::default()),
        })
    }

    pub fn busy(&self) -> bool {
        self.busy.load(Ordering::SeqCst)
    }

    /// The id to run: the file's, else BROKER_SESSION, else a new one kept in the file.
    fn session_id(&self) -> String {
        let found = safe::read_bounded(&self.id_file, 200)
            .map(|b| String::from_utf8_lossy(&b).trim().to_owned())
            .unwrap_or_default();
        if !found.is_empty() {
            return found;
        }
        if let Some(given) = env("BROKER_SESSION") {
            return given;
        }
        let new = uuid4();
        let _ = write_atomic(&self.id_file, &format!("{new}\n"));
        new
    }

    /// Take the fresh marker: the next session_id() is a new session.
    fn renew(&self) {
        let Some(fresh) = &self.fresh else { return };
        if !fresh.exists() {
            return;
        }
        let _ = fs::remove_file(fresh);
        let _ = write_atomic(&self.id_file, &format!("{}\n", uuid4()));
        self.stream.note("fresh", json!({"reason": "role-recycle"}));
    }

    /// The command line, and whether it resumes a session that has turns.
    fn command(&self) -> (Vec<String>, bool) {
        let session = self.session_id();
        let name = format!("{session}.jsonl");
        let known = fs::read_dir(home().join(".claude/projects"))
            .into_iter()
            .flatten()
            .flatten()
            .any(|d| d.path().join(&name).is_file());
        let pick = if known { "--resume" } else { "--session-id" };
        // The caller's arguments first: a role's health check looks for `claude --name`
        let mut cmd = self.arguments.clone();
        cmd.extend(
            STREAM_FLAGS
                .iter()
                .filter(|f| !f.is_empty())
                .map(|f| (*f).to_owned()),
        );
        cmd.extend([pick.to_owned(), session]);
        (cmd, known)
    }

    /// The broker's own, without what marks a process as running inside another session. The
    /// role's hooks and channel servers accept the claude whose parent is CLAUDE_ROLE_PID, so
    /// that is the broker; NEOMOON_HEADLESS tells the permission hook that prompts are answered here.
    fn environment(&self) -> Vec<(String, String)> {
        let inside = [
            "CLAUDECODE",
            "CLAUDE_CODE_ENTRYPOINT",
            "CLAUDE_CODE_SSE_PORT",
            "BROKER_",
        ];
        let mut env: Vec<(String, String)> = std::env::vars()
            .filter(|(k, _)| !inside.iter().any(|p| k.starts_with(p)))
            .filter(|(k, _)| k != "HOMUN_HEADLESS" && k != "NEOMOON_HEADLESS" && k != "CLAUDE_ROLE" && k != "CLAUDE_ROLE_PID")
            .collect();
        env.push(("NEOMOON_HEADLESS".into(), "1".into()));
        env.push(("HOMUN_HEADLESS".into(), "1".into()));
        if !self.role.is_empty() {
            env.push(("CLAUDE_ROLE".into(), self.role.clone()));
            env.push(("CLAUDE_ROLE_PID".into(), std::process::id().to_string()));
        } else {
            for key in ["CLAUDE_ROLE", "CLAUDE_ROLE_PID"] {
                if let Ok(v) = std::env::var(key) {
                    env.push((key.into(), v));
                }
            }
        }
        env
    }

    pub fn send(
        &self,
        message: &Value,
    ) {
        let mut stdin = self.stdin.lock().unwrap();
        let Some(pipe) = stdin.as_mut() else { return };
        if message.get("type").and_then(Value::as_str) == Some("user") {
            self.busy.store(true, Ordering::SeqCst);
        }
        let mut line = message.to_string().into_bytes();
        line.push(b'\n');
        let _ = pipe.write_all(&line).and_then(|()| pipe.flush());
    }

    /// Hand one line of the FIFO to claude.
    pub fn say(
        &self,
        line: &str,
    ) {
        if line.len() > SAY_MAX {
            self.stream.note("refused", json!({"line": cut(line, 200), "why": "too long"}));
            return;
        }
        let mut message = if line.starts_with('{') {
            match serde_json::from_str::<Value>(line) {
                Ok(m @ Value::Object(_))
                    if matches!(
                        m.get("type").and_then(Value::as_str),
                        Some("user" | "control_request")
                    ) =>
                {
                    m
                }
                _ => {
                    self.stream.note("refused", json!({"line": cut(line, 200)}));
                    return;
                }
            }
        } else if !line.is_empty() {
            json!({"type": "user", "message": {"role": "user", "content": clean(line)}})
        } else {
            return;
        };
        if let Some(text) = message.pointer_mut("/message/content").filter(|t| t.is_string()) {
            let cleaned = clean(text.as_str().unwrap_or_default());
            *text = cleaned.into();
        }
        if message["type"] == "user" {
            let (text, device) = fifo_user(&message);
            self.shim(json!({"type": "shim_user", "text": text, "device": cut(&clean(&device), 64)}));
        }
        if message["type"] == "control_request" && message.get("request_id").is_none() {
            message["request_id"] = Value::from(uuid4().replace('-', ""));
        }
        self.send(&message);
    }

    /// Answer one can_use_tool request; runs in a thread of its own.
    fn permit(
        &self,
        request_id: Value,
        request: &Value,
    ) {
        let key = request_id.to_string();
        let permit = Arc::new(Permit::new(
            request,
            &self.role,
            &self.approve,
            self.permit_timeout,
        ));
        {
            let mut permits = self.permits.lock().unwrap();
            if permits.contains_key(&key) {
                return; // the same request again: its prompt is open already
            }
            if permits.len() >= MAX_PERMITS {
                drop(permits);
                let decision = json!({"behavior": "deny", "message": "Too many permission prompts are open"});
                let answer = json!({"subtype": "success", "request_id": request_id, "response": decision});
                self.send(&json!({"type": "control_response", "response": answer}));
                return;
            }
            permits.insert(key.clone(), permit.clone());
        }
        let fields = json!({"id": permit.id, "tool": permit.tool, "summary": permit.summary()});
        self.stream.note("asked", fields);
        let decision = permit.decide();
        self.permits.lock().unwrap().remove(&key);
        let fields = json!({"request_id": request_id, "tool": permit.tool, "decision": decision});
        self.stream.note("permission", fields);
        let allowed = decision.get("behavior").and_then(Value::as_str) == Some("allow");
        self.shim(json!({"type": "shim_permission",
            "id": request_id.as_str().map_or_else(|| request_id.to_string(), str::to_owned),
            "state": if allowed { "allowed" } else if permit.expired.load(Ordering::SeqCst) { "expired" } else { "denied" },
            "by": "user"}));
        let answer = json!({"subtype": "success", "request_id": request_id, "response": decision});
        self.send(&json!({"type": "control_response", "response": answer}));
    }

    /// A line of the broker's own for the shim document (`shim_*`): journaled with its time, in order,
    /// before the hub folds it, so a restart or `get turn` folds the same blocks. Other readers of
    /// the journal skip these types.
    fn shim(
        &self,
        mut event: Value,
    ) {
        event["at"] = now().into();
        let mut line = event.to_string().into_bytes();
        line.push(b'\n');
        self.stream.write(&line, false);
        self.hub.feed(&event);
    }

    /// Keep one line of claude's output and act on those meant for its host.
    fn handle(
        self: &Arc<Self>,
        line: &[u8],
    ) {
        let has = |needle: &[u8]| line.windows(needle.len()).any(|w| w == needle);
        let mut kind: &str = "";
        for name in [
            "result",
            "control_request",
            "control_cancel_request",
            "system",
            "rate_limit_event",
            "assistant",
        ] {
            if has(format!("\"type\":\"{name}\"").as_bytes()) {
                kind = name;
            }
        }
        let turn_end = kind == "result" && !has(b"\"parent_tool_use_id\":\"");
        let parsed = serde_json::from_slice::<Value>(line).ok();
        let at = now();
        match stamped(line, parsed.as_ref(), at) {
            Some(with_time) => self.stream.write(&with_time, turn_end),
            None => self.stream.write(line, turn_end),
        }
        if turn_end {
            self.busy.store(false, Ordering::SeqCst);
        }
        let Some(mut event) = parsed else {
            return;
        };
        if let Value::Object(o) = &mut event {
            o.entry("at").or_insert(at.into());
        }
        self.live.lock().unwrap().fold(&event);
        self.hub.feed(&event); // after the journal write above: closed blocks are on disk first
        if kind.is_empty() {
            return;
        }
        self.meter.lock().unwrap().see(&event, &self.statusline);
        let typ = event.get("type").and_then(Value::as_str);
        if typ == Some("control_request") {
            let request = event.get("request").cloned().unwrap_or_default();
            if request.get("subtype").and_then(Value::as_str) == Some("can_use_tool") {
                let id = event.get("request_id").cloned().unwrap_or_default();
                let me = Arc::clone(self);
                thread::spawn(move || me.permit(id, &request));
            }
        } else if typ == Some("control_cancel_request") {
            let key = event
                .get("request_id")
                .cloned()
                .unwrap_or_default()
                .to_string();
            if let Some(p) = self.permits.lock().unwrap().get(&key) {
                p.cancelled.store(true, Ordering::SeqCst);
            }
        } else if event.get("subtype").and_then(Value::as_str) == Some("background_tasks_changed") {
            let tasks = event
                .get("tasks")
                .and_then(Value::as_array)
                .cloned()
                .unwrap_or_default();
            self.keep_tasks(&tasks, event.get("session_id").cloned().unwrap_or_default());
        }
    }

    /// Write tasks.json: claude's list, each task with the time it was first seen.
    fn keep_tasks(
        &self,
        tasks: &[Value],
        session: Value,
    ) {
        let t = now();
        let tasks = &tasks[..tasks.len().min(MAX_TASKS)];
        let mut seen = self.seen.lock().unwrap();
        let key = |task: &Value| task.get("task_id").cloned().unwrap_or_default().to_string();
        *seen = tasks
            .iter()
            .map(|task| (key(task), *seen.get(&key(task)).unwrap_or(&t)))
            .collect();
        let listed: Vec<Value> = tasks
            .iter()
            .map(|task| {
                let mut task = task.clone();
                if let Value::Object(o) = &mut task {
                    o.insert(
                        "started".into(),
                        seen[&key(&Value::Object(o.clone()))].into(),
                    );
                }
                task
            })
            .collect();
        let text = json!({"ts": t, "session": session, "tasks": listed}).to_string();
        let _ = write_atomic(&self.dir.join("tasks.json"), &text); // advisory
    }

    fn wait_child(&self) -> i32 {
        loop {
            if let Some(child) = self.child.lock().unwrap().as_mut() {
                match child.try_wait() {
                    Ok(Some(status)) => return exit_code(status),
                    Ok(None) => {}
                    Err(_) => return -1,
                }
            } else {
                return -1;
            }
            thread::sleep(Duration::from_millis(20));
        }
    }

    pub fn run_forever(self: &Arc<Self>) {
        let me = Arc::clone(self);
        thread::spawn(move || {
            loop {
                let body = me.live.lock().unwrap().take();
                if let Some(body) = body {
                    let _ = write_atomic(&me.dir.join("live.json"), &body); // advisory
                }
                thread::sleep(LIVE_EVERY);
            }
        });
        let mut first = true;
        while !self.stopping.load(Ordering::SeqCst) {
            let again = !std::mem::take(&mut first);
            if self.hub.take_restored() || again {
                self.shim(json!({"type": "shim_restart"}));
            }
            self.renew();
            let (command, resumed) = self.command();
            let mut cmd = Command::new("claude");
            cmd.args(&command)
                .env_clear()
                .envs(self.environment())
                .stdin(Stdio::piped())
                .stdout(Stdio::piped());
            if let Some(dir) = env("BROKER_WORKDIR") {
                cmd.current_dir(dir);
            }
            let stdout = match cmd.spawn() {
                Ok(mut child) => {
                    *self.stdin.lock().unwrap() = child.stdin.take();
                    let stdout = child.stdout.take();
                    *self.child.lock().unwrap() = Some(child);
                    stdout
                }
                Err(e) => {
                    self.stream
                        .note("exit", json!({"code": 127, "error": e.to_string()}));
                    thread::sleep(Duration::from_secs(2));
                    continue;
                }
            };
            let opening = if resumed { RESUME_TURN } else { &self.prompt };
            self.send(&json!({"type": "user", "message": {"role": "user", "content": opening}}));
            if let Some(stdout) = stdout {
                let mut reader = BufReader::new(stdout);
                let mut line = Vec::new();
                while reader.read_until(b'\n', &mut line).is_ok_and(|n| n > 0) {
                    self.handle(&line);
                    line.clear();
                }
            }
            for permit in self.permits.lock().unwrap().values() {
                permit.cancelled.store(true, Ordering::SeqCst);
            }
            self.keep_tasks(&[], Value::Null);
            self.busy.store(false, Ordering::SeqCst);
            {
                // the reply is over with the process: live.json must not stay streaming
                let mut live = self.live.lock().unwrap();
                live.set(String::new(), "idle", "", false);
                if let Some(body) = live.take() {
                    let _ = write_atomic(&self.dir.join("live.json"), &body);
                }
            }
            let code = self.wait_child();
            *self.stdin.lock().unwrap() = None;
            self.stream.note("exit", json!({"code": code}));
            if !self.stopping.load(Ordering::SeqCst) {
                thread::sleep(Duration::from_secs(2));
            }
        }
    }

    /// End claude on its own terms: its input closes, then it is told, then killed.
    pub fn stop(&self) {
        self.stopping.store(true, Ordering::SeqCst);
        let pid = match self.child.lock().unwrap().as_mut() {
            Some(c) => match c.try_wait() {
                Ok(None) => c.id(),
                _ => return,
            },
            None => return,
        };
        *self.stdin.lock().unwrap() = None;
        let deadline = Instant::now() + Duration::from_secs(5);
        while Instant::now() < deadline {
            match self.child.lock().unwrap().as_mut().map(Child::try_wait) {
                Some(Ok(None)) => {}
                _ => return,
            }
            thread::sleep(Duration::from_millis(20));
        }
        // SAFETY: a plain kill(2) of our own child, which has not been reaped yet.
        unsafe { libc::kill(pid as libc::pid_t, libc::SIGTERM) };
    }
}

fn exit_code(status: std::process::ExitStatus) -> i32 {
    use std::os::unix::process::ExitStatusExt;
    status
        .code()
        .unwrap_or_else(|| -status.signal().unwrap_or(0))
}

/// The Emacs compact request, as compact-relay takes it: the newest fresh one, once.
pub struct Compact {
    dir: PathBuf,
    seen: Option<String>,
    pending: Option<i64>,
}

impl Compact {
    pub fn new(dir: PathBuf) -> Self {
        let mut c = Self {
            dir,
            seen: None,
            pending: None,
        };
        c.seen = c.read(); // a request left from before this start is not obeyed
        c
    }

    fn read(&self) -> Option<String> {
        let bytes = safe::read_bounded(&self.dir.join("emacs-request/request"), 256).ok()?;
        Some(cut(&String::from_utf8_lossy(&bytes), 64).trim().to_owned())
    }

    fn answer(
        &self,
        stamp: i64,
        text: &str,
    ) {
        let _ = write_atomic(&self.dir.join("emacs-result"), &format!("{stamp} {text}\n"));
    }

    pub fn poll(
        &mut self,
        session: &Session,
    ) {
        let line = self.read();
        if line.is_some() && line != self.seen {
            self.seen.clone_from(&line);
            let line = line.unwrap_or_default();
            let word: Vec<&str> = line.split(' ').collect();
            if let [stamp, "compact"] = word[..]
                && !stamp.is_empty()
                && stamp.bytes().all(|b| b.is_ascii_digit())
                && let Ok(stamp) = stamp.parse::<i64>()
            {
                if (0.0..=60.0).contains(&(now() - stamp as f64)) {
                    self.pending = Some(stamp);
                } else {
                    self.answer(stamp, "refused: stale request");
                }
            }
        }
        let Some(stamp) = self.pending else { return };
        if !session.busy() {
            self.pending = None;
            session.say("/compact");
            self.answer(stamp, "ok");
        } else if now() - stamp as f64 > COMPACT_WAIT {
            self.pending = None;
            self.answer(stamp, "refused: The session is busy");
        }
    }
}

/// Open permission prompts at once, and tasks kept in `tasks.json`.
const MAX_PERMITS: usize = 64;
const MAX_TASKS: usize = 512;

/// The most one line to claude's input may hold.
const SAY_MAX: usize = 64 << 10;

/// `text` without terminal escape sequences and control characters (a newline and a tab stay):
/// the words reach claude's stdin and its screen as typed text, never as a command to a terminal.
/// The text and device of a user message written to the FIFO: its content is a string, or a list
/// of text blocks (`session follow` forwards a say as one block wrapped in
/// `<channel source="user" device=".." ts="..">text</channel>`, which is unwrapped here, so the
/// transcript shows the words under the device that typed them).
pub(crate) fn fifo_user(message: &Value) -> (String, String) {
    let raw = match message.pointer("/message/content") {
        Some(Value::String(s)) => s.clone(),
        Some(Value::Array(items)) => items
            .iter()
            .filter_map(|i| i.get("text").and_then(Value::as_str))
            .collect::<Vec<_>>()
            .join("\n"),
        _ => String::new(),
    };
    let raw = clean(&raw);
    let trimmed = raw.trim();
    if let Some(rest) = trimmed.strip_prefix("<channel ") {
        if let (Some(open), Some(inner)) = (rest.find('>'), rest.strip_suffix("</channel>")) {
            let device = rest[..open]
                .split("device=\"")
                .nth(1)
                .and_then(|d| d.split('"').next())
                .unwrap_or("");
            return (inner[open + 1..].to_owned(), device.to_owned());
        }
    }
    (raw, String::new())
}

fn clean(text: &str) -> String {
    let mut out = String::with_capacity(text.len());
    let mut chars = text.chars().peekable();
    while let Some(c) = chars.next() {
        match c {
            '\u{1b}' => match chars.next() {
                Some('[') => {
                    // CSI: parameters and intermediates, then one final byte
                    for n in chars.by_ref() {
                        if ('\u{40}'..='\u{7e}').contains(&n) {
                            break;
                        }
                    }
                }
                Some(']' | 'P' | 'X' | '^' | '_') => {
                    // OSC, DCS and the like: up to BEL or ST (ESC \)
                    while let Some(n) = chars.next() {
                        if n == '\u{7}' || n == '\u{9c}' {
                            break;
                        }
                        if n == '\u{1b}' {
                            chars.next_if_eq(&'\\');
                            break;
                        }
                    }
                }
                _ => {} // ESC and its one following character
            },
            '\n' | '\t' => out.push(c),
            c if c.is_control() => {}
            c => out.push(c),
        }
    }
    out
}

/// Hand every line written to the FIFO to the session; opened read-write so it never ends.
fn read_turns(
    fifo: &Path,
    session: &Session,
) -> std::io::Result<()> {
    use std::os::unix::ffi::OsStrExt;
    use std::os::unix::fs::FileTypeExt;
    // A symlink is no FIFO of ours, even one that points at a FIFO: replace it.
    if !fs::symlink_metadata(fifo).is_ok_and(|m| m.file_type().is_fifo()) {
        let _ = fs::remove_file(fifo);
        let path = std::ffi::CString::new(fifo.as_os_str().as_bytes())?;
        // SAFETY: mkfifo(3) on a NUL-terminated path.
        if unsafe { libc::mkfifo(path.as_ptr(), 0o600) } != 0 {
            return Err(std::io::Error::last_os_error());
        }
    }
    use std::os::unix::fs::OpenOptionsExt;
    let file = OpenOptions::new().read(true).write(true).custom_flags(libc::O_NOFOLLOW | libc::O_CLOEXEC).open(fifo)?;
    let mut reader = BufReader::new(file);
    loop {
        match safe::next_line(&mut reader, SAY_MAX)? {
            safe::Line::Eof => return Ok(()),
            safe::Line::Long => session.stream.note("refused", json!({"why": "too long"})),
            safe::Line::Text(line) => session.say(String::from_utf8_lossy(&line).trim()),
        }
    }
}

static SIGNALLED: AtomicI32 = AtomicI32::new(0);

extern "C" fn on_signal(number: libc::c_int) {
    SIGNALLED.store(number, Ordering::SeqCst);
}

pub fn main(args: &[String]) -> ExitCode {
    let Some(dir) = args
        .first()
        .filter(|a| !matches!(a.as_str(), "help" | "-h" | "--help"))
    else {
        println!("{}", super::HELP);
        return if args.is_empty() {
            ExitCode::from(2)
        } else {
            ExitCode::SUCCESS
        };
    };
    let dir = PathBuf::from(dir);
    let session =
        match fs::create_dir_all(&dir).and_then(|()| Session::new(&dir, args[1..].to_vec())) {
            Ok(s) => Arc::new(s),
            Err(e) => {
                eprintln!("homund session broker: {}: {e}", dir.display());
                return ExitCode::FAILURE;
            }
        };
    for number in [libc::SIGTERM, libc::SIGINT, libc::SIGHUP] {
        // SAFETY: the handler only stores into an atomic.
        unsafe { libc::signal(number, on_signal as *const () as libc::sighandler_t) };
    }
    let actor: std::sync::Weak<Session> = Arc::downgrade(&session);
    session.hub.set_actor(actor);
    if env("BROKER_SHIM_INPUT").as_deref() == Some("true") {
        session.hub.enable_input();
    }
    let sock = dir.join("shim.sock");
    if let Err(e) = super::shim::serve(Arc::clone(&session.hub), &sock) {
        eprintln!("session broker: {}: {e}", sock.display()); // advisory
    }
    if !session.role.is_empty()
        && let Err(e) = super::past::serve(&dir, &session.role, session.id_file.clone())
    {
        eprintln!("session broker: sessions.sock: {e}"); // advisory
    }
    let me = Arc::clone(&session);
    thread::spawn(move || {
        while SIGNALLED.load(Ordering::SeqCst) == 0 {
            thread::sleep(Duration::from_millis(50));
        }
        me.stop();
    });
    if std::env::var("BROKER_COMPACT").as_deref() == Ok("1") {
        let me = Arc::clone(&session);
        thread::spawn(move || {
            let mut compact = Compact::new(services("COMPACT_DIR", "compact"));
            loop {
                compact.poll(&me);
                thread::sleep(Duration::from_secs(1));
            }
        });
    }
    let me = Arc::clone(&session);
    let fifo = dir.join("in");
    thread::spawn(move || {
        if let Err(e) = read_turns(&fifo, &me) {
            eprintln!("homund session broker: {}: {e}", fifo.display());
        }
    });
    session.run_forever();
    ExitCode::SUCCESS
}

#[cfg(test)]
mod tests {
    use super::*;

    fn scratch(name: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!("broker-test-{}-{name}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).unwrap();
        dir
    }

    #[test]
    fn assistant_usage_sets_the_context() {
        let dir = scratch("meter");
        let sample = dir.join("sample.json");
        let script = dir.join("statusline.sh");
        fs::write(&script, format!("cat > {}\n", sample.display())).unwrap();
        let mut meter = Meter::default();
        let assistant = json!({"type": "assistant", "session_id": "s", "message": {"usage": {
            "input_tokens": 10, "cache_read_input_tokens": 600, "cache_creation_input_tokens": 90}}});
        meter.see(&assistant, &script);
        assert_eq!(meter.tokens, 700);
        let result = json!({"type": "result", "session_id": "s", "modelUsage": {"m": {"contextWindow": 1000}}});
        meter.see(&result, &script);
        let fed: Value = serde_json::from_str(&fs::read_to_string(&sample).unwrap()).unwrap();
        assert_eq!(fed["context_window"]["used_percentage"], 70);
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn a_torn_last_line_is_ended_before_the_next_one() {
        let dir = scratch("torn");
        fs::write(dir.join("stream.jsonl"), "{\"type\":\"a\"}\n{\"type\":\"tor").unwrap();
        let stream = Stream::open(&dir, 1 << 20).unwrap();
        stream.write(b"{\"type\":\"b\"}\n", false);
        let lines: Vec<String> = fs::read_to_string(dir.join("stream.jsonl")).unwrap().lines().map(String::from).collect();
        assert_eq!(lines, ["{\"type\":\"a\"}", "{\"type\":\"tor", "{\"type\":\"b\"}"]);
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn a_symlinked_journal_or_turn_index_is_not_written_through() {
        use std::os::unix::fs::symlink;
        let dir = scratch("symlink-journal");
        let victim = dir.join("victim");
        fs::write(&victim, "mine\n").unwrap();
        symlink(&victim, dir.join("stream.jsonl")).unwrap();
        assert!(Stream::open(&dir, 1 << 20).is_err());
        fs::remove_file(dir.join("stream.jsonl")).unwrap();
        symlink(&victim, dir.join("turns")).unwrap();
        let stream = Stream::open(&dir, 1 << 20).unwrap();
        stream.write(b"{\"type\":\"result\"}\n", true);
        assert_eq!(fs::read_to_string(&victim).unwrap(), "mine\n");
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn a_symlinked_session_file_is_not_written_through() {
        use std::os::unix::fs::symlink;
        let dir = scratch("symlink-id");
        let victim = dir.join("victim");
        fs::write(&victim, "").unwrap();
        symlink(&victim, dir.join("session")).unwrap();
        let session = Session::new(&dir, vec![]).unwrap();
        let _ = session.session_id();
        assert_eq!(fs::read_to_string(&victim).unwrap(), "");
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn a_symlink_to_a_fifo_is_replaced_not_opened() {
        use std::os::unix::fs::FileTypeExt;
        use std::os::unix::fs::symlink;
        let dir = scratch("symlink-fifo");
        let victim = dir.join("victim");
        let c = std::ffi::CString::new(victim.to_str().unwrap()).unwrap();
        assert_eq!(unsafe { libc::mkfifo(c.as_ptr(), 0o600) }, 0);
        symlink(&victim, dir.join("in")).unwrap();
        let session = Arc::new(Session::new(&dir, vec![]).unwrap());
        let fifo = dir.join("in");
        let me = Arc::clone(&session);
        let f = fifo.clone();
        thread::spawn(move || {
            let _ = read_turns(&f, &me);
        });
        let deadline = Instant::now() + Duration::from_secs(5);
        while !fs::symlink_metadata(&fifo).is_ok_and(|m| m.file_type().is_fifo()) && Instant::now() < deadline {
            thread::sleep(Duration::from_millis(20));
        }
        assert!(fs::symlink_metadata(&fifo).unwrap().file_type().is_fifo());
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn a_shim_allow_is_kept_only_for_the_answers_to_a_question() {
        use super::super::shim::Decision;
        let ask = Permit::new(&json!({"tool_name": "AskUserQuestion", "input": {"questions": []}}), "manager", &scratch("shim-ask"), 5);
        assert!(ask.answer_from_shim(Decision::Allow(Some(json!({"command": "x"})))).is_err());
        assert_eq!(ask.answer_from_shim(Decision::Allow(Some(json!({"answers": {"q": "a"}})))), Ok(()));
        assert_eq!(ask.wait()["updatedInput"]["answers"]["q"], "a");
    }

    #[test]
    fn a_shim_answer_is_deny_only_and_counts_once() {
        use super::super::shim::Actor;
        use super::super::shim::Decision;
        let dir = scratch("shim-answer");
        fs::create_dir_all(dir.join("answers")).unwrap();
        let session = Arc::new(Session::new(&dir, vec![]).unwrap());
        let permit = Arc::new(Permit::new(&json!({"tool_name": "Bash", "input": {"command": "ls"}}), "manager", &dir, 5));
        session.permits.lock().unwrap().insert("\"p1\"".into(), Arc::clone(&permit));
        // a file allow is refused, whoever wrote it
        fs::write(&permit.answer, r#"{"behavior":"allow"}"#).unwrap();
        assert_eq!(permit.wait()["behavior"], "deny");
        fs::remove_file(&permit.answer).unwrap();
        assert!(session.answer("p1", Decision::Allow(None), "phone").is_err_and(|e| e.contains("terminal")));
        assert_eq!(session.answer("p1", Decision::Deny(None), "phone"), Ok(()));
        assert_eq!(session.answer("p1", Decision::Deny(None), "phone"), Err("answered".into()));
        assert_eq!(permit.wait()["behavior"], "deny");
        assert!(!permit.expired.load(Ordering::SeqCst));
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn a_numeric_request_id_can_be_answered_and_an_expired_prompt_refuses_a_late_answer() {
        use super::super::shim::Actor;
        use super::super::shim::Decision;
        let dir = scratch("shim-late");
        let session = Session::new(&dir, vec![]).unwrap();
        let permit = Arc::new(Permit::new(&json!({"tool_name": "Bash"}), "manager", &dir, 1));
        session.permits.lock().unwrap().insert("7".into(), Arc::clone(&permit));
        assert_eq!(session.answer("7", Decision::Deny(None), "phone"), Ok(()));
        let late = Arc::new(Permit::new(&json!({"tool_name": "Bash"}), "manager", &dir, 1));
        session.permits.lock().unwrap().insert("\"p2\"".into(), Arc::clone(&late));
        assert_eq!(late.wait()["behavior"], "deny");
        assert!(late.expired.load(Ordering::SeqCst));
        assert_eq!(session.answer("p2", Decision::Deny(None), "phone"), Err("answered".into()));
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn an_unanswered_prompt_expires_and_a_say_needs_a_running_claude() {
        use super::super::shim::Actor;
        let dir = scratch("shim-expire");
        let permit = Permit::new(&json!({"tool_name": "Bash"}), "manager", &dir, 1);
        assert_eq!(permit.wait()["behavior"], "deny");
        assert!(permit.expired.load(Ordering::SeqCst));
        let session = Session::new(&dir, vec![]).unwrap();
        assert_eq!(Actor::say(&session, "hi", "phone"), Err("claude is not running".into()));
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn a_symlinked_answer_is_not_read_and_a_big_one_is_cut() {
        use std::os::unix::fs::symlink;
        let dir = scratch("answer");
        fs::create_dir_all(dir.join("answers")).unwrap();
        let real = dir.join("real");
        fs::write(&real, "deny").unwrap();
        let permit = Permit::new(&json!({"tool_name": "Bash"}), "manager", &dir, 1);
        symlink(&real, &permit.answer).unwrap();
        let decision = permit.wait();
        assert!(decision["message"].as_str().unwrap().starts_with("Nobody answered"), "{decision}");
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn fifo_user_unwraps_a_forwarded_say() {
        let m = json!({"type": "user", "message": {"role": "user", "content": [{"type": "text",
            "text": "<channel source=\"user\" device=\"laptop\" ts=\"2026-12-05T16:16:56-05:00\">They show sending... then vanish</channel>"}]}});
        assert_eq!(fifo_user(&m), ("They show sending... then vanish".into(), "laptop".into()));
        let plain = json!({"type": "user", "message": {"content": "hi"}});
        assert_eq!(fifo_user(&plain), ("hi".into(), String::new()));
    }

    #[test]
    fn clean_strips_escape_sequences_and_control_characters() {
        assert_eq!(clean("a\u{1b}[31;1mb\u{1b}]0;title\u{7}c\u{1b}]8;;x\u{1b}\\d\u{1b}Me\u{0}f\r\u{7f}\u{85}g\th\ni"), "abcdefg\th\ni");
        assert_eq!(clean("plain ünïcode"), "plain ünïcode");
    }

    #[test]
    fn what_is_said_reaches_the_journal_clean_and_a_long_line_is_refused() {
        let dir = scratch("say");
        let session = Session::new(&dir, vec![]).unwrap();
        session.say("hi\u{1b}[2J\u{7} there");
        session.say(&"x".repeat(SAY_MAX + 1));
        let journal = fs::read_to_string(dir.join("stream.jsonl")).unwrap();
        assert!(journal.contains("\"text\":\"hi there\""), "{journal}");
        assert!(journal.contains("too long"));
        assert!(!journal.contains("xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx"));
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn prompts_and_tasks_are_bounded_and_a_repeated_request_opens_no_second_prompt() {
        let dir = scratch("bounds");
        let session = Session::new(&dir, vec![]).unwrap();
        let dummy = || Arc::new(Permit::new(&json!({}), "manager", &dir, 1));
        session.permits.lock().unwrap().insert("\"dup\"".into(), dummy());
        session.permit(json!("dup"), &json!({})); // returns at once: no prompt, no wait
        for i in 0..MAX_PERMITS {
            session.permits.lock().unwrap().insert(format!("k{i}"), dummy());
        }
        session.permit(json!("one-more"), &json!({"tool_name": "Bash"}));
        assert_eq!(session.permits.lock().unwrap().len(), MAX_PERMITS + 1);
        let tasks: Vec<Value> = (0..MAX_TASKS + 100).map(|i| json!({"task_id": i})).collect();
        session.keep_tasks(&tasks, Value::Null);
        assert_eq!(session.seen.lock().unwrap().len(), MAX_TASKS);
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn claudes_lines_are_journaled_with_their_time_and_restore_keeps_it() {
        let dir = scratch("at");
        let session = Arc::new(Session::new(&dir, vec![]).unwrap());
        let before = now();
        session.handle(br#"{"type":"stream_event","event":{"type":"message_start","message":{"id":"m1"}}}
"#);
        let journal = fs::read_to_string(dir.join("stream.jsonl")).unwrap();
        let line: Value = serde_json::from_str(journal.trim()).unwrap();
        let at = line["at"].as_f64().unwrap();
        assert!(at >= before);
        assert_eq!(line["event"]["message"]["id"], "m1");
        let back = super::super::shim::Hub::restore("manager", &dir.join("stream.jsonl"));
        let started = back.document()["turns"][0]["started"].as_f64().unwrap();
        assert_eq!(started, at);
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn nested_result_does_not_end_the_turn() {
        let dir = scratch("turn");
        let session = Arc::new(Session::new(&dir, vec![]).unwrap());
        session.busy.store(true, Ordering::SeqCst);
        let line = br#"{"type":"assistant","message":{"content":[{"type":"result"}]}}
"#;
        session.handle(line);
        assert!(session.busy());
        assert!(!dir.join("turns").exists());
        let _ = fs::remove_dir_all(&dir);
    }
}
