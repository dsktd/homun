//! Permission cooldown of `homund approve`: a subagent whose tool calls keep raising permission
//! prompts is denied for a while, with a reason pointing at typed MCP tools and batching. The
//! Manager's own session (a record without `agent`) is never limited. Settings are read from
//! `answers/cooldown.json` {enabled, burst, window, cooldown, emacs} (written by Neomoon's
//! `claude-approve-cooldown*` settings; absent means the defaults, on). State is one file per
//! agent, `cooldown/<agent id>.json` {prompts, emacs, until}, beside the requests. Each denial
//! is appended to the event log as a `PermissionCooldown` event.

use std::fs;
use std::path::Path;

use serde_json::Value;
use serde_json::json;

#[derive(Debug, PartialEq)]
pub struct Settings {
    pub enabled: bool,
    /// Prompts an agent may raise within `window` seconds before the cooldown starts.
    pub burst: usize,
    pub window: u64,
    /// Seconds the cooldown lasts.
    pub cooldown: u64,
    /// Raw Emacs socket calls an agent may prompt for within `window` seconds.
    pub emacs: usize,
}

impl Settings {
    pub fn load(answers: &Path) -> Settings {
        let v: Value = fs::read_to_string(answers.join("cooldown.json"))
            .ok()
            .and_then(|t| serde_json::from_str(&t).ok())
            .unwrap_or(Value::Null);
        let num = |k: &str, d: u64| v[k].as_u64().unwrap_or(d);
        Settings {
            enabled: v["enabled"].as_bool().unwrap_or(true),
            burst: num("burst", 3) as usize,
            window: num("window", 600),
            cooldown: num("cooldown", 600),
            emacs: num("emacs", 1) as usize,
        }
    }
}

/// Whether `record` is a shell call to the Emacs socket.
pub fn is_emacs(record: &Value) -> bool {
    record["tool"] == "Bash" && record["summary"].as_str().is_some_and(|c| c.contains("emacsclient"))
}

fn reason(emacs: bool, cooldown: u64) -> String {
    let minutes = cooldown.div_ceil(60);
    if emacs {
        "Auto-denied: raw emacsclient / Emacs socket calls need the user's approval and must be rare. \
         Use the typed mcp__plugin_homun_emacs__* (or mcp__plugin_neomoon_emacs__*) tools instead, or batch everything into one call; \
         if none fits, stop and report to the manager which tool you need."
            .to_string()
    } else {
        format!(
            "Auto-denied: permission cooldown. You raised too many permission prompts, so the user is not \
             asked again for {minutes} min. Use the typed MCP tools (mcp__plugin_homun_git__*, \
             mcp__plugin_homun_emacs__*, or the same under mcp__plugin_neomoon_*), batch the work into one script or call, or stop and report \
             to the manager what you need approved."
        )
    }
}

/// The denial reason when `record` (a subagent's request) must be auto-denied at `now`, else
/// None; counts the prompt when it is let through to the user.
pub fn check(dir: &Path, settings: &Settings, record: &Value, now: u64) -> Option<String> {
    if !settings.enabled {
        return None;
    }
    let agent = record["agent"]["id"].as_str().filter(|a| !a.is_empty())?;
    let key: String = agent.chars().filter(|c| c.is_ascii_alphanumeric() || "-_".contains(*c)).collect();
    let file = dir.join("cooldown").join(format!("{key}.json"));
    let state: Value = fs::read_to_string(&file)
        .ok()
        .and_then(|t| serde_json::from_str(&t).ok())
        .unwrap_or(Value::Null);
    let recent = |k: &str| -> Vec<u64> {
        state[k].as_array().into_iter().flatten().filter_map(Value::as_u64)
            .filter(|t| t + settings.window > now).collect()
    };
    let (mut prompts, mut emacs) = (recent("prompts"), recent("emacs"));
    let mut until = state["until"].as_u64().unwrap_or(0);
    let raw = is_emacs(record);
    let denial = if until > now {
        Some(reason(raw, settings.cooldown))
    } else if raw && emacs.len() >= settings.emacs {
        Some(reason(true, settings.cooldown))
    } else if prompts.len() >= settings.burst {
        until = now + settings.cooldown;
        Some(reason(raw, settings.cooldown))
    } else {
        None
    };
    if denial.is_none() {
        prompts.push(now);
        if raw {
            emacs.push(now);
        }
    }
    let _ = fs::create_dir_all(file.parent()?).and_then(|()| {
        fs::write(&file, json!({"prompts": prompts, "emacs": emacs, "until": until}).to_string())
    });
    denial
}

/// Appends a `PermissionCooldown` line for the auto-denied `record` to the event log in `events`.
pub fn log_event(events: &Path, record: &Value, now: u64) {
    let hint: String = record["summary"].as_str().unwrap_or("").chars().take(50).collect();
    let line = json!({
        "ts": now, "event": "PermissionCooldown", "session": "",
        "kind": record["agent_name"],
        "summary": format!("{} auto-denied: {} {}", record["agent_name"].as_str().unwrap_or("?"),
                           record["tool"].as_str().unwrap_or("?"), hint.replace('\n', " ")),
    });
    let file = events.join("log.jsonl");
    let _ = fs::create_dir_all(events).and_then(|()| {
        if fs::metadata(&file).is_ok_and(|m| m.len() > 5_242_880) {
            let _ = fs::rename(&file, events.join("log.jsonl.1"));
        }
        fs::OpenOptions::new().create(true).append(true).open(&file)
            .and_then(|mut f| std::io::Write::write_all(&mut f, format!("{line}\n").as_bytes()))
    });
}

#[cfg(test)]
mod test {
    use super::*;

    fn rec(cmd: &str, agent: Option<&str>) -> Value {
        json!({"tool": "Bash", "summary": cmd, "agent_name": "Explore",
               "agent": agent.map(|a| json!({"id": a, "type": "Explore"}))})
    }

    fn tmp(name: &str) -> std::path::PathBuf {
        let d = std::env::temp_dir().join(format!("cooldown-{name}-{}", std::process::id()));
        let _ = fs::remove_dir_all(&d);
        d
    }

    #[test]
    fn test_burst_then_cooldown_then_recovery() {
        let (d, s) = (tmp("burst"), Settings::load(Path::new("/nonexistent")));
        assert_eq!((s.burst, s.window, s.cooldown, s.emacs), (3, 600, 600, 1));
        for t in 0..3 {
            assert!(check(&d, &s, &rec("ls", Some("a1")), 100 + t).is_none());
        }
        assert!(check(&d, &s, &rec("ls", Some("a1")), 110).unwrap().contains("cooldown"));
        assert!(check(&d, &s, &rec("ls", Some("a2")), 111).is_none(), "per agent");
        assert!(check(&d, &s, &rec("ls", None), 112).is_none(), "manager never");
        assert!(check(&d, &s, &rec("ls", Some("a1")), 700).is_some(), "still cooling");
        assert!(check(&d, &s, &rec("ls", Some("a1")), 711).is_none(), "cooldown over");
        let _ = fs::remove_dir_all(&d);
    }

    #[test]
    fn test_emacs_is_strict_and_disabled_is_off() {
        let (d, s) = (tmp("emacs"), Settings::load(Path::new("/nonexistent")));
        let e = rec("emacsclient -s x --eval '(+ 1 1)'", Some("a1"));
        assert!(check(&d, &s, &e, 10).is_none());
        assert!(check(&d, &s, &e, 11).unwrap().contains("mcp__plugin_homun_emacs__"));
        assert!(check(&d, &s, &e, 11).unwrap().contains("mcp__plugin_neomoon_emacs__"));
        assert!(check(&d, &s, &rec("ls", Some("a1")), 12).is_none(), "plain calls still pass");
        let off = Settings { enabled: false, ..s };
        assert!(check(&d, &off, &e, 13).is_none());
        let _ = fs::remove_dir_all(&d);
    }

    #[test]
    fn test_settings_file_and_event_line() {
        let d = tmp("conf");
        fs::create_dir_all(&d).unwrap();
        fs::write(d.join("cooldown.json"), r#"{"burst":5,"emacs":0,"enabled":true}"#).unwrap();
        let s = Settings::load(&d);
        assert_eq!((s.burst, s.emacs, s.window), (5, 0, 600));
        log_event(&d, &rec("ls -la", Some("a1")), 42);
        let log = fs::read_to_string(d.join("log.jsonl")).unwrap();
        assert!(log.contains("\"event\":\"PermissionCooldown\"") && log.contains("ls -la"));
        let _ = fs::remove_dir_all(&d);
    }
}
