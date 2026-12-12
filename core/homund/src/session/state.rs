//! The session document (v1) and the pure fold from Claude Code's stream-json into deltas
//! (design/session-shim/DESIGN.md). No I/O: `fold_in_place` reads a state and one event and returns the
//! deltas; `apply` makes a delta true. `apply` over `fold_in_place`'s output reproduces the folded state, so a
//! client holding a snapshot and the deltas after it ends where the owner is.
//!
//! Besides Claude Code's own lines, `fold` takes four lines the broker writes itself:
//! `{"type":"shim_user","text","device"}`, `{"type":"shim_permission","id","state","by"}`,
//! `{"type":"shim_restart","epoch"}` and `{"type":"shim_note","text"}`. Any line may carry `"at"`
//! (epoch seconds), the only clock the fold has.

use std::collections::HashMap;
use std::collections::VecDeque;

use serde::Deserialize;
use serde::Serialize;
use serde_json::Map;
use serde_json::Value;
use serde_json::json;

use super::broker::LIVE_CHARS;
use super::broker::fifo_user;
use super::broker::tail;

pub const VERSION: u32 = 1;

#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum Mode {
    #[default]
    Headless,
    Terminal,
}

#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum RunState {
    #[default]
    Idle,
    Running,
    Waiting,
    Ended,
}

#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
pub struct Session {
    pub v: u32,
    pub id: String,
    pub role: String,
    pub backend: String,
    pub mode: Mode,
    pub model: String,
    pub cwd: String,
    pub state: RunState,
    pub started: f64,
    pub epoch: String,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum TurnState {
    Running,
    Done,
    Interrupted,
    Failed,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct Turn {
    pub id: String,
    pub n: u64,
    pub state: TurnState,
    pub started: f64,
    pub ended: Option<f64>,
    pub usage: Option<Value>,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum BlockState {
    Open,
    Closed,
}

/// What a block is. `text_fallback` on the block lets a client draw a type it does not know.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum Kind {
    Text { text: String },
    Thinking { text: String },
    ToolUse {
        #[serde(default)]
        use_id: String,
        tool: String,
        input: Value,
        started: f64,
    },
    ToolResult { tool_use: String, ok: bool, text: String, truncated: bool },
    User { text: String, device: String },
    Note { text: String },
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct Block {
    pub id: String,
    pub turn: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub agent: Option<String>,
    #[serde(flatten)]
    pub kind: Kind,
    pub state: BlockState,
    pub text_fallback: String,
}

/// Today's live.json: the reply being written.
#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
pub struct Stream {
    pub message: String,
    pub block: String,
    pub text_tail: String,
    pub tool: String,
    pub input_partial: String,
    pub at: f64,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum PermissionState {
    Asked,
    Allowed,
    Denied,
    Expired,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct Permission {
    pub id: String,
    pub block: String,
    pub tool: String,
    pub input: Value,
    pub state: PermissionState,
    pub by: String,
    pub at: f64,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct Todo {
    pub id: String,
    pub text: String,
    pub state: String,
    pub first_seen: f64,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct Agent {
    pub id: String,
    pub parent_block: String,
    #[serde(rename = "type")]
    pub kind: String,
    pub state: String,
    pub task_id: String,
}

#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
pub struct Usage {
    pub context_tokens: u64,
    pub cost_usd: f64,
    pub rate_limits: Map<String, Value>,
    pub at: f64,
}

#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
pub struct State {
    pub session: Session,
    pub turns: Vec<Turn>,
    pub blocks: Vec<Block>,
    pub stream: Stream,
    pub permissions: Vec<Permission>,
    pub todos: Vec<Todo>,
    pub agents: Vec<Agent>,
    pub usage: Usage,
    /// Blocks the owner has pruned off the front: block ids and delta paths count from the start of
    /// the journal, not of the memory. Not part of the document.
    #[serde(skip)]
    pub dropped: usize,
    /// Content items each assistant message has delivered so far: Claude Code sends one line per
    /// block, so the next line's items continue the stream index. Not part of the document.
    #[serde(skip)]
    pub delivered: Delivered,
    /// The session file's entry of each user block (`Entries`), for the `rewind` op. Not part of
    /// the document.
    #[serde(skip)]
    pub entries: Entries,
}

/// A scratch map that never makes two documents differ.
#[derive(Clone, Debug, Default)]
pub struct Delivered(HashMap<String, usize>);

impl PartialEq for Delivered {
    fn eq(&self, _: &Self) -> bool {
        true
    }
}

/// The most user blocks whose session entry is kept.
const ENTRIES: usize = 1024;

/// The uuid of the session file's entry for a user block, by block id, oldest first: claude names
/// it when it replays the message (`--replay-user-messages`). Like `Delivered`, it never makes two
/// documents differ.
#[derive(Clone, Debug, Default)]
pub struct Entries(VecDeque<(String, String)>);

impl PartialEq for Entries {
    fn eq(&self, _: &Self) -> bool {
        true
    }
}

impl Entries {
    /// The entry of the block `id`, when claude has named it.
    pub fn of(
        &self,
        id: &str,
    ) -> Option<&str> {
        self.0.iter().find(|(block, _)| block == id).map(|(_, uuid)| uuid.as_str())
    }

    fn keep(
        &mut self,
        id: String,
        uuid: String,
    ) {
        self.0.push_back((id, uuid));
        while self.0.len() > ENTRIES {
            self.0.pop_front();
        }
    }
}

impl State {
    pub fn new(
        role: &str,
        backend: &str,
        mode: Mode,
        epoch: &str,
    ) -> State {
        State {
            session: Session {
                v: VERSION,
                role: role.into(),
                backend: backend.into(),
                mode,
                epoch: epoch.into(),
                ..Session::default()
            },
            ..State::default()
        }
    }

    /// A reader refuses a document it cannot read: a higher `v`.
    pub fn parse(text: &str) -> Result<State, String> {
        let value: Value = serde_json::from_str(text).map_err(|e| e.to_string())?;
        let v = value.pointer("/session/v").and_then(Value::as_u64).unwrap_or(0);
        if v > u64::from(VERSION) {
            return Err(format!("session state v{v} is newer than v{VERSION}"));
        }
        serde_json::from_value(value).map_err(|e| e.to_string())
    }
}

/// `set` replaces (or creates an object key), `append` adds text to a string, `add` pushes onto
/// an array, `remove` deletes an array element or object key. `path` is a JSON pointer.
#[derive(Clone, Copy, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum Op {
    Set,
    Append,
    Add,
    Remove,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct Delta {
    pub op: Op,
    pub path: String,
    #[serde(default)]
    pub value: Value,
}

/// Make one delta true. A delta that does not fit the document is an error and changes nothing.
pub fn apply(
    state: &mut State,
    delta: &Delta,
) -> Result<(), String> {
    let path = delta.path.strip_prefix('/').ok_or("path must start with /")?;
    let segs: Vec<&str> = path.split('/').collect();
    let (head, rest) = (segs[0], &segs[1..]);
    match head {
        "session" => through(&mut state.session, delta, rest),
        "stream" => through(&mut state.stream, delta, rest),
        "usage" => through(&mut state.usage, delta, rest),
        "turns" => list(&mut state.turns, delta, rest),
        "blocks" => {
            if let (Op::Append, [i, "text"], Value::String(more)) = (delta.op, rest, &delta.value) {
                let at = index(i, state.blocks.len())?;
                return match &mut state.blocks[at].kind {
                    Kind::Text { text } | Kind::Thinking { text } => {
                        text.push_str(more);
                        Ok(())
                    }
                    _ => Err(format!("{} is not a string", delta.path)),
                };
            }
            list(&mut state.blocks, delta, rest)
        }
        "permissions" => list(&mut state.permissions, delta, rest),
        "todos" => list(&mut state.todos, delta, rest),
        "agents" => list(&mut state.agents, delta, rest),
        _ => Err(format!("no {}", delta.path)),
    }
}

/// A delta below one list: add, replace or remove an element, or change inside one.
fn list<T: Serialize + serde::de::DeserializeOwned>(
    items: &mut Vec<T>,
    delta: &Delta,
    rest: &[&str],
) -> Result<(), String> {
    let from = |v: &Value| serde_json::from_value::<T>(v.clone()).map_err(|e| e.to_string());
    match (delta.op, rest) {
        (Op::Add, []) => items.push(from(&delta.value)?),
        (Op::Set, [i]) => {
            let at = index(i, items.len())?;
            items[at] = from(&delta.value)?;
        }
        (Op::Remove, [i]) => {
            let at = index(i, items.len())?;
            items.remove(at);
        }
        (_, [i, deeper @ ..]) if !deeper.is_empty() => {
            let at = index(i, items.len())?;
            through(&mut items[at], delta, deeper)?;
        }
        _ => return Err(format!("{:?} does not fit {}", delta.op, delta.path)),
    }
    Ok(())
}

/// A delta inside one small part of the document, applied on its JSON and read back.
fn through<T: Serialize + serde::de::DeserializeOwned>(
    part: &mut T,
    delta: &Delta,
    rest: &[&str],
) -> Result<(), String> {
    let mut doc = serde_json::to_value(&*part).map_err(|e| e.to_string())?;
    if rest.is_empty() {
        if delta.op != Op::Set {
            return Err(format!("{:?} does not fit {}", delta.op, delta.path));
        }
        doc = delta.value.clone();
    } else {
        edit(&mut doc, delta, &format!("/{}", rest.join("/")))?;
    }
    *part = serde_json::from_value(doc).map_err(|e| e.to_string())?;
    Ok(())
}

fn unescape(key: &str) -> String {
    key.replace("~1", "/").replace("~0", "~")
}

fn edit(
    doc: &mut Value,
    delta: &Delta,
    pointer: &str,
) -> Result<(), String> {
    if delta.op == Op::Add {
        match doc.pointer_mut(pointer) {
            Some(Value::Array(a)) => a.push(delta.value.clone()),
            _ => return Err(format!("{} is not an array", delta.path)),
        }
        return Ok(());
    }
    let (parent, last) = pointer.rsplit_once('/').ok_or("path must start with /")?;
    let node = doc.pointer_mut(parent).ok_or_else(|| format!("no {parent}"))?;
    match (delta.op, node) {
        (Op::Set, Value::Object(o)) => {
            o.insert(unescape(last), delta.value.clone());
        }
        (Op::Set, Value::Array(a)) => {
            let at = index(last, a.len())?;
            a[at] = delta.value.clone();
        }
        (Op::Append, Value::Object(o)) => match (o.get_mut(&unescape(last)), &delta.value) {
            (Some(Value::String(s)), Value::String(more)) => s.push_str(more),
            _ => return Err(format!("{} is not a string", delta.path)),
        },
        (Op::Remove, Value::Array(a)) => {
            let at = index(last, a.len())?;
            a.remove(at);
        }
        (Op::Remove, Value::Object(o)) => {
            o.remove(&unescape(last));
        }
        _ => return Err(format!("{:?} does not fit {}", delta.op, delta.path)),
    }
    Ok(())
}

fn index(
    text: &str,
    len: usize,
) -> Result<usize, String> {
    text.parse::<usize>()
        .ok()
        .filter(|i| *i < len)
        .ok_or_else(|| format!("no index {text}"))
}

struct Fold<'a> {
    state: &'a mut State,
    out: Vec<Delta>,
    at: f64,
}

fn text_of(content: &Value) -> String {
    match content {
        Value::String(s) => s.clone(),
        Value::Array(items) => items
            .iter()
            .filter_map(|i| i.get("text").and_then(Value::as_str))
            .collect::<Vec<_>>()
            .join("\n"),
        _ => String::new(),
    }
}

/// The most of one tool input (a string in it, or the partial JSON while it streams) the document
/// holds. The full text stays in the journal.
pub const INPUT_CAP: usize = 64 * 1024;

/// `input` with every string past `INPUT_CAP` bytes cut there and marked.
fn cap_input(input: Value) -> Value {
    match input {
        Value::String(s) if s.len() > INPUT_CAP => {
            let mut end = INPUT_CAP;
            while !s.is_char_boundary(end) {
                end -= 1;
            }
            Value::String(format!("{}… [truncated: {} bytes, the rest is in the journal]", &s[..end], s.len()))
        }
        Value::Array(items) => Value::Array(items.into_iter().map(cap_input).collect()),
        Value::Object(map) => Value::Object(map.into_iter().map(|(k, v)| (k, cap_input(v))).collect()),
        other => other,
    }
}

fn str_at<'a>(
    v: &'a Value,
    k: &str,
) -> &'a str {
    v.get(k).and_then(Value::as_str).unwrap_or("")
}

fn fallback(kind: &Kind) -> String {
    match kind {
        Kind::Text { text } | Kind::Note { text } | Kind::User { text, .. } => text.clone(),
        Kind::Thinking { text } => format!("(thinking) {text}"),
        Kind::ToolUse { tool, input, .. } => {
            let arg = input
                .as_object()
                .and_then(|o| o.values().find_map(Value::as_str))
                .unwrap_or("");
            format!("[{tool}] {}", tail(arg, 120))
        }
        Kind::ToolResult { ok, text, .. } => {
            format!("{} {}", if *ok { "ok" } else { "error" }, tail(text, 200))
        }
    }
}

impl Fold<'_> {
    fn emit(
        &mut self,
        op: Op,
        path: String,
        value: Value,
    ) {
        let delta = Delta { op, path, value };
        if apply(self.state, &delta).is_ok() {
            self.out.push(delta);
        }
    }

    fn set(
        &mut self,
        path: &str,
        value: impl Into<Value>,
    ) {
        self.emit(Op::Set, path.into(), value.into());
    }

    fn running_turn(&self) -> Option<usize> {
        self.state.turns.iter().rposition(|t| t.state == TurnState::Running)
    }

    fn turn(&mut self) -> String {
        if let Some(i) = self.running_turn() {
            return self.state.turns[i].id.clone();
        }
        let n = self.state.turns.len() as u64 + 1;
        let turn = Turn {
            id: format!("t{n}"),
            n,
            state: TurnState::Running,
            started: self.at,
            ended: None,
            usage: None,
        };
        let id = turn.id.clone();
        self.emit(Op::Add, "/turns".into(), json!(turn));
        self.set("/session/state", "running");
        id
    }

    fn end_turn(
        &mut self,
        state: &str,
    ) {
        for i in 0..self.state.blocks.len() {
            if self.state.blocks[i].state == BlockState::Open {
                self.set(&format!("/blocks/{i}/state"), "closed");
                let fb = fallback(&self.state.blocks[i].kind);
                self.set(&format!("/blocks/{i}/text_fallback"), fb);
            }
        }
        if let Some(i) = self.running_turn() {
            self.set(&format!("/turns/{i}/state"), state);
            self.set(&format!("/turns/{i}/ended"), self.at);
        }
        for i in 0..self.state.permissions.len() {
            if self.state.permissions[i].state == PermissionState::Asked {
                self.set(&format!("/permissions/{i}/state"), "expired");
                self.set(&format!("/permissions/{i}/at"), self.at);
            }
        }
        self.set("/stream", json!(Stream::default()));
        self.set("/session/state", "idle");
    }

    fn block_index(
        &self,
        id: &str,
    ) -> Option<usize> {
        self.state.blocks.iter().position(|b| b.id == id)
    }

    /// Add the block, or replace the one with that id (the assistant line closes what the stream opened).
    fn put(
        &mut self,
        id: String,
        agent: Option<String>,
        kind: Kind,
        state: BlockState,
    ) {
        let turn = self.turn();
        let block = Block { text_fallback: fallback(&kind), id: id.clone(), turn, agent, kind, state };
        match self.block_index(&id) {
            Some(i) => self.set(&format!("/blocks/{i}"), json!(block)),
            None => self.emit(Op::Add, "/blocks".into(), json!(block)),
        }
    }

    fn content_kind(
        &self,
        item: &Value,
    ) -> Option<Kind> {
        Some(match str_at(item, "type") {
            "text" => Kind::Text { text: str_at(item, "text").into() },
            "thinking" => Kind::Thinking { text: str_at(item, "thinking").into() },
            "tool_use" => Kind::ToolUse {
                use_id: str_at(item, "id").into(),
                tool: str_at(item, "name").into(),
                input: cap_input(item.get("input").cloned().unwrap_or_default()),
                started: self.at,
            },
            _ => return None,
        })
    }

    fn stream_event(
        &mut self,
        inner: &Value,
    ) {
        let message = self.state.stream.message.clone();
        let id = |i: &Value| format!("{message}:{}", i.get("index").and_then(Value::as_u64).unwrap_or(0));
        match str_at(inner, "type") {
            "message_start" => {
                self.turn();
                let mid = inner.pointer("/message/id").and_then(Value::as_str).unwrap_or("");
                let stream = Stream { message: mid.into(), at: self.at, ..Stream::default() };
                self.set("/stream", json!(stream));
            }
            "content_block_start" => {
                let block = inner.get("content_block").cloned().unwrap_or_default();
                if let Some(kind) = self.content_kind(&block) {
                    let tool = match &kind {
                        Kind::ToolUse { tool, .. } => tool.clone(),
                        _ => String::new(),
                    };
                    self.put(id(inner), None, kind, BlockState::Open);
                    self.set("/stream/block", id(inner));
                    self.set("/stream/tool", tool);
                    self.set("/stream/text_tail", "");
                    self.set("/stream/input_partial", "");
                }
            }
            "content_block_delta" => {
                let Some(i) = self.block_index(&id(inner)) else { return };
                let delta = inner.get("delta").cloned().unwrap_or_default();
                let more = ["text", "thinking"].iter().map(|k| str_at(&delta, k)).find(|t| !t.is_empty());
                if let Some(more) = more {
                    self.emit(Op::Append, format!("/blocks/{i}/text"), json!(more));
                    let full = match &self.state.blocks[i].kind {
                        Kind::Text { text } | Kind::Thinking { text } => text.clone(),
                        _ => String::new(),
                    };
                    self.set("/stream/text_tail", tail(&full, LIVE_CHARS));
                } else if let Some(part) = delta.get("partial_json").and_then(Value::as_str) {
                    // Past the cap the rest stays in the journal only.
                    if self.state.stream.input_partial.len() < INPUT_CAP {
                        self.emit(Op::Append, "/stream/input_partial".into(), json!(part));
                    }
                }
                self.set("/stream/at", self.at);
            }
            "content_block_stop" => {
                if let Some(i) = self.block_index(&id(inner)) {
                    self.set(&format!("/blocks/{i}/state"), "closed");
                    let fb = fallback(&self.state.blocks[i].kind);
                    self.set(&format!("/blocks/{i}/text_fallback"), fb);
                }
            }
            _ => {}
        }
    }

    fn assistant(
        &mut self,
        event: &Value,
        agent: Option<String>,
    ) {
        let message = event.get("message").cloned().unwrap_or_default();
        let mid = str_at(&message, "id").to_owned();
        let items = message.get("content").and_then(Value::as_array).cloned().unwrap_or_default();
        let first = self.state.delivered.0.get(&mid).copied().unwrap_or(0);
        if self.state.delivered.0.len() > 256 {
            self.state.delivered.0.clear();
        }
        self.state.delivered.0.insert(mid.clone(), first + items.len());
        for (n, item) in items.iter().enumerate() {
            let Some(mut kind) = self.content_kind(item) else { continue };
            let id = format!("{mid}:{}", first + n);
            if let (Kind::ToolUse { started, .. }, Some(i)) = (&mut kind, self.block_index(&id)) {
                if let Kind::ToolUse { started: first, .. } = &self.state.blocks[i].kind {
                    *started = *first;
                }
            }
            if let Kind::ToolUse { tool, input, .. } = &kind {
                let use_id = str_at(item, "id").to_owned();
                let known = self.state.agents.iter().any(|a| a.id == use_id);
                if matches!(tool.as_str(), "Task" | "Agent") && !known {
                    let agent = Agent {
                        id: use_id,
                        parent_block: id.clone(),
                        kind: str_at(input, "subagent_type").into(),
                        state: "running".into(),
                        task_id: String::new(),
                    };
                    self.emit(Op::Add, "/agents".into(), json!(agent));
                }
            }
            self.put(id, agent.clone(), kind, BlockState::Closed);
        }
        if let (None, Some(u)) = (&agent, message.get("usage")) {
            let n = |k: &str| u.get(k).and_then(Value::as_u64).unwrap_or(0);
            let tokens = n("input_tokens") + n("cache_read_input_tokens") + n("cache_creation_input_tokens");
            self.set("/usage/context_tokens", tokens);
            self.set("/usage/at", self.at);
        }
    }

    fn user(
        &mut self,
        event: &Value,
        agent: Option<String>,
    ) {
        if agent.is_none() {
            self.replayed(event);
        }
        let items = event.pointer("/message/content").and_then(Value::as_array).cloned().unwrap_or_default();
        for item in items.iter().filter(|i| str_at(i, "type") == "tool_result") {
            let text = text_of(item.get("content").unwrap_or(&Value::Null));
            let truncated = text.chars().count() > 4000;
            let use_id = str_at(item, "tool_use_id").to_owned();
            let ok = !item.get("is_error").and_then(Value::as_bool).unwrap_or(false);
            let kind = Kind::ToolResult { tool_use: use_id.clone(), ok, text: tail(&text, 4000), truncated };
            self.put(format!("r:{use_id}"), agent.clone(), kind, BlockState::Closed);
            if let Some(i) = self.state.agents.iter().position(|a| a.id == use_id) {
                // a background agent's result only says it launched: its task id (the result's
                // `agentId`) names it, and its task notification ends it
                let launched = ["tool_use_result", "toolUseResult"]
                    .iter()
                    .filter_map(|k| event.get(*k))
                    .find(|r| str_at(r, "status") == "async_launched" && !str_at(r, "agentId").is_empty());
                match launched {
                    Some(r) => self.set(&format!("/agents/{i}/task_id"), str_at(r, "agentId")),
                    None => self.set(&format!("/agents/{i}/state"), if ok { "done" } else { "failed" }),
                }
            }
        }
    }

    /// A message the user sent by channel (source `cal` or `user`, or a plugin's
    /// `plugin:<name>:cal|user`) reaches claude without the shim, so no user block exists for
    /// it: make one from claude's own event, with its entry.
    /// The same entry never makes a second block.
    fn from_channel(
        &mut self,
        event: &Value,
    ) -> bool {
        let uuid = str_at(event, "uuid");
        let channel = event.pointer("/origin/kind").and_then(Value::as_str) == Some("channel");
        let (text, device) = fifo_user(event);
        let raw = text_of(event.pointer("/message/content").unwrap_or(&Value::Null));
        let tag = raw.trim_start().strip_prefix("<channel source=\"").unwrap_or("");
        let source = tag.split('"').next().unwrap_or("");
        let from_user = matches!(source.rsplit(':').next(), Some("cal" | "user"));
        if uuid.is_empty() || !channel || !from_user || text == raw {
            return false;
        }
        if !self.state.entries.0.iter().any(|(_, u)| u == uuid) {
            let id = format!("u{}", self.state.dropped + self.state.blocks.len());
            let kind = Kind::User { text, device };
            self.put(id.clone(), None, kind, BlockState::Closed);
            self.state.entries.keep(id, uuid.to_owned());
        }
        true
    }

    /// claude's replay of a message names its entry in the session file (`uuid`): keep it for the
    /// oldest user block with the same words that has none yet. A replay with an `origin` (a
    /// channel, a task notification) or marked synthetic is not something the user said here.
    fn replayed(
        &mut self,
        event: &Value,
    ) {
        if self.from_channel(event) {
            return;
        }
        let uuid = str_at(event, "uuid");
        let flag = |k: &str| event.get(k).and_then(Value::as_bool).unwrap_or(false);
        let foreign = event.get("origin").is_some_and(|o| !o.is_null());
        if uuid.is_empty() || !flag("isReplay") || flag("isSynthetic") || foreign {
            return;
        }
        let said = text_of(event.pointer("/message/content").unwrap_or(&Value::Null));
        let (inner, _) = fifo_user(event); // a line of the FIFO shows without its channel tag
        let entries = &self.state.entries;
        let block = self.state.blocks.iter().find(|b| match &b.kind {
            Kind::User { text, .. } => {
                !text.is_empty() && (*text == said || *text == inner) && entries.of(&b.id).is_none()
            }
            _ => false,
        });
        if let Some(id) = block.map(|b| b.id.clone()) {
            self.state.entries.keep(id, uuid.to_owned());
        }
    }

    fn event(
        &mut self,
        event: &Value,
    ) {
        let agent = Some(str_at(event, "parent_tool_use_id"))
            .filter(|s| !s.is_empty())
            .map(String::from);
        match str_at(event, "type") {
            "system" => match str_at(event, "subtype") {
                "init" => {
                    self.set("/session/id", str_at(event, "session_id"));
                    self.set("/session/model", str_at(event, "model"));
                    self.set("/session/cwd", str_at(event, "cwd"));
                    self.set("/session/started", self.at);
                    self.set("/session/state", "idle");
                }
                "compact_boundary" => self.note("Context compacted"),
                "background_tasks_changed" => self.tasks(event),
                _ => {}
            },
            "stream_event" if agent.is_none() => {
                self.stream_event(&event.get("event").cloned().unwrap_or_default());
            }
            "assistant" => self.assistant(event, agent),
            "user" => self.user(event, agent),
            "result" if agent.is_none() => self.result(event),
            "rate_limit_event" => {
                if let Some(Value::Object(w)) = event.pointer("/rate_limit_info/unifiedWindows") {
                    for (k, v) in w {
                        let key = k.replace('~', "~0").replace('/', "~1");
                        self.set(&format!("/usage/rate_limits/{key}"), v.clone());
                    }
                }
            }
            "control_request" if event.pointer("/request/subtype").and_then(Value::as_str) == Some("can_use_tool") => {
                let request = event.get("request").cloned().unwrap_or_default();
                let permission = Permission {
                    id: str_at(event, "request_id").into(),
                    block: str_at(&request, "tool_use_id").into(),
                    tool: str_at(&request, "tool_name").into(),
                    input: cap_input(request.get("input").cloned().unwrap_or_default()),
                    state: PermissionState::Asked,
                    by: String::new(),
                    at: self.at,
                };
                self.emit(Op::Add, "/permissions".into(), json!(permission));
                self.set("/session/state", "waiting");
            }
            "control_cancel_request" => self.answer(str_at(event, "request_id"), "expired", ""),
            "shim_permission" => self.answer(str_at(event, "id"), str_at(event, "state"), str_at(event, "by")),
            "shim_user" => {
                let kind = Kind::User { text: str_at(event, "text").into(), device: str_at(event, "device").into() };
                let id = format!("u{}", self.state.dropped + self.state.blocks.len());
                self.put(id, None, kind, BlockState::Closed);
            }
            "shim_note" => self.note(str_at(event, "text")),
            "shim_restart" => {
                self.end_turn("interrupted");
                self.set("/session/epoch", str_at(event, "epoch"));
                self.note("Session restarted");
            }
            _ => {}
        }
    }

    fn note(
        &mut self,
        text: &str,
    ) {
        let id = format!("n{}", self.state.dropped + self.state.blocks.len());
        self.put(id, None, Kind::Note { text: text.into() }, BlockState::Closed);
    }

    fn answer(
        &mut self,
        id: &str,
        state: &str,
        by: &str,
    ) {
        let asked = |p: &Permission| p.id == id && p.state == PermissionState::Asked;
        let Some(i) = self.state.permissions.iter().position(asked) else {
            return;
        };
        self.set(&format!("/permissions/{i}/state"), state);
        self.set(&format!("/permissions/{i}/by"), by);
        self.set(&format!("/permissions/{i}/at"), self.at);
        if !self.state.permissions.iter().any(|p| p.state == PermissionState::Asked) {
            self.set("/session/state", "running");
        }
    }

    fn result(
        &mut self,
        event: &Value,
    ) {
        let end = match (str_at(event, "subtype"), event.get("is_error").and_then(Value::as_bool)) {
            ("error_during_execution", _) => "interrupted",
            (_, Some(true)) => "failed",
            _ => "done",
        };
        if let Some(i) = self.running_turn() {
            self.set(&format!("/turns/{i}/usage"), event.get("usage").cloned().unwrap_or_default());
        }
        if let Some(cost) = event.get("total_cost_usd").and_then(Value::as_f64) {
            self.set("/usage/cost_usd", cost);
        }
        self.set("/usage/at", self.at);
        self.end_turn(end);
    }

    fn tasks(
        &mut self,
        event: &Value,
    ) {
        for task in event.get("tasks").and_then(Value::as_array).into_iter().flatten() {
            let id = match task.get("task_id") {
                Some(Value::String(s)) => s.clone(),
                Some(other) => other.to_string(),
                None => String::new(),
            };
            let text = ["description", "summary", "command"]
                .iter()
                .map(|k| str_at(task, k))
                .find(|t| !t.is_empty())
                .unwrap_or("");
            let state = str_at(task, "status");
            if let Some(i) = self.state.agents.iter().position(|a| a.task_id == id && a.state == "running") {
                match state {
                    "completed" => self.set(&format!("/agents/{i}/state"), "done"),
                    "failed" | "killed" | "stopped" => self.set(&format!("/agents/{i}/state"), "failed"),
                    _ => {}
                }
            }
            match self.state.todos.iter().position(|t| t.id == id) {
                Some(i) => self.set(&format!("/todos/{i}/state"), state),
                None => {
                    let todo = Todo { id, text: text.into(), state: state.into(), first_seen: self.at };
                    self.emit(Op::Add, "/todos".into(), json!(todo));
                }
            }
        }
    }
}

/// The deltas one stream line makes to `state`, which is left with them already applied. The state
/// also keeps what an assistant message has delivered so far (`State::delivered`), so the same line
/// folded twice is not the same: always fold into the one state.
pub fn fold_in_place(
    state: &mut State,
    event: &Value,
) -> Vec<Delta> {
    let at = event.get("at").and_then(Value::as_f64).unwrap_or(0.0);
    let mut fold = Fold { state, out: Vec::new(), at };
    fold.event(event);
    fold.out
}

/// The JSON Schema of the document, for the gateway, Elisp and native clients. Written by hand
/// (schemars is not a dependency, and no cached copy exists); a test checks it names every field.
/// `protocol` is the schema of the socket itself: its version and every kind of line an owner can
/// send (`caps.rs`), which a client's `hello` answers with the kinds it handles.
pub fn schema() -> Value {
    let object = |props: Value| json!({"type": "object", "properties": props});
    let s = json!({"type": "string"});
    let n = json!({"type": "number"});
    let list = |item: &str| json!({"type": "array", "items": {"$ref": format!("#/$defs/{item}")}});
    let kinds = ["text", "thinking", "tool_use", "tool_result", "user", "note"];
    json!({
        "$schema": "https://json-schema.org/draft/2020-12/schema",
        "title": "session state v1",
        "protocol": super::caps::protocol(),
        "type": "object",
        "required": ["session", "turns", "blocks", "stream", "permissions", "todos", "agents", "usage"],
        "properties": {
            "session": {"$ref": "#/$defs/session"},
            "turns": list("turn"),
            "blocks": list("block"),
            "stream": {"$ref": "#/$defs/stream"},
            "permissions": list("permission"),
            "todos": list("todo"),
            "agents": list("agent"),
            "usage": {"$ref": "#/$defs/usage"},
        },
        "$defs": {
            "session": object(json!({"v": {"const": VERSION}, "id": s, "role": s, "backend": s,
                "mode": {"enum": ["headless", "terminal"]}, "model": s, "cwd": s,
                "state": {"enum": ["idle", "running", "waiting", "ended"]}, "started": n, "epoch": s})),
            "turn": object(json!({"id": s, "n": {"type": "integer"},
                "state": {"enum": ["running", "done", "interrupted", "failed"]},
                "started": n, "ended": {"type": ["number", "null"]}, "usage": {}})),
            "block": {"type": "object", "required": ["id", "turn", "type", "state", "text_fallback"],
                "properties": {"id": s, "turn": s, "agent": s, "type": {"enum": kinds},
                "state": {"enum": ["open", "closed"]}, "text_fallback": s,
                "text": s, "tool": s, "input": {}, "started": n, "use_id": s, "tool_use": s,
                "ok": {"type": "boolean"}, "truncated": {"type": "boolean"}, "device": s}},
            "stream": object(json!({"message": s, "block": s, "text_tail": s, "tool": s,
                "input_partial": s, "at": n})),
            "permission": object(json!({"id": s, "block": s, "tool": s, "input": {},
                "state": {"enum": ["asked", "allowed", "denied", "expired"]}, "by": s, "at": n})),
            "todo": object(json!({"id": s, "text": s, "state": s, "first_seen": n})),
            "agent": object(json!({"id": s, "parent_block": s, "type": s, "state": s, "task_id": s})),
            "usage": object(json!({"context_tokens": {"type": "integer"}, "cost_usd": n,
                "rate_limits": {"type": "object"}, "at": n})),
        },
    })
}

/// Golden tests: each recorded stream in tests/fixtures/session folds to its stored state, and a
/// snapshot taken at any cut plus the deltas after it equals the end. `GOLDEN_UPDATE=1` rewrites
/// the stored states.
#[cfg(test)]
mod tests {
    use std::fs;
    use std::path::PathBuf;

    use super::PermissionState as P;
    use super::TurnState as T;
    use super::*;

    fn dir() -> PathBuf {
        PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("tests/fixtures/session")
    }

    fn run(name: &str) -> (Vec<State>, Vec<Vec<Delta>>) {
        let text = fs::read_to_string(dir().join(format!("{name}.jsonl"))).unwrap();
        let mut state = State::new("manager", "claude", Mode::Headless, "e1");
        let (mut states, mut deltas) = (vec![state.clone()], Vec::new());
        for line in text.lines() {
            let event: Value = serde_json::from_str(line).unwrap();
            let out = fold_in_place(&mut state, &event);
            states.push(state.clone());
            deltas.push(out);
        }
        (states, deltas)
    }

    const NAMES: [&str; 8] =
        ["plain", "tools", "subagent", "permission", "interrupt", "compaction", "restart", "parallel"];

    #[test]
    fn folding_equals_the_stored_state() {
        for name in NAMES {
            let end = run(name).0.pop().unwrap();
            let path = dir().join(format!("{name}.state.json"));
            if std::env::var_os("GOLDEN_UPDATE").is_some() {
                fs::write(&path, serde_json::to_string_pretty(&end).unwrap() + "\n").unwrap();
            }
            let stored = State::parse(&fs::read_to_string(&path).unwrap()).unwrap();
            assert_eq!(stored, end, "{name}");
        }
    }

    #[test]
    fn a_background_agent_keeps_running_with_its_task_id_until_its_task_ends() {
        let states = run("subagent_async").0;
        let agent = |n: usize| states[n].agents[0].clone();
        assert_eq!((agent(4).state.as_str(), agent(4).task_id.as_str()), ("running", "a7f3"));
        assert_eq!(agent(5).state, "running");
        assert_eq!((agent(6).state.as_str(), agent(6).task_id.as_str()), ("done", "a7f3"));
    }

    #[test]
    fn snapshot_and_replayed_deltas_equal_the_fold_at_every_cut() {
        for name in NAMES {
            let (states, deltas) = run(name);
            for cut in 0..states.len() {
                let wire = serde_json::to_string(&states[cut]).unwrap();
                let mut client = State::parse(&wire).unwrap();
                assert_eq!(client, states[cut], "{name} cut {cut}");
                for d in deltas[cut..].iter().flatten() {
                    apply(&mut client, d).unwrap();
                }
                assert_eq!(client, *states.last().unwrap(), "{name} cut {cut}");
            }
        }
    }

    #[test]
    fn a_tool_use_carries_its_id_and_each_result_names_it() {
        let end = run("parallel").0.pop().unwrap();
        let ids: Vec<_> = end
            .blocks
            .iter()
            .filter_map(|b| match &b.kind {
                Kind::ToolUse { use_id, .. } => Some(use_id.as_str()),
                _ => None,
            })
            .collect();
        assert_eq!(ids, ["tu1", "tu2"]);
        let used: Vec<_> = end
            .blocks
            .iter()
            .filter_map(|b| match &b.kind {
                Kind::ToolResult { tool_use, .. } => Some(tool_use.as_str()),
                _ => None,
            })
            .collect();
        assert_eq!(used, ["tu2", "tu1"]);
    }

    #[test]
    fn the_cases_say_what_they_claim() {
        let end = |n: &str| run(n).0.pop().unwrap();
        let p = end("permission");
        let ps: Vec<_> = p.permissions.iter().map(|x| &x.state).collect();
        assert_eq!(ps, [&P::Denied, &P::Allowed, &P::Expired]);
        assert_eq!(end("interrupt").turns[0].state, T::Interrupted);
        assert_eq!(end("interrupt").session.state, RunState::Idle);
        let r = end("restart");
        assert_eq!(r.session.epoch, "e2");
        assert_eq!(r.turns[0].state, T::Interrupted);
        assert_eq!(r.turns.len(), 2);
        assert_eq!(end("subagent").agents[0].state, "done");
        assert!(end("subagent").blocks.iter().any(|b| b.agent.as_deref() == Some("tu1")));
        assert_eq!(end("tools").todos[0].state, "completed");
        assert_eq!(end("plain").blocks.iter().filter(|b| b.id == "m1:0").count(), 1);
        assert_eq!(end("compaction").turns.len(), 2);
    }

    /// Recorded from a real stream: Claude Code sends one assistant line per content block, so the
    /// blocks the stream opened as `msg_A:0..2` must be the ones those lines close.
    #[test]
    fn one_assistant_line_per_block_closes_the_stream_blocks() {
        let end = run("split").0.pop().unwrap();
        let ids: Vec<_> = end.blocks.iter().map(|b| b.id.as_str()).collect();
        assert_eq!(ids, ["msg_A:0", "msg_A:1", "msg_A:2"]);
        assert!(end.blocks.iter().all(|b| b.state == BlockState::Closed));
        let tools: Vec<_> = end
            .blocks
            .iter()
            .map(|b| match &b.kind {
                Kind::ToolUse { tool, .. } => tool.as_str(),
                Kind::Thinking { .. } => "thinking",
                _ => "other",
            })
            .collect();
        assert_eq!(tools, ["thinking", "Edit", "Bash"]);
    }

    #[test]
    fn a_replayed_message_names_the_entry_of_its_user_block_and_changes_no_document() {
        let mut state = State::new("manager", "claude", Mode::Headless, "e1");
        let replay = |text: &str, uuid: &str| {
            json!({"type": "user", "isReplay": true, "uuid": uuid, "message": {"role": "user", "content": text}})
        };
        let said = |text: &str| json!({"type": "shim_user", "text": text, "device": "host"});
        // the first prompt is no user block: its replay names nothing
        assert!(fold_in_place(&mut state, &replay("You were just started", "e0")).is_empty());
        fold_in_place(&mut state, &said("same"));
        fold_in_place(&mut state, &said("same"));
        fold_in_place(&mut state, &said("typed in the terminal"));
        let before = state.clone();
        let mut channel = replay("same", "c1");
        channel["origin"] = json!({"kind": "channel"});
        let mut synthetic = replay("same", "c2");
        synthetic["isSynthetic"] = true.into();
        let mut nested = replay("same", "c3");
        nested["parent_tool_use_id"] = "toolu_1".into();
        let mut plain = replay("same", "c4");
        plain["isReplay"] = false.into();
        let tagged = replay("<channel source=\"user\" device=\"phone\" ts=\"t\">typed in the terminal</channel>", "e3");
        let own = [replay("same", "e1"), replay("same", "e2"), replay("same", "e9"), tagged];
        for event in [channel, synthetic, nested, plain].into_iter().chain(own) {
            assert!(fold_in_place(&mut state, &event).is_empty(), "{event}");
        }
        assert_eq!(json!(state), json!(before));
        let entry = |id: &str| state.entries.of(id).map(str::to_owned);
        assert_eq!((entry("u0"), entry("u1"), entry("u2")), (Some("e1".into()), Some("e2".into()), Some("e3".into())));
        assert_eq!(entry("u3"), None);
    }

    #[test]
    fn a_channel_message_from_the_user_becomes_a_user_block_once() {
        let mut state = State::new("manager", "claude", Mode::Headless, "e1");
        let channel = |source: &str, uuid: &str| {
            json!({"type": "user", "uuid": uuid, "origin": {"kind": "channel"}, "message": {"role": "user",
                "content": format!("<channel source=\"{source}\" ts=\"t\">hello</channel>")}})
        };
        assert!(!fold_in_place(&mut state, &channel("cal", "c1")).is_empty());
        assert!(fold_in_place(&mut state, &channel("cal", "c1")).is_empty());
        assert!(fold_in_place(&mut state, &channel("scheduler", "c2")).is_empty());
        fold_in_place(&mut state, &channel("user", "c3"));
        // a plugin's channel is named plugin:<plugin>:<server>, as claude writes it in the tag
        fold_in_place(&mut state, &channel("plugin:homun:user", "c4"));
        assert!(fold_in_place(&mut state, &channel("plugin:homun:mechanic", "c5")).is_empty());
        assert_eq!(state.blocks.len(), 3);
        let Kind::User { text, .. } = &state.blocks[0].kind else { panic!("not a user block") };
        assert_eq!(text, "hello");
        assert_eq!(state.entries.of("u0"), Some("c1"));
        assert_eq!(state.entries.of("u1"), Some("c3"));
    }

    #[test]
    fn a_huge_tool_input_is_cut_in_the_document() {
        let mut state = State::new("manager", "claude", Mode::Headless, "e1");
        let big = "y".repeat(200_000);
        let line = json!({"type": "assistant", "message": {"id": "m", "content": [
            {"type": "tool_use", "id": "t", "name": "Write", "input": {"content": big}}]}});
        fold_in_place(&mut state, &line);
        let Kind::ToolUse { input, .. } = &state.blocks[0].kind else { panic!("not a tool") };
        let text = input["content"].as_str().unwrap();
        assert!(text.len() < INPUT_CAP + 100 && text.contains("truncated: 200000 bytes"));
        let start = json!({"type": "stream_event", "event": {"type": "content_block_start", "index": 0,
            "content_block": {"type": "tool_use", "id": "t2", "name": "Write"}}});
        fold_in_place(&mut state, &json!({"type": "stream_event", "event": {"type": "message_start", "message": {"id": "n"}}}));
        fold_in_place(&mut state, &start);
        for _ in 0..4 {
            let delta = json!({"type": "stream_event", "event": {"type": "content_block_delta", "index": 0,
                "delta": {"type": "input_json_delta", "partial_json": "z".repeat(40_000)}}});
            fold_in_place(&mut state, &delta);
        }
        assert_eq!(state.stream.input_partial.len(), 80_000);
    }

    #[test]
    fn a_higher_version_is_refused_and_the_schema_names_the_document() {
        let mut v = serde_json::to_value(State::default()).unwrap();
        v["session"]["v"] = 2.into();
        assert!(State::parse(&v.to_string()).is_err());
        assert_eq!(schema()["$defs"]["session"]["properties"]["v"]["const"], 1);
    }
}
