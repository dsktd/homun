use ns.nu
use homuncfg.nu
use hostcfg.nu

export const MODES = [ro rw]

export def --env add [container: string, path: path, mode: string, until: any = null] {
    let path = normalize $path

    if not ($path | path exists) {
        error make {msg: $"($path) does not exist"}
    }

    refuse-declared $path
    let entries = load
    let saved = $path in $entries.path
    let entry = {path: $path, mode: $mode} | merge (if $until == null { {} } else { {until: $until} })

    let pid = live-pid $container
    let live = $pid != null and $path in (ns mounted $container)

    if $live and not $saved {
        error make {msg: $"($path) is a container mount not managed by homun.toml"}
    }

    save-entries ($entries | where path != $path | append $entry)

    if $pid != null {
        if $live { ns invoke unmount ($pid | into string) $path }
        mount-entry $pid $entry
    }
}

export def --env remove [container: string, path: path] {
    let path = normalize $path
    refuse-declared $path
    let entries = load

    if $path not-in $entries.path {
        error make {msg: $"($path) is not in homun.toml"}
    }

    let pid = live-pid $container

    if $pid != null and $path in (ns mounted $container) {
        ns invoke unmount ($pid | into string) $path
    }

    save-entries ($entries | where path != $path)
}

export def list [container: string]: nothing -> table {
    let live = ns mounted $container

    let now = date now | format date "%s" | into int
    every
    | each {|entry| {path: $entry.path, mode: $entry.mode, live: ($entry.path in $live), left: (if ($entry.nix? | default false) { "(nix)" } else { left $entry $now })} }
}

# An expiry from the words after the mode: `for <7d|12h|30m|2w>`, `until <date>`, `forever` or none
# (8 hours). Returns epoch seconds or "forever".
export def parse-expiry [words: list<string>, now: int]: nothing -> any {
    match $words {
        [] => ($now + 8 * 3600)
        [forever] => "forever"
        [for $d] => {
            let m = $d | parse --regex '^(\d+)([smhdw])$' | get -o 0
            if $m == null { error make {msg: $"expiry for needs a duration like 30m, 12h, 7d or 2w, not '($d)'"} }
            $now + ($m.capture0 | into int) * ({s: 1, m: 60, h: 3600, d: 86400, w: 604800} | get $m.capture1)
        }
        [until $date] => {
            let at = try { $date | into datetime | format date "%s" | into int } catch { error make {msg: $"expiry until needs a date like 2026-12-31, not '($date)'"} }
            if $at <= $now { error make {msg: $"expiry until ($date) is already past"} }
            $at
        }
        _ => { error make {msg: "expiry is one of: for <duration>, until <date>, forever"} }
    }
}

# Time left of an entry: "" for one saved before expiries existed (it ends with the container), "forever", or "6d 23h"
export def left [entry: record, now: int]: nothing -> string {
    match ($entry.until? | default null) {
        null => ""
        "forever" => "forever"
        $at => {
            let s = $at - $now
            if $s <= 0 { "expired" } else if $s >= 86400 { $"($s // 86400)d ($s mod 86400 // 3600)h" } else if $s >= 3600 { $"($s // 3600)h ($s mod 3600 // 60)m" } else { $"($s // 60 + 1)m" }
        }
    }
}

# The entries that survive a recreate: those with an expiry still ahead (or forever); the
# rest ended with the old container
export def keep [entries: list, now: int]: nothing -> list {
    $entries | where {|e| let u = $e.until? | default null; $u == "forever" or (($u | describe) == int and $u > $now) }
}

# A new container has none of the saved mounts mounted: drop the ones without an expiry and the expired
export def reset [] {
    save-entries (keep (load) (date now | format date "%s" | into int))
}

export def --env apply [container: string] {
    let pid = ns pid $container
    let live = ns mounted $container

    every
    | where path not-in $live
    | each {|entry|
        # One stale entry (e.g. a host path since deleted) must not abort the start.
        try { mount-entry $pid $entry } catch {|e| print -e $"mounts: skipping ($entry.path) for now, the host service tries again: ($e.msg)" }
    }
    | ignore
}

# The mounts that should be live and are not are mounted again (the host service, every supervise
# tick): one the start skipped because its host path was not there yet (a host unit recreating it),
# or one a `podman start` of the container lost. Expired entries are left alone. Returns
# "<path>: <what happened>" for each one tried.
export def --env heal [container: string]: nothing -> list<string> {
    let pid = try { ns pid $container } catch { return [] }
    let live = ns mounted $container
    let now = date now | format date "%s" | into int
    every
    | where {|e| $e.path not-in $live and (left $e $now) != "expired" }
    | each {|entry|
        try { mount-entry $pid $entry; $"($entry.path): mounted" } catch {|e| $"($entry.path): ($e.msg | str trim)" }
    }
}

# Fail before a restart stops the old container, not after: the file must parse and
# every saved mode be valid. A saved path that is gone is not an error; apply skips it.
export def check [] {
    for entry in (every) {
        if ($entry.mode? | default "") not-in $MODES {
            error make {msg: $"entry ($entry | to nuon) has an invalid mode; fix it with `neom mount del`, or in the Nix config if it is declared there"}
        }
    }
}

def load []: nothing -> list { homuncfg read mount [] }

# The mounts the host config declares (the Nix module's option `mounts`): permanent, marked `nix`
def declared []: nothing -> list {
    hostcfg value mounts [] | each {|m| {path: (normalize $m.path), mode: ($m.mode? | default ro), nix: true} }
}

# The declared mounts, then the saved ones; a declared path wins over a saved one
# (not `all`: that would shadow the builtin for the modules loaded after this one)
def every []: nothing -> list {
    let declared = declared
    $declared | append (load | where path not-in $declared.path)
}

def refuse-declared [path: string] {
    if $path in (declared).path {
        error make {msg: $"($path) is declared in the Nix config \(option mounts\): remove it there and switch"}
    }
}

def save-entries [entries: list] { homuncfg write mount $entries }

def live-pid [container: string]: nothing -> any {
    try { ns pid $container } catch { null }
}

def normalize [path: path]: nothing -> string {
    $path | path expand --no-symlink
}

def --env mount-entry [pid: int, entry: record] {
    let flags = if $entry.mode == "ro" { [--ro] } else { [] }
    ns invoke mount ($pid | into string) $entry.path $entry.path ...$flags
}
