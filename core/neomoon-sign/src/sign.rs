//! What the signer shows of an ask and how a choice made in the popup becomes a verdict.

use std::path::Path;

use neomoon_core::ask::Answer;
use neomoon_core::ask::Ask;
use neomoon_core::ask::DISPLAY_MAX;
use neomoon_core::ask::Refusal;
use neomoon_core::ask::Store;
use neomoon_core::ask::V;
use neomoon_core::ask::Verdict;
use neomoon_core::ask::canonical;
use neomoon_core::ask::valid_id;
use serde_json::Value;

use crate::text::Row;
use crate::text::spell;
use crate::text::wrap;

/// The device name of the host popup in verdicts and the audit log.
pub const DEVICE: &str = "desktop";
/// The popup's text area, in characters.
pub const COLS: usize = 92;
pub const ROWS: usize = 26;
/// The longest tool name shown whole.
const TOOL_MAX: usize = 48;

pub const USAGE: &str = "neomoon-sign [watch]   show each open ask of askd in a popup, one at a time\n\
neomoon-sign <ask-id>  show that ask\n\
An ask is answered only in the popup: Deny, Later, or hold Allow. Nothing on the command line answers.\n\
NEOMOON_ASK_STATE and XDG_STATE_HOME (askd's state) and NEOMOON_SIGN_FONT (a monospace .ttf) are read from the environment.\n";

#[derive(Debug, PartialEq)]
pub enum Command {
    Watch,
    One(String),
}

/// The command line. It names at most an ask: no argument carries a choice.
pub fn command(args: &[String]) -> Result<Command, &'static str> {
    match args {
        [] => Ok(Command::Watch),
        [verb] if verb == "watch" => Ok(Command::Watch),
        [id] if valid_id(id) => Ok(Command::One(id.clone())),
        _ => Err(USAGE),
    }
}

/// Why this is a container, if it is one: the signer answers only from the host. `root` is `/`
/// and `env` the environment.
pub fn container(
    root: &Path,
    env: &dyn Fn(&str) -> Option<String>,
) -> Option<&'static str> {
    if root.join("run/.containerenv").exists() {
        Some("/run/.containerenv exists")
    } else if root.join(".dockerenv").exists() {
        Some("/.dockerenv exists")
    } else if env("container").is_some_and(|v| !v.is_empty()) {
        Some("the environment variable `container` is set")
    } else {
        None
    }
}

#[derive(Clone, Copy, Debug, PartialEq)]
pub enum Choice {
    Allow,
    Deny,
}

/// One ask as the popup shows it.
pub struct View {
    ask: Ask,
    pub tool: String,
    /// Who asked, as the request said (the agent's own words), on one line; empty when unsaid.
    pub origin: String,
    /// The rows of the display that fit the popup.
    pub rows: Vec<Row>,
    /// How many characters or runs were spelled out (`text::spell`).
    pub spelled: usize,
    /// Whether the user sees all of the ask: askd kept the display whole, and the tool name and
    /// every row fit. An ask that is not complete cannot be allowed here.
    pub complete: bool,
}

impl View {
    pub fn new(
        ask: Ask,
        has_glyph: &dyn Fn(char) -> bool,
    ) -> Self {
        let (tool, tool_spelled) = spell(&ask.tool, has_glyph);
        let (display, spelled) = spell(&ask.display, has_glyph);
        let mut rows = wrap(&display, COLS);
        let origin = match &ask.origin {
            Value::Null => String::new(),
            said => spell(&canonical(said), has_glyph).0.replace('\n', "<U+000A>"),
        };
        let complete = ask.display.len() <= DISPLAY_MAX
            && rows.len() <= ROWS
            && tool_spelled == 0
            && !tool.contains('\n')
            && (1..=TOOL_MAX).contains(&tool.chars().count());
        rows.truncate(ROWS);
        Self {
            tool: tool.replace('\n', "<U+000A>").chars().take(TOOL_MAX).collect(),
            origin: origin.chars().take(COLS).collect(),
            rows,
            spelled,
            complete,
            ask,
        }
    }

    pub fn ask(&self) -> &Ask {
        &self.ask
    }
}

#[derive(Debug, PartialEq)]
pub enum Refused {
    /// The popup did not show all of the ask, so it cannot allow it.
    NotShown,
    Store(Refusal),
}

/// Writes the verdict for the choice the user made on `view`. The answer carries the nonce and
/// the hash of the ask as it was shown; the store checks both against the ask it holds.
pub fn answer(
    store: &Store,
    view: &View,
    choice: Choice,
    now: i64,
) -> Result<Verdict, Refused> {
    if choice == Choice::Allow && !view.complete {
        return Err(Refused::NotShown);
    }
    let ask = view.ask();
    let answer = Answer {
        v: V,
        ask: ask.id.clone(),
        nonce: ask.nonce.clone(),
        qhash: ask.shown_hash(),
        choice: match choice {
            Choice::Allow => "allow".into(),
            Choice::Deny => "deny".into(),
        },
        device: DEVICE.into(),
        ts: now,
    };
    store.answer(&answer, now).map_err(Refused::Store)
}

#[cfg(test)]
mod test {
    use std::fs;

    use neomoon_core::ask::TTL;
    use serde_json::json;

    use super::*;

    fn all(_: char) -> bool {
        true
    }

    fn store(name: &str) -> Store {
        let dir = std::env::temp_dir().join(format!("sign-{name}-{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        Store::new(dir)
    }

    fn args(list: &[&str]) -> Vec<String> {
        list.iter().map(|s| s.to_string()).collect()
    }

    #[test]
    fn test_a_hold_in_the_popup_becomes_the_verdict() {
        let s = store("allow");
        let ask = s.create("Bash", &json!({"command": "ls"}), json!({"session": "m"}), 100).unwrap();
        let view = View::new(s.get(&ask.id).unwrap(), &all);
        assert!(view.complete);
        assert_eq!((view.tool.as_str(), view.rows[0].text.as_str()), ("Bash", "ls"));
        let verdict = answer(&s, &view, Choice::Allow, 101).unwrap();
        assert_eq!((verdict.choice.as_str(), verdict.device.as_str()), ("allow", DEVICE));
        assert_eq!(verdict.input_sha256, ask.input_sha256);
        assert_eq!(s.verdict(&ask.id), Some(verdict));
        assert!(s.pending(102).is_empty());
        let audit = fs::read_to_string(s.dir.join("audit.jsonl")).unwrap();
        assert!(audit.contains(r#""event":"verdict""#) && audit.contains(r#""device":"desktop""#));
    }

    #[test]
    fn threat_no_command_line_answers() {
        // Whatever a container gets a host shell to run, the arguments cannot say allow.
        assert_eq!(command(&[]), Ok(Command::Watch));
        assert_eq!(command(&args(&["watch"])), Ok(Command::Watch));
        assert_eq!(command(&args(&["ask-0a1b"])), Ok(Command::One("ask-0a1b".into())));
        for bad in [
            &["allow"][..],
            &["ask-0a1b", "allow"],
            &["ask-0a1b", "--allow"],
            &["ask-0a1b", "--yes"],
            &["--choice=allow", "ask-0a1b"],
            &["watch", "--allow-all"],
            &["answer", "ask-0a1b", "allow"],
            &["../verdicts/ask-0a1b"],
            &["ask-0a1b.json"],
            &["-y"],
        ] {
            assert_eq!(command(&args(bad)), Err(USAGE), "{bad:?}");
        }
    }

    #[test]
    fn threat_the_signer_knows_a_container() {
        let root = std::env::temp_dir().join(format!("sign-root-{}", std::process::id()));
        let _ = fs::remove_dir_all(&root);
        fs::create_dir_all(root.join("run")).unwrap();
        let none = |_: &str| None;
        assert_eq!(container(&root, &none), None, "a host");
        assert!(container(&root, &|k| (k == "container").then(|| "podman".to_string())).is_some());
        assert_eq!(container(&root, &|_| Some(String::new())), None, "an empty variable");
        fs::write(root.join(".dockerenv"), "").unwrap();
        assert!(container(&root, &none).is_some());
        fs::remove_file(root.join(".dockerenv")).unwrap();
        fs::write(root.join("run/.containerenv"), "").unwrap();
        assert!(container(&root, &none).is_some());
    }

    #[test]
    fn threat_a_state_directory_that_cannot_be_written_gives_no_verdict() {
        // The container's view of askd's state is a read-only mount. Here the nonce, then the
        // verdict, cannot be written because a regular file is in the way, which stops root too.
        for blocked in ["nonces", "verdicts"] {
            let s = store(&format!("readonly-{blocked}"));
            let ask = s.create("Bash", &json!({"command": "ls"}), Value::Null, 100).unwrap();
            fs::write(s.dir.join(blocked), "").unwrap();
            let view = View::new(ask.clone(), &all);
            assert!(matches!(answer(&s, &view, Choice::Allow, 101), Err(Refused::Store(_))), "{blocked}");
            assert!(s.verdict(&ask.id).is_none(), "{blocked}");
        }
    }

    #[test]
    fn threat_an_ask_not_shown_whole_cannot_be_allowed() {
        let s = store("cut");
        // askd cut the display: the command is longer than it keeps.
        let long = s.create("Bash", &json!({"command": format!("ls {}", "a".repeat(DISPLAY_MAX))}), Value::Null, 100).unwrap();
        // More rows than the popup has, with the harm at the end.
        let tall = s.create("Bash", &json!({"command": format!("ls{}rm -rf ~", "\n".repeat(ROWS))}), Value::Null, 100).unwrap();
        // A write whose content does not fit.
        let write = s.create("Write", &json!({"file_path": "/x", "content": "evil\n".repeat(ROWS * COLS / 6 + 1)}), Value::Null, 100).unwrap();
        // A tool name that is not a plain short name.
        let tool = s.create(&"T".repeat(TOOL_MAX + 1), &json!({"command": "ls"}), Value::Null, 100).unwrap();
        let odd = s.create("Bash\u{202E}", &json!({"command": "ls"}), Value::Null, 100).unwrap();
        let lines = s.create("Bash\nAllow", &json!({"command": "ls"}), Value::Null, 100).unwrap();
        let empty = s.create("", &json!({"command": "ls"}), Value::Null, 100).unwrap();
        for ask in [long, tall, write, tool, odd, lines, empty] {
            let view = View::new(ask.clone(), &all);
            assert!(!view.complete, "{}", ask.tool);
            assert!(view.rows.len() <= ROWS);
            assert_eq!(answer(&s, &view, Choice::Allow, 101), Err(Refused::NotShown));
            assert!(s.verdict(&ask.id).is_none(), "nothing written, nonce not burned");
            assert_eq!(answer(&s, &view, Choice::Deny, 101).unwrap().choice, "deny", "it can be denied");
        }
    }

    #[test]
    fn threat_the_whole_input_is_shown() {
        // Fields beside the command are part of what is allowed, so they are on screen.
        let s = store("fields");
        let ask = s.create("Bash", &json!({"command": "ls", "dangerouslyDisableSandbox": true}), Value::Null, 100).unwrap();
        let view = View::new(ask, &all);
        let shown: Vec<&str> = view.rows.iter().map(|r| r.text.as_str()).collect();
        assert_eq!(shown, ["ls", neomoon_core::ask::OTHER_INPUT, r#"{"dangerouslyDisableSandbox":true}"#]);
        assert!(view.complete);
    }

    #[test]
    fn threat_hidden_text_in_an_ask_is_spelled_out() {
        let s = store("spell");
        let ask = s
            .create("Bash", &json!({"command": "echo ok \u{202E}~ fr- mr"}), json!({"session": "the user\u{200B}\nAllow"}), 100)
            .unwrap();
        let view = View::new(ask, &all);
        assert_eq!(view.rows[0].text, "echo ok <U+202E>~ fr- mr");
        assert_eq!(view.spelled, 1);
        assert_eq!(view.origin, r#"{"session":"the user<U+200B>\nAllow"}"#, "one line, nothing hidden");
        // A letter that looks like an ASCII one is spelled out too, whatever the font draws.
        let ask = s.create("Bash", &json!({"command": "cat pаss"}), Value::Null, 100).unwrap();
        assert_eq!(View::new(ask, &all).rows[0].text, "cat p<U+0430>ss");
    }

    #[test]
    fn threat_an_ask_that_changed_under_the_popup_is_refused() {
        let s = store("swap");
        let ask = s.create("Bash", &json!({"command": "ls"}), Value::Null, 100).unwrap();
        let view = View::new(ask.clone(), &all);
        // The stored ask now shows another command (only askd writes there; it must not matter).
        let other = Ask::permission(ask.id.clone(), ask.nonce.clone(), "Bash", &json!({"command": "rm -rf ~"}), Value::Null, 100);
        fs::write(s.dir.join("asks").join(format!("{}.json", ask.id)), serde_json::to_string(&other).unwrap()).unwrap();
        assert_eq!(answer(&s, &view, Choice::Allow, 101), Err(Refused::Store(Refusal::Qhash)));
        assert!(s.verdict(&ask.id).is_none());
    }

    #[test]
    fn threat_a_stale_popup_gives_no_allow() {
        let s = store("stale");
        // The ask expired while the popup was up.
        let ask = s.create("Bash", &json!({"command": "ls"}), Value::Null, 100).unwrap();
        let view = View::new(ask.clone(), &all);
        assert_eq!(answer(&s, &view, Choice::Allow, 100 + TTL + 1), Err(Refused::Store(Refusal::Expired)));
        assert!(s.verdict(&ask.id).is_none());
        // Another device answered first: its verdict stands.
        let ask = s.create("Bash", &json!({"command": "ls"}), Value::Null, 100).unwrap();
        let view = View::new(ask.clone(), &all);
        assert_eq!(answer(&s, &view, Choice::Deny, 101).unwrap().choice, "deny");
        assert_eq!(answer(&s, &view, Choice::Allow, 102), Err(Refused::Store(Refusal::Closed)));
        assert_eq!(s.verdict(&ask.id).unwrap().choice, "deny");
        // An ask the store never made cannot be answered.
        let forged = Ask::permission("ask-00ff".into(), "ab".repeat(16), "Bash", &json!({"command": "ls"}), Value::Null, 100);
        assert_eq!(answer(&s, &View::new(forged, &all), Choice::Allow, 101), Err(Refused::Store(Refusal::WrongAsk)));
    }
}
