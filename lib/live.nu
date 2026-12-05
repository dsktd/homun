# Live code: the containers' /opt/homun can follow the main of the launcher's source checkout
# instead of the pinned checkout (design: live-homun). The host keeps a detached worktree of that
# main, ~/.local/share/neomoon/live, that only the host service writes, and its state in
# ~/.local/state/neomoon/live.json:
#   {state: on|off|held|broken, rev, prev, cand, why, at}
# off (the default) mounts the pinned copy. on follows main: a new main is first checked by
# bin/homun-gate, then the worktree is advanced to it. held: the last candidate failed its gates
# (why says how; cand is that candidate, not gated again until main moves), the last good rev stays mounted. broken: no usable rev at all, the pin is mounted.
# A path that does not exist is never mounted: `code` falls back to the pin.

use env2.nu
use pin.nu

const ROOT = path self | path dirname | path dirname
const GATE_S = 120
const LOCK_STALE_S = 600

export def state-file []: nothing -> path {
    env2 state-path ($env.XDG_STATE_HOME? | default ($env.HOME | path join .local state)) live.json
}

export def dir []: nothing -> path {
    env2 state-path ($env.XDG_DATA_HOME? | default ($env.HOME | path join .local share)) live
}

# The checkout whose main goes live
export def origin []: nothing -> path {
    env2 NEOMOON_LIVE_SRC HOMUN_LIVE_SRC ($env.HOME | path join claude _tools homun)
}

# homun-land touches this to have the host service sync at once
export def request-file []: nothing -> path { env2 state-path ($env.HOME | path join claude .services) live-request }

export def read []: nothing -> record {
    let row = try { open --raw (state-file) | from json } catch { {} }
    let s = $row.state? | default off
    {
        state: (if $s in [on off held broken] { $s } else { "off" })
        rev: ($row.rev? | default "" | into string)
        prev: ($row.prev? | default "" | into string)
        cand: ($row.cand? | default "" | into string)
        why: ($row.why? | default "" | into string)
        at: ($row.at? | default 0)
    }
}

def write [row: record] {
    let file = state-file
    mkdir ($file | path dirname)
    let tmp = $"($file).tmp"
    $row | to json | save -f $tmp
    mv -f $tmp $file
    # The containers read it (their services record the rev, the doctor shows it)
    let seen = $env.HOME | path join claude .services host
    if ($seen | path exists) { $row | to json | save -f ($seen | path join live.json) }
}

# Run the closure with the one lock on live.json, so the host service's sync and `homun live` never
# write it at once. A lock older than LOCK_STALE_S is a crashed holder's and is taken over.
export def locked [body: closure]: nothing -> any {
    let lock = $"(state-file).lock"
    mkdir ($lock | path dirname)
    mut got = false
    for _ in 1..($LOCK_STALE_S + 30) {
        if (do { ^mkdir $lock } | complete).exit_code == 0 { $got = true; break }
        let age = try { ((date now) - (ls -D $lock | get 0.modified) | into int) // 1_000_000_000 } catch { 0 }
        if $age > $LOCK_STALE_S { rm -rf $lock } else { sleep 1sec }
    }
    if not $got { error make {msg: "live.json is locked by another change"} }
    let r = try { {ok: (do $body)} } catch {|err| {err: $err.msg} }
    rm -rf $lock
    if $r.err? != null { error make {msg: $r.err} }
    $r.ok
}

def git [dir: path, args: list<string>]: nothing -> record { ^git -C $dir ...$args | complete }

# The worktree holds a launcher tree the containers can run
export def usable []: nothing -> bool {
    (read).state in [on held] and (dir | path join container entrypoint.sh | path exists)
}

# What /opt/homun is mounted from: {src, rev, live}. `pinned` is a role that opts out
export def code [checkout: path, pinned: bool]: nothing -> record {
    if not $pinned and (usable) {
        {src: (dir | path join container), rev: (read).rev, live: true}
    } else {
        {src: ($checkout | path join container), rev: ((pin read | get -o rev) | default ""), live: false}
    }
}

def short [rev: string]: nothing -> string { $rev | str substring 0..7 }

# Run the gates on the container code and bin/ of <rev> of the source, without touching the worktree
def gates [rev: string]: nothing -> string {
    let tmp = (^mktemp -d | str trim)
    let out = do {
        let a = (^timeout $GATE_S git -C (origin) archive $rev container bin lib | ^tar -x -C $tmp | complete)
        if $a.exit_code != 0 { return $"cannot read ($rev): ($a.stderr | str trim)" }
        let g = ^timeout $GATE_S python3 ($ROOT | path join bin homun-gate) $tmp | complete
        if $g.exit_code == 124 { return $"gates timed out after ($GATE_S) s" }
        if $g.exit_code == 0 { "" } else { $g.stdout | str trim | lines | first 3 | str join "; " }
    }
    rm -rf $tmp
    $out
}

# Write the worktree's entry in the source again, at <base>, the commit its files are at. The
# entry is lost to a `git worktree prune` run where the worktree's path does not exist (in a
# container). In place, never a fresh worktree renamed over it: the containers bind-mount the
# directory, and a mount stays on the directory that was renamed away.
def register [d: path, base: string]: nothing -> string {
    let entry = try { open --raw ($d | path join .git) | parse "gitdir: {p}" | get 0.p | str trim } catch { "" }
    let common = git (origin) [rev-parse --path-format=absolute --git-common-dir]
    if $common.exit_code != 0 { return ($common.stderr | str trim) }
    if $entry == "" or ($entry | path dirname) != ($common.stdout | str trim | path join worktrees) {
        return $"($d) is not a worktree of (origin)"
    }
    mkdir $entry
    $"($d | path join .git)\n" | save -f ($entry | path join gitdir)
    "../..\n" | save -f ($entry | path join commondir)
    $"($base)\n" | save -f ($entry | path join HEAD)
    # The index went with the entry: read it from <base>, the files stay as they are
    let r = git $d [reset --quiet]
    if $r.exit_code == 0 { "" } else { $r.stderr | str trim }
}

def advance [rev: string]: nothing -> string {
    let d = dir
    let r = if ($d | path join .git | path exists) {
        if (git $d [rev-parse --git-dir]).exit_code != 0 {
            let base = (read).rev
            let why = register $d (if $base == "" { $rev } else { $base })
            if $why != "" { return $"cannot register the worktree again: ($why)" }
        }
        git $d [checkout --quiet --detach $rev]
    } else {
        mkdir ($d | path dirname)
        git (origin) [worktree add --quiet --detach $d $rev]
    }
    if $r.exit_code != 0 { return ($r.stderr | str trim) }
    # A locked worktree is skipped by a prune that cannot see its path. Already locked is fine
    git (origin) [worktree lock --reason "homun live code" $d] | ignore
    ""
}

# One pass of the live sync, run by the host service: read main, gate it, advance. Returns the
# state it left. Does nothing while live is off.
export def sync []: nothing -> record { locked { sync-locked } }

# True while the editor container's health check is still "starting": an advance then replaces
# files under an Emacs that is loading them
def editor-starting []: nothing -> bool {
    let name = $env.CLAUDE_CONTAINER? | default claude-emacs
    let r = ^podman inspect --format '{{.State.Health.Status}}' $name | complete
    $r.exit_code == 0 and ($r.stdout | str trim) == starting
}

def sync-locked []: nothing -> record {
    let cur = read
    if $cur.state == off { return $cur }
    if (editor-starting) { return $cur }
    let now = (date now | format date "%s" | into int)
    let head = git (origin) [rev-parse --verify --quiet main^{commit}]
    let bad = {|why rev|
        let next = $cur | merge {state: (if (usable) { "held" } else { "broken" }), cand: $rev, why: $why, at: $now}
        if ($next.state != $cur.state or $next.why != $cur.why or $next.cand != $cur.cand) { write $next }
        $next
    }
    if $head.exit_code != 0 { return (do $bad $"no main in (origin)" "") }
    let rev = $head.stdout | str trim
    if $rev == $cur.rev and (usable) and $cur.state == on { return $cur }
    # A candidate that failed is not gated again until main moves on from it
    if $cur.cand == $rev and $cur.state in [held broken] { return $cur }
    let why = gates $rev
    if $why != "" { return (do $bad $"gates failed for (short $rev): ($why)" $rev) }
    let why = advance $rev
    if $why != "" { return (do $bad $"cannot advance to (short $rev): ($why)" $rev) }
    let next = {state: on, rev: $rev, prev: (if $cur.rev == $rev { $cur.prev } else { $cur.rev }), cand: "", why: "", at: $now}
    write $next
    $next
}

# Turn live on or off. Off removes nothing: the worktree stays for the next on.
export def set [on: bool] {
    locked {
        let cur = read
        let now = (date now | format date "%s" | into int)
        write ($cur | merge {state: (if $on { "on" } else { "off" }), cand: "", why: "", at: $now})
    }
}

# Move the worktree to <rev> of the source (a rollback, no recreate)
export def to [rev: string]: nothing -> record { locked { to-locked $rev } }

def to-locked [rev: string]: nothing -> record {
    let cur = read
    if $cur.state == off { error make {msg: "live is off: neom live on first"} }
    let c = git (origin) [rev-parse --verify --quiet $"($rev)^{commit}"]
    if $c.exit_code != 0 { error make {msg: $"no commit ($rev) in (origin)"} }
    let full = $c.stdout | str trim
    let why = advance $full
    if $why != "" { error make {msg: $"cannot move to ($rev): ($why)"} }
    let next = {state: on, rev: $full, prev: $cur.rev, cand: "", why: "moved by hand", at: (date now | format date "%s" | into int)}
    write $next
    $next
}

# The commits between the pin and what is live, newest first
export def ahead []: nothing -> list<string> {
    let cur = read
    let pinned = pin read | get -o rev
    if $cur.rev == "" or $pinned == null { return [] }
    let r = git (origin) [log --oneline $"($pinned)..($cur.rev)"]
    if $r.exit_code == 0 { $r.stdout | lines } else { [] }
}

# The one request the phone or the desktop may file for live code: args {action: on|off} or
# {action: to, rev: <40 hex>}. Anything else is an error that says so; nothing else reaches `set` or `to`.
export def parse-request [args: any]: nothing -> record {
    if ($args | describe -d | get type) != record { error make {msg: "args is not an object"} }
    let extra = $args | columns | where {|c| $c not-in [action rev] }
    if ($extra | is-not-empty) { error make {msg: $"unknown argument ($extra | first)"} }
    let action = $args | get -o action
    let rev = $args | get -o rev
    match $action {
        "on" | "off" => {
            if $rev != null { error make {msg: $"($action) takes no rev"} }
            {action: $action, rev: ""}
        }
        "to" => {
            if ($rev | describe) != string or not ($rev =~ '^[0-9a-f]{40}$') { error make {msg: "to takes a full 40-hex rev"} }
            {action: "to", rev: $rev}
        }
        _ => { error make {msg: "the action is on, off or to <rev>"} }
    }
}
