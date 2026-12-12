//! `homund plan` against `run.nu container plan` for every role in roles.toml, offline, on two
//! fixture homes: a bare one, and one with host config, markers, local roles, other roles' state
//! and ad-hoc mounts and ports state (which must not reach the plan).

use std::path::Path;
use std::path::PathBuf;
use std::process::Command;

use serde_json::Value;

fn checkout() -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR")).join("../..").canonicalize().unwrap()
}

fn fixture(name: &str) -> PathBuf {
    let home = std::env::temp_dir().join(format!("homund-parity-{}-{name}", std::process::id()));
    let _ = std::fs::remove_dir_all(&home);
    std::fs::create_dir_all(home.join("run")).unwrap();
    home
}

fn write(
    home: &Path,
    file: &str,
    text: &str,
) {
    let path = home.join(file);
    std::fs::create_dir_all(path.parent().unwrap()).unwrap();
    std::fs::write(path, text).unwrap();
}

fn rich(home: &Path) {
    let doom = home.join("doom");
    std::fs::create_dir_all(&doom).unwrap();
    let config = serde_json::json!({
        "roles": ["auditor"],
        "kvm": true,
        "edge": { "domain": "example.net" },
        "neomoon": { "config": doom },
    });
    write(home, ".config/claude/config.json", &config.to_string());
    write(home, ".config/claude/agent.json", "{}");
    // the new state paths here; live() below keeps the old ones, which are still read
    write(home, ".config/neomoon/homun.toml", "gpu = true\n");
    write(home, ".config/claude/mechanic", "");
    write(home, ".config/claude/cpuset", "0-3\n");
    write(home, ".config/neomoon/roles/reviewer.json", r#"{"container": true, "access": {"gh": true}}"#);
    write(
        home,
        ".config/neomoon/roles/sandbox.json",
        r#"{"seat": {"kind": "box", "name": "claude-sandbox"}, "health": "true", "box": {
            "release": "/run/box/app/release", "program": "app", "args": ["-c", "/run/box/ctx/c.toml"],
            "env": {"MODE": "local", "STATE_DIRECTORY": "/run/box/state"},
            "mounts": [{"src": "@root/.services/app/ctx", "at": "/run/box/ctx"},
                       {"src": "@root/.services/app/state", "at": "/run/box/state", "mode": "rw"}],
            "secrets": [{"name": "app-token", "at": "/run/secrets/token"}],
            "egress": ["example.com", "*.example.com"], "host_ports": [8081]}}"#,
    );
    write(home, ".config/neomoon/roles/mechanic.json", r#"{"access": {"secrets": "ro"}}"#);
    std::fs::create_dir_all(home.join(".local/share/claude/claude")).unwrap();
    std::fs::create_dir_all(home.join(".local/share/claude/mechanic/claude")).unwrap();
}

fn command(
    home: &Path,
    program: impl AsRef<std::ffi::OsStr>,
) -> Command {
    let mut command = Command::new(program);
    command
        .env_clear()
        .env("PATH", std::env::var_os("PATH").unwrap())
        .env("HOME", home)
        .env("XDG_RUNTIME_DIR", home.join("run"))
        .env("DBUS_SESSION_BUS_ADDRESS", "unix:path=/nonexistent")
        .current_dir(checkout());
    command
}

fn output(command: &mut Command) -> Option<String> {
    let out = command.output().unwrap();
    out.status.success().then(|| String::from_utf8(out.stdout).unwrap())
}

fn code_line(
    code: &Value,
    pin_rev: &str,
) -> String {
    let short = |rev: &str| if rev.is_empty() { "-".to_string() } else { rev[..7].to_string() };
    if code["live"].as_bool().unwrap() {
        format!("code live {} (pin {})", &code["rev"].as_str().unwrap()[..7], short(pin_rev))
    } else {
        format!("code pin {}", short(pin_rev))
    }
}

/// The spec in the line format of `homun container plan`.
fn text(
    key: &str,
    plan: &Value,
    pin_rev: &str,
) -> String {
    let spec = &plan["spec"];
    let lines = |v: &Value| -> Vec<String> {
        v.as_array().unwrap().iter().map(|s| s.as_str().unwrap().to_string()).collect()
    };
    let prep = &spec["prep"];
    let mut out = vec![
        format!("# neom container plan {key}"),
        format!("name {}", spec["name"].as_str().unwrap()),
        format!("role {}", spec["role"].as_str().unwrap()),
        format!("hash {}", plan["hash"].as_str().unwrap()),
        code_line(&spec["code"], pin_rev),
        "[args]".into(),
    ];
    out.extend(lines(&spec["args"]));
    out.push("[cmd]".into());
    out.extend(lines(&spec["cmd"]));
    out.push("[health]".into());
    out.extend(lines(&spec["health"]));
    out.push("[prep]".into());
    out.extend(lines(&prep["mkdirs"]).into_iter().map(|d| format!("mkdir {d}")));
    out.extend(lines(&prep["touches"]).into_iter().map(|f| format!("touch {f}")));
    out.extend(lines(&prep["networks"]).into_iter().map(|n| format!("network {n}")));
    if let Some(seed) = prep["seed"].as_object() {
        out.push(format!("seed {} -> {}", seed["src"].as_str().unwrap(), seed["dst"].as_str().unwrap()));
    }
    out.join("\n")
}

const PIN: &str = "0123456789abcdef0123456789abcdef01234567";
const LIVE: &str = "fedcba9876543210fedcba9876543210fedcba98";

/// A pin, and the live worktree and its state file as the host service leaves them; `tree` false
/// leaves the state without a worktree (a missing path must fall back to the pin).
fn live(
    home: &Path,
    state: &str,
    tree: bool,
) {
    write(home, ".config/homun/pin", &format!(r#"{{"rev": "{PIN}", "url": "https://example.com/homun"}}"#));
    write(home, ".local/state/neomoon/live.json", &format!(r#"{{"state": "{state}", "rev": "{LIVE}"}}"#));
    if tree {
        write(home, ".local/share/homun/live/container/entrypoint.sh", "");
    }
}

fn parity(home: &Path) {
    let pin_rev = std::fs::read_to_string(home.join(".config/homun/pin"))
        .ok()
        .map(|t| serde_json::from_str::<Value>(&t).unwrap()["rev"].as_str().unwrap().to_string())
        .unwrap_or_default();
    let toml = std::fs::read_to_string(checkout().join("roles/roles.toml")).unwrap();
    let roles: toml::Table = toml::from_str(&toml).unwrap();
    let keys = roles.keys().cloned().chain(["editor", "reviewer", "sandbox", "sandbox-egress"].map(String::from));
    let mut planned = 0;
    for key in keys {
        let nu = output(command(home, "nu").args(["run.nu", "container", "plan", &key]));
        let rust = output(command(home, env!("CARGO_BIN_EXE_homund")).args(["plan", &key, "."]));
        let rust = rust.map(|out| text(&key, &serde_json::from_str(&out).unwrap(), &pin_rev));
        assert_eq!(nu.as_deref().map(str::trim_end), rust.as_deref(), "plan of {key}");
        planned += usize::from(rust.is_some());
    }
    assert!(planned >= 3, "only {planned} roles planned");
}

#[test]
fn test_parity_bare() {
    parity(&fixture("bare"));
}

#[test]
fn test_parity_rich() {
    let home = fixture("rich");
    rich(&home);
    parity(&home);
}

/// Each state of live: `on` and `held` mount the worktree (a pinned role, the mechanic, still
/// the checkout), `off` and `broken` the checkout, and an `on` without its worktree too.
#[test]
fn test_parity_live_states() {
    for (state, tree) in [("on", true), ("held", true), ("off", true), ("broken", true), ("on", false)] {
        let home = fixture(&format!("live-{state}-{tree}"));
        rich(&home);
        live(&home, state, tree);
        parity(&home);
    }
}

/// The plan itself: which source /opt/homun has, and that the live rev is outside the hash.
#[test]
fn test_live_mounts_and_hash() {
    let plan = |home: &Path, key: &str| -> Value {
        serde_json::from_str(&output(command(home, env!("CARGO_BIN_EXE_homund")).args(["plan", key, "."])).unwrap())
            .unwrap()
    };
    let args = |p: &Value| -> Vec<String> {
        p["spec"]["args"].as_array().unwrap().iter().map(|a| a.as_str().unwrap().to_string()).collect()
    };
    let on = fixture("mounts-on");
    live(&on, "on", true);
    let manager = plan(&on, "manager");
    let live_dir = on.join(".local/share/homun/live/container");
    assert!(args(&manager).contains(&format!("--volume={}:/opt/homun:ro", live_dir.display())));
    assert!(args(&manager).iter().any(|a| a.ends_with("/container:/opt/homun-pin:ro")));
    assert!(args(&manager).contains(&"HOMUN_CODE=live".to_string()));
    assert_eq!(manager["spec"]["code"]["live"], true);

    // another live rev: same hash, so no recreate
    write(&on, ".local/state/homun/live.json", r#"{"state": "on", "rev": "1111111111111111111111111111111111111111"}"#);
    assert_eq!(plan(&on, "manager")["hash"], manager["hash"]);

    let mechanic = plan(&on, "mechanic");
    assert!(args(&mechanic).contains(&"HOMUN_CODE=pin".to_string()));
    assert!(!args(&mechanic).iter().any(|a| a.contains(".local/share/homun/live")));

    let off = fixture("mounts-off");
    live(&off, "off", true);
    let args_off = args(&plan(&off, "manager"));
    assert!(args_off.contains(&"HOMUN_CODE=pin".to_string()));
    assert!(!args_off.iter().any(|a| a.contains(".local/share/homun/live")));
}
