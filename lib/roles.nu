# Roles. Shipped ones are a table each in roles/roles.toml in the checkout: the fields of the
# registry container/roles.json (built from them by bin/claude-roles build, for the readers inside
# the containers) plus `order` (their place in lists) and what the launcher builds a role's
# container from:
#   seat     {kind: container|box|pane|none, in, name, state}: where the role lives. A container's
#            `name` (default homun-<key>) and `state`, the directory of its Claude state under the
#            state root (default <key>; "" is the root itself). A `pane` is a session started in
#            the container of the role `in` names (container/start.sh with CLAUDE_ROLE=<key>).
#            A `box` seat is a container that runs one program and nothing of Neomoon's (see `box`).
#   session  how the session is launched (container/start.sh, through container/role-manifest.sh):
#            workdir (default @root), seed ({src, dst}: a file of the checkout copied to `dst`
#            once, when nothing is there yet), mode (`terminal`, the default, or `headless`;
#            `homun role mode <key>` flips it live over this value), name (the session's plate,
#            default the key), model, settings (a settings file under container/, its @HOME@
#            filled in), identity (`agent`: the agent identity's text; else the role's own),
#            first_prompt (what a start says first; default: wait for the user), relay (run under
#            compact-relay), rotate (honour the session-rotate marker), recycle (false: an ended
#            idle session is not started fresh), boot_record (record each start and its timing
#            under .services/<key>), impl (`homund`, the default: `homund session` runs the
#            broker, the compact relay, the rotation and the recycle, and serves the shim socket
#            the remotes list and read; `scripts`: the old scripts, no shim socket), shim_input (true: clients of the role's shim socket may say, interrupt,
#            approve and deny; false by default, so the socket only shows state).
#   access   what the container reaches beyond ~/claude and its own state, all off by default:
#            gh (its own gh state), notify (the desktop notification socket), wayland (the host's
#            Wayland socket), cpuset (pinned to the host config's cpuset), secrets (ro|rw: the
#            user's secret inbox), volumes ([{name, at}] named volumes), read_state_of (other
#            roles' Claude state, read-only with the credentials hidden: a key mounts it at
#            /mnt/<key>-claude, {role, at: "@host"} at its host path), live_mounts (target of
#            `homun mount` and `homun port`), update (its exit 75 asks for a recreate; it takes
#            the request from inside and is told of a failed update), services (its container
#            runs the service supervisor).
#   code     "pin": the container runs the pinned checkout's container/ even while live code is on
#            (lib/live.nu); unset follows live. The mechanic is pinned.
#   wake     how the session is woken: channel ({plugin: a channel plugin of container/channels,
#            state: the directory of its token, when: a file that must exist, env: {KEY: value}
#            exported for it, first_prompt: the first prompt once it is installed}) and watch
#            ([{kind: "script", cmd: a script under container/, log, needs: "channel"}], started
#            with the session and ended with it).
#   box      what a `box` seat is built from; it gets none of the base (no ~/claude, Claude state, bus
#            or host config): mounts ([{src, at, mode}], ro by default), secrets ([{name, at}], podman
#            secrets), env ({KEY: value}), release (a link, inside the box, to a Nix build) with program
#            (run as <release>/bin/<program>) and args, log (where the entry logs, default /tmp/box.log),
#            egress (host patterns the box may reach through its proxy container <name>-egress; none: no
#            way out) and host_ports (ports of the box that reach the host's, the only `from host` relays
#            it gets) and chat (the host path of a JSON-lines control socket that answers `chat`: the
#            role then has a chat view and compose route in Neomoon, container/emacs/neomoon-box-chat.el).
#            Its network is the internal `neomoon-box-<key>`. container/box/run follows the
#            release link and restarts the program.
#   health   the shell command of the container's health check, none by default.
#   restart  "none" for no restart policy; by default podman restarts it on failure.
#   primary  true on exactly one shipped role, the one PRIMARY names (`claude-roles build` checks
#            it); a host-local file cannot set it otherwise (`load` refuses it).
# Paths in them start with @root (~/claude), @home or @state (the role's own state directory).
# Host-local roles: one <key>.json per role in ${XDG_CONFIG_HOME:-~/.config}/homun/roles/, never in
# the repo. A file whose key is a shipped role overrides that role's fields (name,
# pronouns, emoji, colour, identity, model, ...); any other key is a new role with the same fields.
# `"container": true` gives a new role its own container (short for `seat: {kind: container}`),
# started like the mechanic's (`homun role start <key>`) and with every `container restart`. The
# files are mounted read-only at /run/homun-roles, one at a time with links resolved (home-manager
# links them into the host store, which a container has not).

use env2.nu
use hostcfg.nu

export const MOUNT = "/run/homun-roles"

const SHIPPED = path self | path dirname | path dirname | path join roles roles.toml

# The shipped roles: {key: <its manifest>}, in the manifests' `order`
export def shipped []: nothing -> record {
    let all = open $SHIPPED
    $all | columns | each {|k| {key: $k, order: ($all | get $k | get order? | default 1000)} } | sort-by order key
    | reduce -f {} {|r, acc| $acc | insert $r.key ($all | get $r.key) }
}

# Every role: the shipped manifests with the host's files laid over them, field by field (a record
# merges, a list or any other value replaces)
# Only roles/roles.toml names the primary (`primary = true`, exactly one): a host file that sets
# `primary` otherwise is refused with an error naming it.
export def load []: nothing -> record {
    let base = shipped
    let loc = local
    for k in ($loc | columns) {
        let f = $loc | get $k
        if ($f | describe | str starts-with record) and ("primary" in ($f | columns)) {
            let want = $base | get -o $k | get -o primary | default false
            if $f.primary != $want {
                error make {msg: $"(file $k): refused: only roles/roles.toml names the primary role \(exactly one, now ($base | transpose k v | where {|r| $r.v.primary? == true } | get k | str join ', ')\); remove `primary` from this file"}
            }
        }
    }
    let primaries = $base | transpose k v | where {|r| $r.v.primary? == true } | get k
    if ($primaries | length) != 1 {
        error make {msg: $"roles/roles.toml must name exactly one primary role, found ($primaries | length): ($primaries | str join ', ')"}
    }
    $base | merge deep --strategy overwrite $loc
}

export def dir []: nothing -> path {
    env2 state-path ($env.XDG_CONFIG_HOME? | default ($env.HOME | path join .config)) roles
}

export def file [key: string]: nothing -> path { dir | path join $"($key).json" }

# The roles directories that exist, the old name first so the new one wins per key
def sources []: nothing -> list<path> {
    let base = $env.XDG_CONFIG_HOME? | default ($env.HOME | path join .config)
    [homun neomoon] | each {|n| $base | path join $n roles } | where {|d| $d | path exists }
}

# Containers mount the one directory `dir` names and every reader inside looks only there (the
# Rust plan mirrors that), so when both name directories exist the host copies the
# old one's files the new one lacks into it, never overwriting. Called before a container starts.
export def fold []: nothing -> nothing {
    let srcs = sources
    if ($srcs | length) < 2 { return }
    let new = $srcs | last
    for f in (ls ($srcs | first) | where name =~ '\.json$') {
        let dst = $new | path join ($f.name | path basename)
        if not ($dst | path exists) { ^cp $f.name $dst }
    }
}

# The local roles: {key: <its file's record>}
export def local []: nothing -> record {
    sources
    | each {|d| ls $d | where name =~ '\.json$' } | flatten
    | reduce -f {} {|f, acc|
        $acc | upsert ($f.name | path parse | get stem) (open --raw $f.name | from json)
    }
}

# The role the session and Neomoon open on. Its container is the one a bare `homun` attaches
# to, it is always enabled, and it is what CLAUDE_ROLE means inside a container that is not told.
export const PRIMARY = "manager"

# The roles with a container of their own (kind container or box), in the manifests' order:
# [{role, kind, name, state (under the state root), manifest}]
export def seated []: nothing -> list<record> {
    load | transpose role manifest | each {|r|
        let seat = $r.manifest.seat? | default {}
        let kind = $seat.kind? | default (if ($r.manifest.container? | default false) { "container" } else { "none" })
        {role: $r.role, kind: $kind, name: ($seat.name? | default $"homun-($r.role)"), state: ($seat.state? | default $r.role), manifest: $r.manifest}
    } | where kind in [container box]
}

# The primary role's container: the one the port relays serve
export def primary-name []: nothing -> string {
    seated | where role == $PRIMARY | get -o 0.name | default claude-manager
}

# Left by `homun <role> enable` (host-only config, never mounted)
export def marker [key: string]: nothing -> path { $env.HOME | path join .config claude $key }

# Does this host run the role? The primary always; a host-local role by its file; a shipped one
# by its marker or the `roles` list of the host config
export def enabled [key: string]: nothing -> bool {
    $key == $PRIMARY or $key not-in (shipped | columns) or (marker $key | path exists) or ($key in (hostcfg value roles []))
}

# A new role's file: the fields of the registry, neutral placeholders
export def scaffold [key: string]: nothing -> record {
    {
        name: ($key | str capitalize), status: active, emoji: "🔹", colour: [128 128 128]
        job: "What this role does.", trigger: "When it runs or is woken.", model: "Sonnet, low effort."
        may: "What it may do.", never: "What it must not do.", reports: "Where its results go."
        identity: $"You are the ($key) role."
        container: false
    }
}
