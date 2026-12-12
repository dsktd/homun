//! What a shim socket can send, and what one client said it handles (tracker 322).
//!
//! `Kind` is the one list of the lines an owner (`shim.rs`, `docs.rs`) sends; the `schema session` verb
//! prints it as `protocol`, and `tests/contract/shim-kinds.json` is that list for the clients' tests.
//! A line exists only as a `Line`, which `line` makes from a `Kind`, and reaches a client only through
//! its `Out`, so nothing outside the list can be sent and every line passes the client's filter.
//!
//! A client's `hello` may carry `"kinds": [names]` (the kinds it has a handler for) and `"schema": n`
//! (the `SCHEMA` it was written against; noted, never refused). With `kinds`, a line of a kind that is
//! not listed is dropped; for an essential kind the client gets, once per kind and connection,
//! `{"type":"notice","kind","schema","text":"unsupported: please update"}` instead. The base kinds
//! (`error`, `notice`) are the negotiation's own and are always sent. A name the owner does not know
//! is ignored (a newer client). Without `kinds` (an older client) everything is sent, as before.
//! A dropped delta leaves a gap in `seq`, so a client that follows the document resyncs from a snapshot.

use std::collections::HashSet;
use std::sync::Arc;
use std::sync::Mutex;
use std::sync::PoisonError;
use std::sync::mpsc::SyncSender;

use serde_json::Value;
use serde_json::json;

use super::state::Op;

/// The version of the list of kinds; it goes up when a kind is added, removed or changes its level.
pub const SCHEMA: u32 = 1;
pub const UNSUPPORTED: &str = "unsupported: please update";

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum Kind {
    Snapshot,
    DeltaSet,
    DeltaAppend,
    DeltaAdd,
    DeltaRemove,
    Ack,
    Turn,
    Error,
    Notice,
}

/// Base: always sent. Essential: a client without it is told to update. Optional: dropped silently.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Level {
    Base,
    Essential,
    Optional,
}

impl Kind {
    pub const ALL: [Kind; 9] = [
        Kind::Snapshot,
        Kind::DeltaSet,
        Kind::DeltaAppend,
        Kind::DeltaAdd,
        Kind::DeltaRemove,
        Kind::Ack,
        Kind::Turn,
        Kind::Error,
        Kind::Notice,
    ];

    /// The name a client lists in `hello`.
    pub fn name(self) -> &'static str {
        match self {
            Kind::Snapshot => "snapshot",
            Kind::DeltaSet => "delta.set",
            Kind::DeltaAppend => "delta.append",
            Kind::DeltaAdd => "delta.add",
            Kind::DeltaRemove => "delta.remove",
            Kind::Ack => "ack",
            Kind::Turn => "turn",
            Kind::Error => "error",
            Kind::Notice => "notice",
        }
    }

    /// The line's `type` and, for a delta, its `op`.
    fn wire(self) -> (&'static str, Option<&'static str>) {
        match self.name().split_once('.') {
            Some((kind, op)) => (kind, Some(op)),
            None => (self.name(), None),
        }
    }

    pub fn level(self) -> Level {
        match self {
            Kind::Error | Kind::Notice => Level::Base,
            Kind::Turn => Level::Optional,
            _ => Level::Essential,
        }
    }

    fn doc(self) -> &'static str {
        match self {
            Kind::Snapshot => "the whole document, with the cursor (epoch, seq) it stands at",
            Kind::DeltaSet => "a delta that replaces the value at its path",
            Kind::DeltaAppend => "a delta that appends to the string at its path",
            Kind::DeltaAdd => "a delta that pushes onto the array at its path",
            Kind::DeltaRemove => "a delta that deletes the array element or object key at its path",
            Kind::Ack => "the answer to an input op, by its id",
            Kind::Turn => "the answer to `get turn`: one turn and its blocks",
            Kind::Error => "a request the owner could not take (not JSON, no hello, a version it does not speak)",
            Kind::Notice => "a kind this client did not list was dropped: it should update",
        }
    }

    pub fn delta(op: Op) -> Kind {
        match op {
            Op::Set => Kind::DeltaSet,
            Op::Append => Kind::DeltaAppend,
            Op::Add => Kind::DeltaAdd,
            Op::Remove => Kind::DeltaRemove,
        }
    }
}

/// The `protocol` part of the `schema session` verb's output: the version and every kind an owner can send.
pub fn protocol() -> Value {
    let kinds: Vec<Value> = Kind::ALL
        .iter()
        .map(|k| {
            let (kind, op) = k.wire();
            let level = format!("{:?}", k.level()).to_lowercase();
            let mut entry = json!({"kind": k.name(), "type": kind, "level": level, "doc": k.doc()});
            if let Some(op) = op {
                entry["op"] = op.into();
            }
            entry
        })
        .collect();
    json!({
        "schema": SCHEMA,
        "hello": {"kinds": "the kinds the client has a handler for; absent: every kind is sent",
            "schema": "the schema version the client was written against"},
        "unsupported": UNSUPPORTED,
        "kinds": kinds,
    })
}

/// One line for a client: its text, and the kind the filter judges it by.
#[derive(Clone, Debug)]
pub struct Line {
    pub kind: Kind,
    pub text: String,
}

/// The only way to a `Line`: `fields` with the `type` (and a delta's `op`) of `kind` written over it.
pub fn line(
    kind: Kind,
    fields: Value,
) -> Line {
    let (wire, op) = kind.wire();
    let mut out = serde_json::Map::new();
    out.insert("type".into(), wire.into());
    if let Some(op) = op {
        out.insert("op".into(), op.into());
    }
    if let Value::Object(fields) = fields {
        out.extend(fields.into_iter().filter(|(k, _)| k != "type" && !(op.is_some() && k == "op")));
    }
    Line { kind, text: Value::Object(out).to_string() }
}

pub fn error(text: &str) -> Line {
    line(Kind::Error, json!({"error": text}))
}

#[derive(Default)]
struct Caps {
    /// The kinds of the client's last `hello`; `None` when it named none: everything is sent.
    kinds: Option<HashSet<Kind>>,
    noticed: HashSet<Kind>,
}

/// A client's queue behind its filter. Clones share the filter, so a hub's copy follows a new `hello`.
#[derive(Clone)]
pub struct Out {
    tx: SyncSender<String>,
    caps: Arc<Mutex<Caps>>,
}

impl Out {
    pub fn new(tx: SyncSender<String>) -> Out {
        Out { tx, caps: Arc::default() }
    }

    /// Take the `kinds` of a `hello`: from now on only those (and the base kinds) are sent.
    pub fn hello(
        &self,
        op: &Value,
    ) {
        let kinds = op.get("kinds").and_then(Value::as_array).map(|names| {
            let names: HashSet<&str> = names.iter().filter_map(Value::as_str).collect();
            Kind::ALL.into_iter().filter(|k| names.contains(k.name())).collect()
        });
        *self.caps.lock().unwrap_or_else(PoisonError::into_inner) = Caps { kinds, noticed: HashSet::new() };
    }

    /// Queue `line` if the client handles its kind, else the notice (once) or nothing. False when the
    /// queue is full or closed: the client is gone or must resync.
    pub fn send(
        &self,
        line: &Line,
    ) -> bool {
        let text = {
            let mut caps = self.caps.lock().unwrap_or_else(PoisonError::into_inner);
            let listed = caps.kinds.as_ref().is_none_or(|k| k.contains(&line.kind));
            if listed || line.kind.level() == Level::Base {
                line.text.clone()
            } else if line.kind.level() == Level::Essential && caps.noticed.insert(line.kind) {
                self::line(Kind::Notice, json!({"kind": line.kind.name(), "schema": SCHEMA, "text": UNSUPPORTED})).text
            } else {
                return true;
            }
        };
        self.tx.try_send(text).is_ok()
    }
}

#[cfg(test)]
mod tests {
    use std::sync::mpsc::sync_channel;

    use super::*;

    fn sent(
        hello: Value,
        lines: &[Line],
    ) -> Vec<Value> {
        let (tx, rx) = sync_channel(64);
        let out = Out::new(tx);
        out.hello(&hello);
        for l in lines {
            assert!(out.send(l));
        }
        drop(out);
        rx.iter().map(|l| serde_json::from_str(&l).unwrap()).collect()
    }

    fn every_kind() -> Vec<Line> {
        Kind::ALL.iter().map(|k| line(*k, json!({"n": 1}))).collect()
    }

    /// The name a client would list for a line on the wire.
    fn name_of(v: &Value) -> String {
        match v["op"].as_str().filter(|_| v["type"] == "delta") {
            Some(op) => format!("delta.{op}"),
            None => v["type"].as_str().unwrap().to_owned(),
        }
    }

    #[test]
    fn the_contract_file_is_the_protocol_of_the_code() {
        let path = concat!(env!("CARGO_MANIFEST_DIR"), "/../../tests/contract/shim-kinds.json");
        let want = serde_json::to_string_pretty(&protocol()).unwrap() + "\n";
        if std::env::var_os("CONTRACT_UPDATE").is_some() {
            std::fs::write(path, &want).unwrap();
        }
        assert_eq!(std::fs::read_to_string(path).unwrap(), want, "CONTRACT_UPDATE=1 writes it");
        let names: HashSet<&str> = Kind::ALL.iter().map(|k| k.name()).collect();
        assert_eq!(names.len(), Kind::ALL.len());
    }

    #[test]
    fn a_client_without_kinds_gets_every_line_as_written() {
        let lines = every_kind();
        let got = sent(json!({"op": "hello", "v": [1]}), &lines);
        assert_eq!(got.iter().map(name_of).collect::<Vec<_>>(), Kind::ALL.map(|k| k.name()));
    }

    #[test]
    fn nothing_outside_the_clients_list_is_sent_whatever_it_lists() {
        // every subset of the kinds, each sent every kind twice
        for mask in 0u32..(1 << Kind::ALL.len()) {
            let listed: Vec<&str> =
                Kind::ALL.iter().enumerate().filter(|(i, _)| mask & (1 << i) != 0).map(|(_, k)| k.name()).collect();
            let mut lines = every_kind();
            lines.extend(every_kind());
            let got = sent(json!({"op": "hello", "v": [1], "kinds": listed, "schema": 9}), &lines);
            let missed: Vec<&str> = Kind::ALL
                .iter()
                .filter(|k| k.level() == Level::Essential && !listed.contains(&k.name()))
                .map(|k| k.name())
                .collect();
            let mut noticed = Vec::new();
            for v in &got {
                let name = name_of(v);
                if name == "notice" && v["text"] == UNSUPPORTED {
                    noticed.push(v["kind"].as_str().unwrap().to_owned());
                } else {
                    assert!(listed.contains(&name.as_str()) || name == "error" || name == "notice", "{name} to {listed:?}");
                }
            }
            assert_eq!(noticed, missed, "one notice for each essential kind not in {listed:?}");
            let kept = got.iter().filter(|v| listed.contains(&name_of(v).as_str()) && v["text"] != UNSUPPORTED).count();
            assert_eq!(kept, 2 * listed.len());
        }
    }

    #[test]
    fn an_unknown_name_is_ignored_and_a_new_hello_replaces_the_list() {
        let (tx, rx) = sync_channel(8);
        let out = Out::new(tx);
        let hub_copy = out.clone();
        out.hello(&json!({"kinds": ["snapshot", "hologram"]}));
        assert!(hub_copy.send(&line(Kind::Turn, json!({}))));
        assert!(rx.try_recv().is_err(), "an optional kind is dropped without a word");
        out.hello(&json!({}));
        assert!(hub_copy.send(&line(Kind::Turn, json!({"id": "t1"}))));
        assert_eq!(rx.try_recv().unwrap(), r#"{"type":"turn","id":"t1"}"#);
        let forged = line(Kind::DeltaSet, json!({"type": "ack", "op": "add", "seq": 1}));
        assert_eq!(forged.text, r#"{"type":"delta","op":"set","seq":1}"#, "the kind names the line, not its fields");
    }
}
