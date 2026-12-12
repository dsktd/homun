//! The ask store and its verifier: the library of askd (design/ask, ALLOW-PLAN steps 1 and 2).
//!
//! askd runs on the host, as the user, and is the only writer of its state directory (host
//! `~/.local/state/neomoon/ask`, mounted read-only at `/run/neomoon/ask` in a container):
//!
//! - `asks/<id>.json`: the ask as askd made it from the hook's input (`Ask`).
//! - `nonces/<nonce>`: a burned nonce. Created with O_EXCL, so a nonce answers at most once,
//!   across processes too.
//! - `verdicts/<id>.json`: the verified answer (`Verdict`), the only place an allow comes from.
//! - `audit.jsonl`: one line per create, verdict and refusal, appended. At `AUDIT_MAX` bytes it
//!   becomes `audit.jsonl.1` (the one before it is dropped) and a new file starts.
//!
//! `Store::prune` removes an ask, its verdict and its burned nonce once the ask can no longer be
//! answered and `GRACE` has passed, so the directory does not grow with every request.
//!
//! An answer (`Answer`) is honoured only when `verify` passes: the ask is open, the nonce is the
//! one issued for it, the qhash is askd's own hash of what it stored, the answer's time is within
//! `SKEW` of askd's clock and before the ask expires, and the choice is one of its options. The
//! signature check (Ed25519, per device) goes in front of `Store::answer` when the phone arrives;
//! for the desktop cut the host popup's own confirmation is the signature (it runs on the host).

use std::fs;
use std::io::Read;
use std::io::Write;
use std::os::unix::fs::OpenOptionsExt;
use std::path::Path;
use std::path::PathBuf;

use serde::Deserialize;
use serde::Serialize;
use serde_json::Value;
use serde_json::json;
use sha2::Digest;
use sha2::Sha256;

use crate::session::write_atomic_mode;

/// Format version of an ask and of a signed answer.
pub const V: u32 = 1;
/// How long a permission ask stays open (seconds).
pub const TTL: i64 = 600;
/// How far an answer's own time may be from askd's clock (seconds).
pub const SKEW: i64 = 120;
/// The options of a permission ask.
pub const CHOICES: [&str; 2] = ["allow", "deny"];
/// The largest `display` askd keeps whole (bytes); a longer one is cut and ends with its size,
/// so a `display` above this length is a cut one.
pub const DISPLAY_MAX: usize = 4000;
/// How long after an ask's last possible expiry its files are kept (seconds).
pub const GRACE: i64 = 3600;
/// The size at which the audit log is rotated (bytes).
pub const AUDIT_MAX: u64 = 4 << 20;

/// RFC 8785 (JCS) for the JSON askd hashes: object keys sorted, no whitespace. Numbers other than
/// integers are not canonical here; nothing hashed carries one.
pub fn canonical(value: &Value) -> String {
    fn sort(value: &Value) -> Value {
        match value {
            Value::Object(map) => {
                let mut keys: Vec<&String> = map.keys().collect();
                keys.sort();
                Value::Object(keys.into_iter().map(|k| (k.clone(), sort(&map[k]))).collect())
            }
            Value::Array(items) => Value::Array(items.iter().map(sort).collect()),
            other => other.clone(),
        }
    }
    sort(value).to_string()
}

pub fn sha256_hex(bytes: &[u8]) -> String {
    Sha256::digest(bytes).iter().map(|b| format!("{b:02x}")).collect()
}

/// The hash that pins one tool call: the hook and askd both compute it from the hook's input.
pub fn input_sha256(
    tool: &str,
    input: &Value,
) -> String {
    sha256_hex(canonical(&json!({"tool": tool, "input": input})).as_bytes())
}

/// The line between the main text of a `display` and the rest of the input.
pub const OTHER_INPUT: &str = "-- other input --";

/// What the user is shown for a tool call: the command, else the path or url, then every other
/// field of the input (a verdict pins the whole input, so none of it may go unseen: the content
/// of a Write, a flag beside a command); with none of the three, the input.
pub fn display(input: &Value) -> String {
    let main = ["command", "file_path", "url"]
        .iter()
        .find_map(|k| input[*k].as_str().map(|text| (*k, text)));
    let text = match (main, input.as_object()) {
        (Some((key, text)), Some(map)) if map.len() > 1 => {
            let rest: serde_json::Map<String, Value> =
                map.iter().filter(|(k, _)| *k != key).map(|(k, v)| (k.clone(), v.clone())).collect();
            format!("{text}\n{OTHER_INPUT}\n{}", canonical(&Value::Object(rest)))
        }
        (Some((_, text)), _) => text.to_string(),
        (None, _) => canonical(input),
    };
    if text.len() <= DISPLAY_MAX {
        return text;
    }
    let mut end = DISPLAY_MAX;
    while !text.is_char_boundary(end) {
        end -= 1;
    }
    format!("{}… [{} bytes]", &text[..end], text.len())
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct Ask {
    pub v: u32,
    pub id: String,
    pub kind: String,
    pub tool: String,
    pub input_sha256: String,
    pub display: String,
    pub options: Vec<String>,
    pub nonce: String,
    pub qhash: String,
    pub created: i64,
    pub expires: i64,
    /// Who asked, as the request said: shown, never trusted.
    pub origin: Value,
}

impl Ask {
    /// The ask for the tool call `tool`/`input`, with `id` and `nonce` issued by askd.
    pub fn permission(
        id: String,
        nonce: String,
        tool: &str,
        input: &Value,
        origin: Value,
        now: i64,
    ) -> Self {
        let mut ask = Ask {
            v: V,
            id,
            kind: "permission".into(),
            tool: tool.into(),
            input_sha256: input_sha256(tool, input),
            display: display(input),
            options: CHOICES.iter().map(|c| c.to_string()).collect(),
            nonce,
            qhash: String::new(),
            created: now,
            expires: now + TTL,
            origin,
        };
        ask.qhash = ask.shown_hash();
        ask
    }

    /// The hash of what a device shows (a device computes it from what it renders).
    pub fn shown_hash(&self) -> String {
        let shown = json!({"v": self.v, "id": self.id, "kind": self.kind, "tool": self.tool,
                           "input_sha256": self.input_sha256, "display": self.display,
                           "options": self.options});
        sha256_hex(canonical(&shown).as_bytes())
    }
}

/// A device's answer: the JCS form of this is what it signs.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct Answer {
    pub v: u32,
    pub ask: String,
    pub nonce: String,
    pub qhash: String,
    pub choice: String,
    pub device: String,
    pub ts: i64,
}

impl Answer {
    /// The bytes a device signs.
    pub fn signed_bytes(&self) -> String {
        canonical(&serde_json::to_value(self).unwrap_or_default())
    }
}

/// What the hook reads: the verified answer, pinned to the tool call.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct Verdict {
    pub v: u32,
    pub ask: String,
    pub choice: String,
    pub tool: String,
    pub input_sha256: String,
    pub device: String,
    pub ts: i64,
    pub expires: i64,
}

#[derive(Debug, PartialEq)]
pub enum Refusal {
    Version,
    WrongAsk,
    Nonce,
    Qhash,
    Expired,
    Clock,
    Choice,
    Closed,
}

/// Whether `answer` answers `ask` at askd's time `now`. Burning the nonce is `Store::answer`'s.
pub fn verify(
    ask: &Ask,
    answer: &Answer,
    now: i64,
) -> Result<Verdict, Refusal> {
    if answer.v != V {
        return Err(Refusal::Version);
    }
    if answer.ask != ask.id {
        return Err(Refusal::WrongAsk);
    }
    if answer.nonce.is_empty() || answer.nonce != ask.nonce {
        return Err(Refusal::Nonce);
    }
    if answer.qhash != ask.shown_hash() || answer.qhash != ask.qhash {
        return Err(Refusal::Qhash);
    }
    if now > ask.expires || answer.ts > ask.expires {
        return Err(Refusal::Expired);
    }
    if (now - answer.ts).abs() > SKEW {
        return Err(Refusal::Clock);
    }
    if !ask.options.contains(&answer.choice) {
        return Err(Refusal::Choice);
    }
    Ok(Verdict {
        v: V,
        ask: ask.id.clone(),
        choice: answer.choice.clone(),
        tool: ask.tool.clone(),
        input_sha256: ask.input_sha256.clone(),
        device: answer.device.clone(),
        ts: now,
        expires: ask.expires,
    })
}

/// Random bytes as hex, from the kernel.
pub fn random_hex(n: usize) -> std::io::Result<String> {
    let mut buf = vec![0u8; n];
    fs::File::open("/dev/urandom")?.read_exact(&mut buf)?;
    Ok(buf.iter().map(|b| format!("{b:02x}")).collect())
}

/// An id is safe as a file name: `ask-` and hex.
pub fn valid_id(id: &str) -> bool {
    id.strip_prefix("ask-")
        .is_some_and(|h| !h.is_empty() && h.len() <= 64 && h.bytes().all(|b| b.is_ascii_hexdigit()))
}

/// askd's state directory.
pub struct Store {
    pub dir: PathBuf,
}

impl Store {
    pub fn new(dir: impl Into<PathBuf>) -> Self {
        Self { dir: dir.into() }
    }

    /// `NEOMOON_ASK_STATE`, else `$XDG_STATE_HOME/neomoon/ask`, else `~/.local/state/neomoon/ask`.
    pub fn from_env() -> Self {
        let var = |k| std::env::var_os(k).filter(|v| !v.is_empty()).map(PathBuf::from);
        Self::new(var("NEOMOON_ASK_STATE").unwrap_or_else(|| {
            var("XDG_STATE_HOME")
                .unwrap_or_else(|| var("HOME").unwrap_or_default().join(".local/state"))
                .join("neomoon/ask")
        }))
    }

    fn ask_path(
        &self,
        id: &str,
    ) -> PathBuf {
        self.dir.join("asks").join(format!("{id}.json"))
    }

    pub fn verdict_path(
        dir: &Path,
        id: &str,
    ) -> PathBuf {
        dir.join("verdicts").join(format!("{id}.json"))
    }

    fn put(
        &self,
        path: &Path,
        value: &impl Serialize,
    ) -> std::io::Result<()> {
        fs::create_dir_all(path.parent().unwrap_or(&self.dir))?;
        let text = serde_json::to_string(value).map_err(std::io::Error::other)?;
        write_atomic_mode(path, &text, 0o644)
    }

    /// Appends one line to the audit log.
    pub fn audit(
        &self,
        event: &str,
        id: &str,
        detail: Value,
        now: i64,
    ) -> std::io::Result<()> {
        fs::create_dir_all(&self.dir)?;
        let line = json!({"ts": now, "event": event, "ask": id, "detail": detail});
        let log = self.dir.join("audit.jsonl");
        if fs::metadata(&log).is_ok_and(|m| m.len() >= AUDIT_MAX) {
            fs::rename(&log, self.dir.join("audit.jsonl.1"))?;
        }
        fs::OpenOptions::new()
            .create(true)
            .append(true)
            .mode(0o644)
            .open(log)?
            .write_all(format!("{line}\n").as_bytes())
    }

    /// Removes what is past use at `now`: every file of `asks`, `verdicts` and `nonces` written
    /// more than `TTL + GRACE` ago. An ask expires at most `TTL` after it was written, and its
    /// verdict and nonce are written before that, so an ask is gone no later than its nonce: a
    /// nonce is never free again while its ask could still be answered. Returns how many it
    /// removed.
    pub fn prune(
        &self,
        now: i64,
    ) -> usize {
        let old = |entry: &fs::DirEntry| {
            let written = entry.metadata().ok().filter(fs::Metadata::is_file)?.modified().ok()?;
            let secs = i64::try_from(written.duration_since(std::time::UNIX_EPOCH).ok()?.as_secs()).ok()?;
            Some(secs + TTL + GRACE < now)
        };
        ["asks", "verdicts", "nonces"]
            .iter()
            .filter_map(|dir| fs::read_dir(self.dir.join(dir)).ok())
            .flat_map(|entries| entries.flatten())
            .filter(|entry| old(entry) == Some(true) && fs::remove_file(entry.path()).is_ok())
            .count()
    }

    /// Makes and stores the permission ask for one tool call, open for `TTL`.
    pub fn create(
        &self,
        tool: &str,
        input: &Value,
        origin: Value,
        now: i64,
    ) -> std::io::Result<Ask> {
        self.create_for(tool, input, origin, now, TTL)
    }

    /// `create` with the ask open for `ttl` seconds, at least 1 and at most `TTL`: the asker says
    /// how long it waits, so an ask nobody waits for any more cannot be answered.
    pub fn create_for(
        &self,
        tool: &str,
        input: &Value,
        origin: Value,
        now: i64,
        ttl: i64,
    ) -> std::io::Result<Ask> {
        let mut ask = Ask::permission(
            format!("ask-{}", random_hex(12)?),
            random_hex(16)?,
            tool,
            input,
            origin,
            now,
        );
        ask.expires = now + ttl.clamp(1, TTL);
        self.put(&self.ask_path(&ask.id), &ask)?;
        self.audit("create", &ask.id, json!({"tool": ask.tool, "display": ask.display,
                                              "input_sha256": ask.input_sha256, "origin": ask.origin}), now)?;
        Ok(ask)
    }

    pub fn get(
        &self,
        id: &str,
    ) -> Option<Ask> {
        if !valid_id(id) {
            return None;
        }
        serde_json::from_str(&fs::read_to_string(self.ask_path(id)).ok()?).ok()
    }

    pub fn verdict(
        &self,
        id: &str,
    ) -> Option<Verdict> {
        read_verdict(&self.dir, id)
    }

    /// The asks still waiting for an answer at `now` (no verdict, not expired), oldest first:
    /// what the host signer shows.
    pub fn pending(
        &self,
        now: i64,
    ) -> Vec<Ask> {
        let Ok(entries) = fs::read_dir(self.dir.join("asks")) else {
            return Vec::new();
        };
        let mut asks: Vec<Ask> = entries
            .flatten()
            .filter_map(|e| self.get(e.file_name().to_str()?.strip_suffix(".json")?))
            .filter(|ask| now <= ask.expires && self.verdict(&ask.id).is_none())
            .collect();
        asks.sort_by(|a, b| (a.created, &a.id).cmp(&(b.created, &b.id)));
        asks
    }

    /// Verifies `answer` (already authenticated: the host popup now, a device signature later),
    /// burns its nonce and writes the verdict. A refusal is audited and writes nothing else.
    pub fn answer(
        &self,
        answer: &Answer,
        now: i64,
    ) -> Result<Verdict, Refusal> {
        let refuse = |why: Refusal| {
            let _ = self.audit("refuse", &answer.ask, json!({"why": format!("{why:?}"), "device": answer.device}), now);
            Err(why)
        };
        let Some(ask) = self.get(&answer.ask) else {
            return refuse(Refusal::WrongAsk);
        };
        if self.verdict(&ask.id).is_some() {
            return refuse(Refusal::Closed);
        }
        let verdict = match verify(&ask, answer, now) {
            Ok(v) => v,
            Err(why) => return refuse(why),
        };
        let burn = fs::create_dir_all(self.dir.join("nonces")).and_then(|()| {
            fs::OpenOptions::new()
                .write(true)
                .create_new(true)
                .open(self.dir.join("nonces").join(&ask.nonce))
        });
        if burn.is_err() {
            return refuse(Refusal::Nonce);
        }
        if self.put(&Self::verdict_path(&self.dir, &ask.id), &verdict).is_err() {
            return refuse(Refusal::Closed);
        }
        let _ = self.audit("verdict", &ask.id, json!({"choice": verdict.choice, "device": verdict.device}), now);
        Ok(verdict)
    }
}

/// The verdict for ask `id` under the state directory `dir` (the hook's read-only mount).
pub fn read_verdict(
    dir: &Path,
    id: &str,
) -> Option<Verdict> {
    if !valid_id(id) {
        return None;
    }
    let mut text = String::new();
    fs::File::open(Store::verdict_path(dir, id))
        .ok()?
        .take(8000)
        .read_to_string(&mut text)
        .ok()?;
    serde_json::from_str(&text).ok()
}

#[cfg(test)]
mod test {
    use super::*;

    fn store(name: &str) -> Store {
        let dir = std::env::temp_dir().join(format!("ask-{name}-{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        Store::new(dir)
    }

    fn answer_for(
        ask: &Ask,
        choice: &str,
        ts: i64,
    ) -> Answer {
        Answer {
            v: V,
            ask: ask.id.clone(),
            nonce: ask.nonce.clone(),
            qhash: ask.qhash.clone(),
            choice: choice.into(),
            device: "desktop".into(),
            ts,
        }
    }

    #[test]
    fn test_canonical_sorts_keys_at_every_depth() {
        let v = json!({"b": 1, "a": {"d": [1, {"z": 0, "y": "é\n"}], "c": null}});
        assert_eq!(canonical(&v), r#"{"a":{"c":null,"d":[1,{"y":"é\n","z":0}]},"b":1}"#);
        assert_eq!(
            input_sha256("Bash", &json!({"command": "ls", "timeout": 5})),
            input_sha256("Bash", &json!({"timeout": 5, "command": "ls"}))
        );
        assert_ne!(input_sha256("Bash", &json!({"command": "ls"})), input_sha256("Write", &json!({"command": "ls"})));
    }

    #[test]
    fn test_ask_is_pinned_to_its_call() {
        let s = store("create");
        let ask = s.create("Bash", &json!({"command": "rm -rf x"}), json!({"session": "m"}), 100).unwrap();
        assert!(valid_id(&ask.id));
        assert_eq!(ask.nonce.len(), 32, "128-bit nonce");
        assert_eq!(ask.display, "rm -rf x");
        assert_eq!(ask.expires, 100 + TTL);
        assert_eq!(s.get(&ask.id), Some(ask.clone()));
        assert!(s.get("../asks/x").is_none());
        let audit = fs::read_to_string(s.dir.join("audit.jsonl")).unwrap();
        assert!(audit.contains("\"create\""));
    }

    #[test]
    fn test_verify_checks_each_field() {
        let ask = Ask::permission("ask-01".into(), "ab".repeat(16), "Bash", &json!({"command": "ls"}), Value::Null, 1000);
        let ok = answer_for(&ask, "allow", 1010);
        assert_eq!(verify(&ask, &ok, 1010).unwrap().choice, "allow");
        let with = |f: &dyn Fn(&mut Answer)| {
            let mut a = ok.clone();
            f(&mut a);
            verify(&ask, &a, 1010)
        };
        assert_eq!(with(&|a| a.v = 2), Err(Refusal::Version));
        assert_eq!(with(&|a| a.ask = "ask-02".into()), Err(Refusal::WrongAsk));
        assert_eq!(with(&|a| a.nonce = "cd".repeat(16)), Err(Refusal::Nonce));
        assert_eq!(with(&|a| a.nonce.clear()), Err(Refusal::Nonce));
        assert_eq!(with(&|a| a.qhash = "0".repeat(64)), Err(Refusal::Qhash));
        assert_eq!(with(&|a| a.choice = "always".into()), Err(Refusal::Choice));
        assert_eq!(with(&|a| a.ts = 1010 - SKEW - 1), Err(Refusal::Clock));
        assert_eq!(with(&|a| a.ts = 1010 + SKEW + 1), Err(Refusal::Clock));
        assert_eq!(verify(&ask, &answer_for(&ask, "allow", 1000 + TTL), 1000 + TTL + 1), Err(Refusal::Expired));
        assert_eq!(verify(&ask, &answer_for(&ask, "allow", 1000 + TTL + 1), 1000 + TTL), Err(Refusal::Expired));
    }

    #[test]
    fn test_a_swapped_qhash_is_refused() {
        // The answer was made for what another ask showed: same nonce slot, other command.
        let s = store("swap");
        let ask = s.create("Bash", &json!({"command": "ls"}), Value::Null, 100).unwrap();
        let other = Ask::permission(ask.id.clone(), ask.nonce.clone(), "Bash", &json!({"command": "rm -rf /"}), Value::Null, 100);
        let mut a = answer_for(&ask, "allow", 101);
        a.qhash = other.qhash;
        assert_eq!(s.answer(&a, 101), Err(Refusal::Qhash));
        assert!(s.verdict(&ask.id).is_none());
        // A stored ask whose display was changed after askd hashed it is refused too.
        let mut tampered = ask.clone();
        tampered.display = "ls # harmless".into();
        assert_eq!(verify(&tampered, &answer_for(&tampered, "allow", 101), 101), Err(Refusal::Qhash));
    }

    #[test]
    fn test_a_replayed_nonce_is_refused() {
        let s = store("replay");
        let ask = s.create("Bash", &json!({"command": "ls"}), Value::Null, 100).unwrap();
        let a = answer_for(&ask, "allow", 101);
        assert_eq!(s.answer(&a, 101).unwrap().input_sha256, ask.input_sha256);
        assert_eq!(s.answer(&a, 102), Err(Refusal::Closed));
        // Even with the verdict gone, the burned nonce refuses it.
        fs::remove_file(Store::verdict_path(&s.dir, &ask.id)).unwrap();
        assert_eq!(s.answer(&a, 103), Err(Refusal::Nonce));
        // And the nonce of one ask never answers another.
        let next = s.create("Bash", &json!({"command": "ls"}), Value::Null, 100).unwrap();
        let mut b = answer_for(&next, "allow", 101);
        b.nonce = ask.nonce.clone();
        assert_eq!(s.answer(&b, 101), Err(Refusal::Nonce));
        assert!(s.verdict(&next.id).is_none());
        let audit = fs::read_to_string(s.dir.join("audit.jsonl")).unwrap();
        assert_eq!(audit.matches("\"refuse\"").count(), 3);
    }

    #[test]
    fn test_an_expired_ask_is_refused() {
        let s = store("expired");
        let ask = s.create("Bash", &json!({"command": "ls"}), Value::Null, 100).unwrap();
        let late = 100 + TTL + 1;
        assert_eq!(s.answer(&answer_for(&ask, "allow", late), late), Err(Refusal::Expired));
        assert!(s.verdict(&ask.id).is_none());
        assert!(!s.dir.join("nonces").join(&ask.nonce).exists(), "a refusal burns nothing");
    }

    #[test]
    fn test_an_ask_lives_as_long_as_its_asker_waits() {
        let s = store("ttl");
        let input = json!({"command": "ls"});
        let ask = s.create_for("Bash", &input, Value::Null, 100, 60).unwrap();
        assert_eq!(ask.expires, 160);
        assert_eq!(s.answer(&answer_for(&ask, "allow", 161), 161), Err(Refusal::Expired));
        assert_eq!(s.answer(&answer_for(&ask, "allow", 160), 160).unwrap().expires, 160);
        // Never longer than TTL, never already over.
        assert_eq!(s.create_for("Bash", &input, Value::Null, 100, TTL * 9).unwrap().expires, 100 + TTL);
        assert_eq!(s.create_for("Bash", &input, Value::Null, 100, -5).unwrap().expires, 101);
    }

    #[test]
    fn test_pending_lists_open_asks_oldest_first() {
        let s = store("pending");
        assert!(s.pending(100).is_empty());
        let old = s.create("Bash", &json!({"command": "a"}), Value::Null, 100).unwrap();
        let new = s.create("Bash", &json!({"command": "b"}), Value::Null, 200).unwrap();
        fs::write(s.dir.join("asks/notes.txt"), "x").unwrap();
        let ids = |now| s.pending(now).into_iter().map(|a| a.id).collect::<Vec<_>>();
        assert_eq!(ids(201), [old.id.clone(), new.id.clone()]);
        assert_eq!(ids(100 + TTL + 1), [new.id.clone()], "an expired ask is not pending");
        s.answer(&answer_for(&new, "deny", 201), 201).unwrap();
        assert_eq!(ids(202), [old.id.clone()], "an answered ask is not pending");
    }

    #[test]
    fn test_prune_drops_what_can_no_longer_be_answered() {
        let s = store("prune");
        let input = json!({"command": "ls"});
        let aged = |path: PathBuf, secs: u64| {
            let at = std::time::SystemTime::now() - std::time::Duration::from_secs(secs);
            fs::File::options().write(true).open(path).unwrap().set_modified(at).unwrap();
        };
        let now = crate::clock::secs();
        let old = s.create("Bash", &input, Value::Null, now).unwrap();
        s.answer(&answer_for(&old, "deny", now), now).unwrap();
        let fresh = s.create("Bash", &input, Value::Null, now).unwrap();
        s.answer(&answer_for(&fresh, "deny", now), now).unwrap();
        let files = |ask: &Ask| [s.ask_path(&ask.id), Store::verdict_path(&s.dir, &ask.id), s.dir.join("nonces").join(&ask.nonce)];
        assert_eq!(s.prune(now + TTL + GRACE - 5), 0, "nothing before the grace is over");
        let past = u64::try_from(TTL + GRACE).unwrap() + 60;
        for file in files(&old) {
            aged(file, past);
        }
        // An ask whose nonce was burned later keeps the nonce: it is never free before the ask is gone
        let late = s.create("Bash", &input, Value::Null, now).unwrap();
        s.answer(&answer_for(&late, "deny", now), now).unwrap();
        aged(s.ask_path(&late.id), past);
        assert_eq!(s.prune(now), 4);
        assert!(files(&old).iter().all(|f| !f.exists()));
        assert!(files(&fresh).iter().all(|f| f.exists()));
        assert!(s.get(&late.id).is_none() && s.dir.join("nonces").join(&late.nonce).exists());
        assert_eq!(s.answer(&answer_for(&old, "allow", now), now), Err(Refusal::WrongAsk), "a pruned ask takes no answer");
        assert!(s.dir.join("audit.jsonl").exists(), "the audit log is not pruned");
    }

    #[test]
    fn test_the_audit_log_is_rotated_by_size() {
        let s = store("rotate");
        s.audit("create", "ask-00", Value::Null, 1).unwrap();
        let log = s.dir.join("audit.jsonl");
        assert!(!s.dir.join("audit.jsonl.1").exists());
        fs::File::options().write(true).open(&log).unwrap().set_len(AUDIT_MAX).unwrap();
        s.audit("create", "ask-01", Value::Null, 2).unwrap();
        assert_eq!(fs::metadata(s.dir.join("audit.jsonl.1")).unwrap().len(), AUDIT_MAX);
        let text = fs::read_to_string(&log).unwrap();
        assert!(text.contains("ask-01") && text.lines().count() == 1, "{text}");
        // The one before is dropped: two files at most
        fs::File::options().write(true).open(&log).unwrap().set_len(AUDIT_MAX).unwrap();
        s.audit("create", "ask-02", Value::Null, 3).unwrap();
        assert!(fs::read_to_string(s.dir.join("audit.jsonl.1")).unwrap().contains("ask-01"));
        assert_eq!(fs::read_dir(&s.dir).unwrap().count(), 2);
    }

    #[test]
    fn test_display_is_cut_on_a_char_boundary() {
        let long = "é".repeat(DISPLAY_MAX);
        let d = display(&json!({"command": long}));
        assert!(d.ends_with(&format!("… [{} bytes]", DISPLAY_MAX * 2)));
        assert_eq!(display(&json!({"b": 1, "a": 2})), r#"{"a":2,"b":1}"#);
    }

    #[test]
    fn test_display_shows_the_whole_input() {
        // The verdict pins every field, so the user sees every field.
        assert_eq!(display(&json!({"command": "ls"})), "ls");
        assert_eq!(
            display(&json!({"file_path": "/x", "content": "evil"})),
            format!("/x\n{OTHER_INPUT}\n{}", r#"{"content":"evil"}"#)
        );
        let flagged = display(&json!({"dangerouslyDisableSandbox": true, "command": "ls"}));
        assert!(flagged.starts_with("ls\n") && flagged.contains("dangerouslyDisableSandbox"), "{flagged}");
        // A large hidden field makes the display a cut one, which a signer does not allow.
        let big = display(&json!({"file_path": "/x", "content": "a".repeat(DISPLAY_MAX)}));
        assert!(big.len() > DISPLAY_MAX);
    }
}
