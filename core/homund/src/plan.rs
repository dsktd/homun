//! `homund plan <role>`: a role's container as a pure function of the host's facts, the same
//! podman arguments, health check, preparation and plan-hash as `run.nu`'s `plan` (`homun
//! container plan`). Ad-hoc mounts and relays (homun.toml) are applied to the running
//! container, so they are not part of the plan: `live` only says whether the role takes them.

use std::collections::BTreeSet;
use std::path::Path;
use std::path::PathBuf;

use anyhow::Result;
use anyhow::anyhow;
use serde::Serialize;
use serde_json::Map;
use serde_json::Value;
use sha2::Digest;
use sha2::Sha256;

use crate::env2::state_path;

/// The role a bare `homun` attaches to; its container is not told its role.
pub const PRIMARY: &str = "manager";

const SCRATCH: &str = "/tmp/claude-0";
const SECRETS_DST: &str = "/run/claude-secrets";
const ROLES_MOUNT: &str = "/run/homun-roles";
const LOCALTIME: &str = "/etc/localtime";
/// Where a box finds container/box/, the entry scripts.
const BOX_ENTRY: &str = "/opt/homun-pin/box";

/// Everything the plan reads from the host, gathered once by `Facts::gather`.
#[derive(Clone, Debug, Default)]
pub struct Facts {
    pub home: String,
    pub checkout: String,
    pub config_home: String,
    pub runtime: Option<String>,
    pub uid: u32,
    pub dbus: bool,
    pub hostcfg_file: String,
    pub hostcfg: Value,
    /// `~/.config/neomoon/homun.toml` (`$NEOMOON_TOML`): the `gpu` and `kvm` the plan reads.
    pub homun_toml: Value,
    /// Every role, shipped and host-local, in the manifests' order.
    pub roles: Map<String, Value>,
    pub shipped: BTreeSet<String>,
    /// The host-local role files, each (its path with links resolved, its name).
    pub role_files: Vec<(String, String)>,
    /// `/etc/localtime` with its symlinks resolved.
    pub localtime: Option<String>,
    pub cpuset_file: Option<String>,
    /// `live.json` of the live code (lib/live.nu): state, rev; empty when live was never on.
    pub live: Value,
    /// The pinned commit of `~/.config/neomoon/pin`, when the file is a valid pin.
    pub pin_rev: String,
    /// The paths among the ones the plan asks about that exist.
    pub present: BTreeSet<String>,
}

/// One container's plan.
#[derive(Clone, Debug, Serialize)]
pub struct PodmanSpec {
    pub name: String,
    pub role: String,
    pub args: Vec<String>,
    pub cmd: Vec<String>,
    pub health: Vec<String>,
    pub prep: Prep,
    pub live: bool,
    pub code: Code,
    /// A box's proxy container, started and stopped with it (`<name>-egress`).
    pub companion: Option<Box<PodmanSpec>>,
    /// A box: it gets only the `from host` relays of its `box.host_ports`.
    #[serde(rename = "box")]
    pub boxed: bool,
}

/// Where `/opt/homun` comes from: the live worktree's `container/` or the pinned checkout's.
/// The revs are display only: they are not in `args`, so a live advance never changes the hash.
#[derive(Clone, Debug, Serialize)]
pub struct Code {
    pub src: String,
    pub rev: String,
    pub live: bool,
}

/// What the host creates before `podman run`, so podman does not guess file or directory.
#[derive(Clone, Debug, Serialize)]
pub struct Prep {
    pub mkdirs: Vec<String>,
    pub touches: Vec<String>,
    pub seed: Option<Seed>,
    /// Internal networks created when missing.
    pub networks: Vec<String>,
}

#[derive(Clone, Debug, Serialize)]
pub struct Seed {
    pub src: String,
    pub dst: String,
}

/// A container: a seated role or Neomoon's container.
#[derive(Clone, Debug)]
struct Seat {
    role: String,
    name: String,
    state: String,
    notify: bool,
    wayland: bool,
    cockpit: bool,
    boxed: bool,
    manifest: Value,
}

struct Mount {
    src: String,
    dst: String,
    mode: &'static str,
}

impl Mount {
    fn new(
        src: impl Into<String>,
        dst: impl Into<String>,
        mode: &'static str,
    ) -> Mount {
        Mount {
            src: src.into(),
            dst: dst.into(),
            mode,
        }
    }
}

/// What differs between the containers.
struct Shape {
    workdir: String,
    gh: bool,
    own_claude: bool,
    mkdirs: Vec<String>,
    env: Vec<String>,
    extra: Vec<Mount>,
    volumes: Vec<String>,
    seed: Option<Seed>,
}

fn join(
    base: &str,
    part: &str,
) -> String {
    format!("{base}/{part}")
}

fn get<'a>(
    value: &'a Value,
    path: &[&str],
) -> Option<&'a Value> {
    path.iter().try_fold(value, |v, key| v.get(key))
}

fn flag(
    value: &Value,
    path: &[&str],
) -> bool {
    get(value, path).and_then(Value::as_bool).unwrap_or(false)
}

fn text<'a>(
    value: &'a Value,
    path: &[&str],
) -> Option<&'a str> {
    get(value, path).and_then(Value::as_str)
}

/// `merge deep --strategy overwrite`: records merge key by key, anything else replaces.
fn merge(
    base: &mut Value,
    over: Value,
) {
    match (base, over) {
        (Value::Object(base), Value::Object(over)) => {
            for (key, value) in over {
                match base.get_mut(&key) {
                    Some(slot) => merge(slot, value),
                    None => {
                        base.insert(key, value);
                    }
                }
            }
        }
        (base, over) => *base = over,
    }
}

impl Facts {
    fn root(&self) -> String {
        join(&self.home, "claude")
    }

    fn state(&self) -> String {
        join(&self.home, ".local/share/claude")
    }

    fn config(&self) -> String {
        join(&self.home, ".config/claude")
    }

    fn roles_dir(&self) -> String {
        state_path(&self.config_home, "roles")
    }

    fn live_dir(&self) -> String {
        state_path(&env("XDG_DATA_HOME").unwrap_or_else(|| join(&self.home, ".local/share")), "live")
    }

    fn live_state_file(&self) -> String {
        state_path(&env("XDG_STATE_HOME").unwrap_or_else(|| join(&self.home, ".local/state")), "live.json")
    }

    /// `live code` of lib/live.nu: the live copy when it is on (or held) and usable, unless the role
    /// is pinned; else the pinned checkout's.
    fn code(
        &self,
        manifest: &Value,
    ) -> Code {
        let state = text(&self.live, &["state"]).unwrap_or("off");
        let usable = matches!(state, "on" | "held")
            && self.has(&join(&self.live_dir(), "container/entrypoint.sh"));
        if usable && text(manifest, &["code"]) != Some("pin") {
            Code {
                src: join(&self.live_dir(), "container"),
                rev: text(&self.live, &["rev"]).unwrap_or("").into(),
                live: true,
            }
        } else {
            Code {
                src: join(&self.checkout, "container"),
                rev: self.pin_rev.clone(),
                live: false,
            }
        }
    }

    fn has(
        &self,
        path: &str,
    ) -> bool {
        self.present.contains(path)
    }

    fn enabled(
        &self,
        key: &str,
    ) -> bool {
        let listed = self
            .hostcfg
            .get("roles")
            .and_then(Value::as_array)
            .is_some_and(|roles| roles.iter().any(|r| r.as_str() == Some(key)));
        key == PRIMARY
            || key == "editor"
            || !self.shipped.contains(key)
            || self.has(&join(&self.config(), key))
            || listed
    }

    fn gpu(&self) -> bool {
        flag(&self.homun_toml, &["gpu"]) || flag(&self.hostcfg, &["gpu"])
    }

    fn kvm(&self) -> bool {
        flag(&self.homun_toml, &["kvm"]) || flag(&self.hostcfg, &["kvm"])
    }

    fn cpuset(&self) -> String {
        match &self.cpuset_file {
            Some(cpuset) => cpuset.trim().to_string(),
            None => text(&self.hostcfg, &["cpuset"]).unwrap_or("").to_string(),
        }
    }

    /// The host config's `neomoon.config` (the old key `cockpit.config` is still read), expanded.
    fn editor_config(&self) -> Option<String> {
        let dir = text(&self.hostcfg, &["neomoon", "config"])
            .or_else(|| text(&self.hostcfg, &["cockpit", "config"]))?;
        let dir = match dir.strip_prefix('~') {
            Some(rest) => format!("{}{rest}", self.home),
            None => dir.to_string(),
        };
        Some(dir.trim_end_matches('/').to_string())
    }

    /// The containers with a role, in the manifests' order.
    fn seats(&self) -> Vec<Seat> {
        self.roles
            .iter()
            .filter_map(|(role, manifest)| {
                let seat = manifest.get("seat");
                let default = if flag(manifest, &["container"]) {
                    "container"
                } else {
                    "none"
                };
                let kind = seat.and_then(|s| text(s, &["kind"])).unwrap_or(default);
                if kind != "container" && kind != "box" {
                    return None;
                }
                let name = seat
                    .and_then(|s| text(s, &["name"]))
                    .map(str::to_string)
                    .unwrap_or_else(|| format!("homun-{role}"));
                let state = match seat.and_then(|s| text(s, &["state"])).unwrap_or(role) {
                    "" => self.state(),
                    state => join(&self.state(), state),
                };
                Some(Seat {
                    role: role.clone(),
                    name,
                    state,
                    notify: flag(manifest, &["access", "notify"]),
                    wayland: flag(manifest, &["access", "wayland"]),
                    cockpit: false,
                    boxed: kind == "box",
                    manifest: manifest.clone(),
                })
            })
            .collect()
    }

    fn editor(&self) -> Seat {
        Seat {
            role: "editor".into(),
            name: "claude-emacs".into(),
            state: join(&self.state(), "emacs"),
            notify: true,
            wayland: true,
            cockpit: true,
            boxed: false,
            manifest: Value::Null,
        }
    }

    /// Every container `homun container plan` knows: the primary, Neomoon's, the others.
    fn containers(&self) -> Vec<Seat> {
        let seats = self.seats();
        let primary = seats.iter().filter(|s| s.role == PRIMARY).cloned();
        let others = seats.iter().filter(|s| s.role != PRIMARY).cloned();
        primary.chain([self.editor()]).chain(others).collect()
    }

    fn bus_roles(&self) -> Vec<String> {
        let mut roles = vec![PRIMARY.to_string()];
        for seat in self.containers() {
            if seat.role != PRIMARY && !seat.boxed && self.enabled(&seat.role) && !roles.contains(&seat.role) {
                roles.push(seat.role);
            }
        }
        roles
    }

    fn bus(&self) -> String {
        join(&self.root(), ".services/bus")
    }

    fn inboxes(&self) -> Vec<String> {
        [
            ".services/mechanic/cal-inbox",
            ".services/update/emacs-request",
            ".services/host/requests/cockpit",
            ".services/approve/answers",
            ".services/compact/emacs-request",
        ]
        .iter()
        .map(|d| join(&self.root(), d))
        .collect()
    }

    fn secrets(&self) -> String {
        join(&self.home, ".local/share/claude-secrets/inbox")
    }

    fn mkdirs(&self) -> Vec<String> {
        let root = self.root();
        let mut dirs = vec![root.clone(), join(&root, ".bare"), join(&root, ".services")];
        dirs.extend(self.inboxes());
        dirs.push(join(&self.bus(), "user"));
        for role in self.bus_roles() {
            let dir = join(&self.bus(), &role);
            dirs.extend([
                dir.clone(),
                join(&dir, "user/host"),
                join(&dir, "user/neomoon-desktop"),
                join(&dir, "user-state"),
            ]);
        }
        dirs
    }

    fn volumes(&self) -> Vec<String> {
        let home = &self.home;
        vec![
            "--volume=claude-nix:/nix".into(),
            format!("--volume=claude-nix-cache:{home}/.cache/nix"),
            format!("--volume=claude-code:{home}/.local/share/claude"),
            format!("--volume=claude-code-bin:{home}/.local/bin"),
        ]
    }

    /// Another role's Claude state, read-only, its credentials masked; only once it exists.
    fn state_mounts(
        &self,
        src: &str,
        dst: &str,
    ) -> Vec<Mount> {
        if !self.has(src) {
            return vec![];
        }
        vec![
            Mount::new(src, dst, "ro"),
            Mount::new("/dev/null", join(dst, ".credentials.json"), "ro"),
        ]
    }

    fn cockpit_shape(
        &self,
        seat: &Seat,
        seats: &[Seat],
    ) -> Result<Shape> {
        let root = self.root();
        let config = self.editor_config();
        let mut env = vec!["--env".into(), format!("CLAUDE_ROLE={}", seat.role)];
        let mut extra = vec![];
        if let Some(config) = &config {
            env.extend(["--env".into(), format!("NEOMOON_USER_CONFIG={config}")]);
            if self.has(config) && !config.starts_with(&format!("{root}/")) {
                extra.push(Mount::new(config, config, "ro"));
            }
        }
        let primary = seats
            .iter()
            .find(|s| s.role == PRIMARY)
            .ok_or_else(|| anyhow!("no {PRIMARY} role"))?;
        extra.push(Mount::new(self.secrets(), SECRETS_DST, "rw"));
        extra.push(Mount::new(
            join(&primary.state, "claude"),
            join(&self.home, ".claude"),
            "ro",
        ));
        extra.push(Mount::new(
            "/dev/null",
            join(&self.home, ".claude/.credentials.json"),
            "ro",
        ));
        for other in seats.iter().filter(|s| s.role != PRIMARY) {
            let dst = format!("/mnt/{}-claude", other.role);
            extra.extend(self.state_mounts(&join(&other.state, "claude"), &dst));
        }
        let mut mkdirs = self.mkdirs();
        mkdirs.push(self.secrets());
        Ok(Shape {
            workdir: root,
            gh: false,
            own_claude: false,
            mkdirs,
            env,
            extra,
            volumes: self.volumes(),
            seed: None,
        })
    }

    fn role_shape(
        &self,
        seat: &Seat,
        seats: &[Seat],
    ) -> Result<Shape> {
        let manifest = &seat.manifest;
        let at = |path: &str| {
            for (prefix, with) in [
                ("@root", self.root()),
                ("@home", self.home.clone()),
                ("@state", seat.state.clone()),
            ] {
                if let Some(rest) = path.strip_prefix(prefix) {
                    return format!("{with}{rest}");
                }
            }
            path.to_string()
        };
        let secrets = text(manifest, &["access", "secrets"]);
        let own_state = join(&self.bus(), &format!("{}/user-state", seat.role));

        let mut extra: Vec<Mount> = self
            .inboxes()
            .into_iter()
            .map(|d| Mount::new(&d, d.clone(), "ro"))
            .collect();
        let roles = self.bus_roles();
        let user = roles
            .iter()
            .map(|r| join(&self.bus(), &format!("{r}/user")));
        let states = roles
            .iter()
            .map(|r| join(&self.bus(), &format!("{r}/user-state")));
        for dir in user.chain(states.filter(|d| *d != own_state)) {
            extra.push(Mount::new(&dir, dir.clone(), "ro"));
        }
        if let Some(mode) = secrets {
            let mode = if mode == "rw" { "rw" } else { "ro" };
            extra.push(Mount::new(self.secrets(), SECRETS_DST, mode));
        }
        let read = get(manifest, &["access", "read_state_of"]).and_then(Value::as_array);
        for entry in read.into_iter().flatten() {
            let key = entry
                .as_str()
                .or_else(|| text(entry, &["role"]))
                .unwrap_or("");
            let other = seats
                .iter()
                .find(|s| s.role == key)
                .ok_or_else(|| anyhow!("read_state_of: no container role {key}"))?;
            let src = join(&other.state, "claude");
            let dst = match text(entry, &["at"]) {
                Some("@host") => src.clone(),
                _ => format!("/mnt/{key}-claude"),
            };
            extra.extend(self.state_mounts(&src, &dst));
        }

        let mut volumes = self.volumes();
        let named = get(manifest, &["access", "volumes"]).and_then(Value::as_array);
        for volume in named.into_iter().flatten() {
            let name = text(volume, &["name"]).unwrap_or("");
            volumes.push(format!(
                "--volume={name}:{}",
                at(text(volume, &["at"]).unwrap_or(""))
            ));
        }

        let mut mkdirs = self.mkdirs();
        if secrets.is_some() {
            mkdirs.push(self.secrets());
        }
        let seed = get(manifest, &["session", "seed"]).map(|seed| Seed {
            src: join(&self.checkout, text(seed, &["src"]).unwrap_or("")),
            dst: at(text(seed, &["dst"]).unwrap_or("")),
        });
        let env = if seat.role == PRIMARY {
            vec![]
        } else {
            vec!["--env".into(), format!("CLAUDE_ROLE={}", seat.role)]
        };
        Ok(Shape {
            workdir: at(text(manifest, &["session", "workdir"]).unwrap_or("@root")),
            gh: flag(manifest, &["access", "gh"]),
            own_claude: true,
            mkdirs,
            env,
            extra,
            volumes,
            seed,
        })
    }

    /// The host's timezone name, from where /etc/localtime resolves to.
    fn timezone(&self) -> Option<String> {
        let resolved = self.localtime.as_deref()?;
        let parts: Vec<&str> = resolved.split('/').filter(|p| !p.is_empty()).collect();
        let at = parts.iter().position(|p| *p == "zoneinfo")?;
        let zone = &parts[at + 1..];
        if zone.is_empty() {
            None
        } else {
            Some(zone.join("/"))
        }
    }

    fn health(
        &self,
        seat: &Seat,
    ) -> Vec<String> {
        let cmd = if seat.cockpit {
            // Either daemon answering is healthy: GNU Emacs, the backup, is off by default
            format!(
                "/nix/var/nix/profiles/emacs/bin/emacsclient -s {0}/.services/claude-neomacs/socket -e t || /nix/var/nix/profiles/emacs/bin/emacsclient -s {0}/.services/emacs/socket -e t",
                self.root()
            )
        } else {
            text(&seat.manifest, &["health"])
                .unwrap_or("")
                .replace("@root", &self.root())
        };
        let mut health = vec!["--stop-timeout=5".to_string()];
        if text(&seat.manifest, &["restart"]) != Some("none") {
            health.push("--restart=on-failure:5".into());
        }
        if !cmd.is_empty() {
            health.extend([
                format!("--health-cmd={cmd}"),
                "--health-interval=30s".into(),
                "--health-timeout=10s".into(),
                "--health-retries=3".into(),
                "--health-start-period=10m".into(),
            ]);
        }
        health
    }

    fn runtime_dir(&self) -> String {
        match self.runtime.as_deref() {
            Some(dir) if !dir.is_empty() => dir.to_string(),
            _ => format!("/tmp/homun-{}", self.uid),
        }
    }

    /// A box seat (docs/custom-roles.md): one program and nothing of Neomoon's, none of the role
    /// base of `role_shape`. Its proxy container `<name>-egress` is its `companion`.
    fn box_plan(
        &self,
        seat: &Seat,
    ) -> PodmanSpec {
        let manifest = &seat.manifest;
        let boxed = manifest.get("box").cloned().unwrap_or(Value::Null);
        let list = |key: &str| get(&boxed, &[key]).and_then(Value::as_array).cloned().unwrap_or_default();
        let str_of = |v: &Value, key: &str| text(v, &[key]).unwrap_or("").to_string();
        let at = |path: &str| {
            for (prefix, with) in [
                ("@root", self.root()),
                ("@home", self.home.clone()),
                ("@state", seat.state.clone()),
            ] {
                if let Some(rest) = path.strip_prefix(prefix) {
                    return format!("{with}{rest}");
                }
            }
            path.to_string()
        };
        let net = format!("neomoon-box-{}", seat.role);
        let entry = format!("--volume={}:{BOX_ENTRY}:ro", join(&self.checkout, "container/box"));
        let mounts: Vec<(String, String, String)> = list("mounts")
            .iter()
            .map(|m| (at(&str_of(m, "src")), str_of(m, "at"), text(m, &["mode"]).unwrap_or("ro").to_string()))
            .collect();
        let patterns: Vec<String> = list("egress").iter().filter_map(|p| p.as_str().map(String::from)).collect();
        let egress = format!("{}-egress", seat.name);
        // Not the image's entrypoint: it sets up a Neomoon role (Claude install, Nix profile) and exits here
        let hard = ["--entrypoint=/usr/bin/env", "--tty=false", "--interactive=false", "--read-only", "--tmpfs=/tmp", "--cap-drop=all", "--security-opt=no-new-privileges", "--env", "HOME=/tmp"];
        let prep = Prep {
            mkdirs: mounts.iter().filter(|m| m.2 == "rw").map(|m| m.0.clone()).collect(),
            touches: vec![],
            seed: None,
            networks: vec![net.clone()],
        };
        let code = self.code(manifest);
        let companion = (!patterns.is_empty()).then(|| {
            let mut args: Vec<String> = [format!("--name={egress}"), format!("--hostname={egress}"), format!("--network={net}"), "--network=podman".into()].into();
            args.extend(hard.map(String::from));
            args.extend(["--pids-limit=128", "--memory=256m", "--volume=claude-nix:/nix:ro"].map(String::from));
            args.push(entry.clone());
            // Its resolvers, asked by the proxy itself: podman's --dns only feeds aardvark, which
            // does not forward outside names on the box's internal network
            args.extend(["--env".into(), format!("EGRESS_DNS={}", upstream_dns().join(","))]);
            // The proxy's own log goes beside the box's, when the box's log directory is a rw mount
            let log = text(&boxed, &["log"]).unwrap_or("/tmp/box.log");
            let logdir = std::path::Path::new(log).parent().and_then(|d| d.to_str()).unwrap_or("");
            for m in mounts.iter().filter(|m| m.1 == logdir && m.2 == "rw") {
                args.extend([format!("--volume={}:{}:rw", m.0, m.1), "--env".into(), format!("EGRESS_LOG={}/egress.log", m.1)]);
            }
            let mut cmd: Vec<String> = ["python3".into(), "-I".into(), format!("{BOX_ENTRY}/egress")].into();
            cmd.extend(patterns.iter().cloned());
            Box::new(PodmanSpec {
                name: egress,
                role: seat.role.clone(),
                args,
                cmd,
                health: self.health(&Seat { manifest: Value::Null, ..seat.clone() }),
                prep: Prep { mkdirs: vec![], ..prep.clone() },
                live: false,
                code: code.clone(),
                companion: None,
                boxed: false,
            })
        });

        let mut args: Vec<String> = [format!("--name={}", seat.name), format!("--hostname={}", seat.name), format!("--network={net}")].into();
        args.extend(hard.map(String::from));
        args.extend(["--pids-limit=256", "--memory=512m"].map(String::from));
        if let Some(companion) = &companion {
            let proxy = format!("http://{}:8888", companion.name);
            for key in ["HTTP_PROXY", "HTTPS_PROXY", "http_proxy", "https_proxy"] {
                args.extend(["--env".into(), format!("{key}={proxy}")]);
            }
            for key in ["NO_PROXY", "no_proxy"] {
                args.extend(["--env".into(), format!("{key}=127.0.0.1,localhost")]);
            }
        }
        if let Some(env) = get(&boxed, &["env"]).and_then(Value::as_object) {
            for (key, value) in env {
                args.extend(["--env".into(), format!("{key}={}", value.as_str().unwrap_or(""))]);
            }
        }
        args.extend(["--volume=claude-nix:/nix:ro".into(), entry]);
        args.extend(mounts.iter().map(|m| format!("--volume={}:{}:{}", m.0, m.1, m.2)));
        // the rootfs is read-only: podman needs a writable parent to make each secret's mountpoint
        let mut parents: Vec<String> = vec![];
        for secret in list("secrets") {
            let at = str_of(&secret, "at");
            let parent = std::path::Path::new(&at).parent().and_then(|d| d.to_str()).unwrap_or("").to_string();
            if !parents.contains(&parent) {
                parents.push(parent);
            }
        }
        args.extend(parents.iter().map(|d| format!("--tmpfs={d}")));
        for secret in list("secrets") {
            args.push(format!("--secret={},target={}", str_of(&secret, "name"), str_of(&secret, "at")));
        }
        let mut cmd: Vec<String> = ["sh".into(), format!("{BOX_ENTRY}/run")].into();
        cmd.extend([str_of(&boxed, "release"), str_of(&boxed, "program"), text(&boxed, &["log"]).unwrap_or("/tmp/box.log").to_string()]);
        cmd.extend(list("args").iter().map(|a| a.as_str().unwrap_or("").to_string()));
        PodmanSpec {
            name: seat.name.clone(),
            role: seat.role.clone(),
            args,
            cmd,
            health: self.health(seat),
            prep,
            live: false,
            code,
            companion,
            boxed: true,
        }
    }

    /// The plan of one container, by its role key (`editor` is Neomoon's).
    pub fn plan(
        &self,
        key: &str,
    ) -> Result<PodmanSpec> {
        // `<box>-egress` is a box's proxy container
        let base = key.strip_suffix("-egress").unwrap_or(key);
        let containers = self.containers();
        let Some(seat) = containers.iter().find(|s| s.role == base) else {
            let keys: Vec<&str> = containers.iter().map(|s| s.role.as_str()).collect();
            return Err(anyhow!("unknown role '{key}'; one of: {}", keys.join(", ")));
        };
        if seat.boxed {
            let mut spec = self.box_plan(seat);
            if base == key {
                return Ok(spec);
            }
            return spec
                .companion
                .take()
                .map(|companion| *companion)
                .ok_or_else(|| anyhow!("{base} has no egress container"));
        }
        let seats = self.seats();
        let code = self.code(&seat.manifest);
        let shape = if seat.cockpit {
            self.cockpit_shape(seat, &seats)?
        } else {
            self.role_shape(seat, &seats)?
        };
        let home = &self.home;
        let state = &seat.state;
        let notify = match (&self.runtime, self.dbus && seat.notify) {
            (Some(runtime), true) => Some(join(runtime, "homun-bus")),
            _ => None,
        };
        let wayland = seat
            .wayland
            .then(|| join(&self.runtime_dir(), "claude-wayland.d"));

        let mut dirs = vec![];
        let mut files = vec![];
        if shape.own_claude {
            dirs.push((join(state, "claude"), join(home, ".claude")));
            files.push((join(state, "claude.json"), join(home, ".claude.json")));
        }
        if shape.gh {
            dirs.push((join(state, "gh"), join(home, ".config/gh")));
        }
        dirs.push((join(state, "git"), join(home, ".config/git")));
        dirs.push((join(state, "scratch"), SCRATCH.into()));

        let mut mounts = vec![Mount::new(self.root(), self.root(), "rw")];
        // Claude's state first (its files after its directory), as run.nu lists them
        let mut own: Vec<Mount> = vec![];
        let mut dir_iter = dirs.iter();
        if shape.own_claude {
            let (src, dst) = dir_iter.next().expect("own claude dir");
            own.push(Mount::new(src, dst, "rw"));
            for (src, dst) in &files {
                own.push(Mount::new(src, dst, "rw"));
            }
        }
        own.extend(dir_iter.map(|(src, dst)| Mount::new(src, dst, "rw")));
        mounts.extend(own);

        if self.has(&join(&self.checkout, "container/entrypoint.sh")) {
            mounts.push(Mount::new(&code.src, "/opt/homun", "ro"));
            mounts.push(Mount::new(
                join(&self.checkout, "container"),
                "/opt/homun-pin",
                "ro",
            ));
            mounts.push(Mount::new(&self.checkout, "/opt/homun-launcher", "ro"));
        }
        let agent = join(&self.config(), "agent.json");
        if self.has(&agent) {
            mounts.push(Mount::new(agent, "/run/claude-agent.json", "ro"));
        }
        if self.has(&self.hostcfg_file) {
            mounts.push(Mount::new(
                &self.hostcfg_file,
                "/run/claude-config.json",
                "ro",
            ));
        }
        // One file at a time, resolved (run.nu): home-manager's links point into the host's store
        for (src, name) in &self.role_files {
            mounts.push(Mount::new(src, &format!("{ROLES_MOUNT}/{name}"), "ro"));
        }
        if let Some(localtime) = &self.localtime {
            mounts.push(Mount::new(localtime, LOCALTIME, "ro"));
        }
        // The host terminal's mirror (core/neomoon-term), read only, for the manager and Neomoon
        let mirror = (seat.role == PRIMARY || seat.role == "editor")
            .then(|| join(home, ".local/state/neomoon-term/mirror"));
        if let Some(mirror) = &mirror {
            mounts.push(Mount::new(mirror, mirror, "ro"));
        }
        // askd's socket directory and its verdicts (crate::askd), both read only, for the
        // container whose permission hook asks it; the second mount point is inside the first
        let ask = (seat.role == PRIMARY).then(|| {
            (join(&self.runtime_dir(), "neomoon-ask"), join(home, ".local/state/neomoon/ask"))
        });
        if let Some((socket, verdicts)) = &ask {
            mounts.push(Mount::new(socket, "/run/neomoon", "ro"));
            mounts.push(Mount::new(verdicts, "/run/neomoon/ask", "ro"));
        }
        if let Some(socket) = &notify {
            mounts.push(Mount::new(socket, "/run/homun-bus", "rw"));
        }
        if let Some(socket) = &wayland {
            // Read-only: clients connect through it, none can replace the socket
            mounts.push(Mount::new(socket, "/run/claude-wayland.d", "ro"));
        }
        mounts.extend(shape.extra);

        let mut args = vec![
            format!("--name={}", seat.name),
            format!("--hostname={}", seat.name),
            format!("--workdir={}", shape.workdir),
        ];
        for env in [
            "PS1=\x1b[1;35m\\h\x1b[0m$ ".to_string(),
            "ENABLE_LSP_TOOL=1".into(),
        ] {
            args.extend(["--env".into(), env]);
        }
        // The host config's edge.domain, as run.nu passes it (start.sh checks it is a host name)
        if let Some(domain) = text(&self.hostcfg, &["edge", "domain"]) {
            args.extend(["--env".into(), format!("NEOMOON_EDGE_DOMAIN={domain}")]);
        }
        for env in [
            "COLORTERM=truecolor".to_string(),
            format!("HOME={home}"),
            format!("NEOMOON_CODE={}", if code.live { "live" } else { "pin" }),
            format!("HOMUN_CODE={}", if code.live { "live" } else { "pin" }),
        ] {
            args.extend(["--env".into(), env]);
        }
        args.extend(shape.env);
        if let Some(zone) = self.timezone() {
            args.extend(["--env".into(), format!("TZ={zone}")]);
        }
        if notify.is_some() {
            args.extend([
                "--env".into(),
                "DBUS_SESSION_BUS_ADDRESS=unix:path=/run/homun-bus/bus".into(),
            ]);
        }
        args.extend(
            mounts
                .iter()
                .map(|m| format!("--volume={}:{}:{}", m.src, m.dst, m.mode)),
        );
        args.extend(shape.volumes);
        if self.gpu() {
            args.extend(["--device", "/dev/dri"].map(String::from));
            if std::path::Path::new("/dev/udmabuf").exists() {
                args.extend(["--device", "/dev/udmabuf"].map(String::from));
            }
            args.extend(["--group-add", "keep-groups"].map(String::from));
            args.push(format!(
                "--security-opt=seccomp={}",
                join(&self.checkout, "seccomp.json")
            ));
        }
        if self.kvm() {
            args.extend(["--device", "/dev/kvm"].map(String::from));
            if !self.gpu() {
                args.extend(["--group-add", "keep-groups"].map(String::from));
            }
        }
        args.push("--security-opt=unmask=/proc/*".into());
        let cpuset = self.cpuset();
        if flag(&seat.manifest, &["access", "cpuset"]) && !cpuset.is_empty() {
            args.push(format!("--cpuset-cpus={cpuset}"));
        }

        let mut mkdirs = shape.mkdirs;
        mkdirs.extend(dirs.into_iter().map(|(src, _)| src));
        mkdirs.extend(mirror);
        if let Some((socket, verdicts)) = ask {
            mkdirs.extend([verdicts, join(&socket, "ask")]);
        }
        let mut touches: Vec<String> = files.into_iter().map(|(src, _)| src).collect();
        touches.push(join(state, "git/config"));

        Ok(PodmanSpec {
            name: seat.name.clone(),
            role: seat.role.clone(),
            args,
            cmd: if seat.cockpit {
                vec!["sh".into(), "/opt/homun/emacs-container.sh".into()]
            } else {
                vec![]
            },
            health: self.health(seat),
            prep: Prep {
                mkdirs,
                touches,
                seed: shape.seed,
                networks: vec![],
            },
            live: flag(&seat.manifest, &["access", "live_mounts"]),
            code,
            companion: None,
            boxed: false,
        })
    }
}

impl PodmanSpec {
    /// The `claude.plan` label: the first 16 hex digits of the SHA-256 of `args` as compact JSON.
    pub fn hash(&self) -> String {
        let json = serde_json::to_string(&self.args).expect("strings serialize");
        let digest = Sha256::digest(json.as_bytes());
        digest.iter().take(8).map(|b| format!("{b:02x}")).collect()
    }
}

fn env(key: &str) -> Option<String> {
    std::env::var_os(key).map(|value| value.to_string_lossy().into_owned())
}

fn read_json(path: &Path) -> Result<Value> {
    Ok(serde_json::from_str(&std::fs::read_to_string(path)?)?)
}

impl Facts {
    /// The facts of this host, from the environment and the files `run.nu` reads; `checkout` is
    /// the Neomoon checkout (its roles/roles.toml and container/).
    pub fn gather(checkout: &Path) -> Result<Facts> {
        use std::os::unix::fs::MetadataExt;

        let home = env("HOME").ok_or_else(|| anyhow!("HOME is not set"))?;
        let checkout = std::path::absolute(checkout)?
            .to_string_lossy()
            .into_owned();
        let config_home = env("XDG_CONFIG_HOME").unwrap_or_else(|| join(&home, ".config"));
        let hostcfg_file = env("NEOMOON_CONFIG").or_else(|| env("HOMUN_CONFIG"))
            .unwrap_or_else(|| join(&home, ".config/claude/config.json"));
        let mut facts = Facts {
            home,
            checkout,
            config_home,
            runtime: env("XDG_RUNTIME_DIR"),
            uid: std::fs::metadata("/proc/self")?.uid(),
            // as run.nu's host-bus: a systemd unit has no address, the user bus socket is the default
            dbus: env("DBUS_SESSION_BUS_ADDRESS").is_some()
                || env("XDG_RUNTIME_DIR").is_some_and(|r| Path::new(&r).join("bus").exists()),
            hostcfg_file,
            ..Facts::default()
        };
        let hostcfg = Path::new(&facts.hostcfg_file);
        facts.hostcfg = if hostcfg.exists() {
            read_json(hostcfg)?
        } else {
            Value::Object(Map::new())
        };

        let homun_toml = env("NEOMOON_TOML").or_else(|| env("HOMUN_TOML")).unwrap_or_else(|| state_path(&join(&facts.home, ".config"), "homun.toml"));
        if let Ok(text) = std::fs::read_to_string(homun_toml) {
            facts.homun_toml = serde_json::to_value(toml::from_str::<toml::Value>(&text)?)?;
        }

        let toml = std::fs::read_to_string(join(&facts.checkout, "roles/roles.toml"))?;
        let shipped: Map<String, Value> = toml::from_str(&toml)?;
        let mut ordered: Vec<(&String, &Value)> = shipped.iter().collect();
        let order = |m: &Value| m.get("order").and_then(Value::as_i64).unwrap_or(1000);
        ordered.sort_by(|a, b| order(a.1).cmp(&order(b.1)).then(a.0.cmp(b.0)));
        let mut roles = Value::Object(
            ordered
                .into_iter()
                .map(|(k, v)| (k.clone(), v.clone()))
                .collect(),
        );
        facts.shipped = shipped.keys().cloned().collect();
        let dir = PathBuf::from(facts.roles_dir());
        if dir.is_dir() {
            let mut files: Vec<PathBuf> = std::fs::read_dir(&dir)?
                .filter_map(|entry| entry.ok().map(|e| e.path()))
                .filter(|path| path.extension().is_some_and(|e| e == "json"))
                .collect();
            files.sort();
            let mut local = Map::new();
            for file in files {
                let Some(stem) = file.file_stem() else {
                    continue;
                };
                if let (Ok(real), Some(name)) = (std::fs::canonicalize(&file), file.file_name()) {
                    facts.role_files.push((real.to_string_lossy().into_owned(), name.to_string_lossy().into_owned()));
                }
                local.insert(stem.to_string_lossy().into_owned(), read_json(&file)?);
            }
            merge(&mut roles, Value::Object(local));
        }
        let Value::Object(roles) = roles else {
            unreachable!()
        };
        facts.roles = roles;

        facts.localtime = std::fs::canonicalize(LOCALTIME)
            .ok()
            .map(|p| p.to_string_lossy().into_owned());
        facts.cpuset_file = std::fs::read_to_string(join(&facts.config(), "cpuset")).ok();

        facts.live = read_json(Path::new(&facts.live_state_file())).unwrap_or(Value::Null);
        facts.pin_rev = read_json(&PathBuf::from(state_path(&facts.config_home, "pin")))
            .ok()
            .and_then(|pin| {
                let rev = text(&pin, &["rev"])?;
                let valid = rev.len() == 40 && rev.bytes().all(|b| matches!(b, b'0'..=b'9' | b'a'..=b'f'));
                (valid && text(&pin, &["url"]).is_some_and(|url| !url.is_empty())).then(|| rev.to_string())
            })
            .unwrap_or_default();

        let mut probe = vec![
            join(&facts.live_dir(), "container/entrypoint.sh"),
            join(&facts.checkout, "container/entrypoint.sh"),
            join(&facts.config(), "agent.json"),
            facts.hostcfg_file.clone(),
            facts.roles_dir(),
        ];
        probe.extend(facts.editor_config());
        for seat in facts.seats() {
            probe.push(join(&seat.state, "claude"));
        }
        for key in facts.roles.keys() {
            probe.push(join(&facts.config(), key));
        }
        facts.present = probe
            .into_iter()
            .filter(|p| Path::new(p).exists())
            .collect();
        Ok(facts)
    }
}

/// The host's upstream nameservers (run.nu `upstream-dns`): /etc/resolv.conf's, or
/// systemd-resolved's upstream list when that names only its loopback stub; else pasta's
/// forwarder of rootless podman, 169.254.1.1.
fn upstream_dns() -> Vec<String> {
    let mut out: Vec<String> = vec![];
    for file in ["/etc/resolv.conf", "/run/systemd/resolve/resolv.conf"] {
        for line in std::fs::read_to_string(file).unwrap_or_default().lines() {
            let mut words = line.split_whitespace();
            if words.next() != Some("nameserver") {
                continue;
            }
            let Some(ip) = words.next() else { continue };
            if ip.starts_with("127.") || ip == "::1" || out.iter().any(|o| o == ip) {
                continue;
            }
            out.push(ip.to_string());
        }
    }
    if out.is_empty() {
        out.push("169.254.1.1".into());
    }
    out
}
