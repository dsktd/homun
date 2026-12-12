# The launcher moves the host's state from the old product name to the new one by itself (rename
# step 8): at every launch (`up`) and host service start, while nothing that writes these paths
# runs, each <base>/homun (and ~/claude/.services/homun-*) under the bases ~/.config,
# ~/.local/share, ~/.local/state, ~/.cache (their XDG variables when set) and ~/claude/.services
# moves to its neomoon name, leaving a symlink at the old path. When both exist, the old one's
# entries are moved in one by one; what both have stays in <old>.left. Rename compat: this file
# names the old paths and units on purpose (exempt from bin/neomoon-rename-check).

use std/log

const OLD = "homun"
const NEW = "neomoon"
# The host units that write the state while they run
const UNITS = [neomoon-host.service neom-follow.service homun-host.service homun-follow.service]

def xdg [var: string, ...dflt: string]: nothing -> path {
    $env | get -o $var | default ($env.HOME | path join ...$dflt)
}

def kind [p: path]: nothing -> string {
    if (^test -L $p | complete).exit_code == 0 { "symlink" } else if ($p | path exists) { $p | path type } else { "missing" }
}

# The old paths still to move: <base>/homun and ~/claude/.services/homun-*, not yet a link
export def pairs []: nothing -> list<path> {
    let services = $env.HOME | path join claude .services
    [(xdg XDG_CONFIG_HOME .config) (xdg XDG_DATA_HOME .local share) (xdg XDG_STATE_HOME .local state) (xdg XDG_CACHE_HOME .cache) $services]
    | where {|b| $b | path exists }
    | each {|b| ls -a $b | get name | where {|p| let n = $p | path basename; $n == $OLD or ($b == $services and ($n starts-with $"($OLD)-")) } }
    | flatten | where {|p| (kind $p) != "symlink" }
}

# What stops a migration: active units and running containers, as their names
export def blockers []: nothing -> list<string> {
    let units = $UNITS | where {|u| try { (^systemctl --user is-active --quiet $u | complete).exit_code == 0 } catch { false } }
    let names = try { ^podman ps --format '{{.Names}}' | complete | get stdout | lines | where {|n| ($n starts-with "claude-") or ($n starts-with $"($OLD)-") } } catch { [] }
    [...$units ...$names]
}

# Move `old` into `new`; a directory both have is merged entry by entry
def merge [old: path, new: path] {
    if (kind $new) == "missing" { ^mv -T $old $new; return }
    if (kind $old) == "dir" and (kind $new) == "dir" {
        for p in (ls -a $old | get name) { merge $p ($new | path join ($p | path basename)) }
        if (ls -a $old | is-empty) { ^rmdir $old }
    }
}

# Migrate, unless a blocker other than the caller's own units (`own`) runs; then the next launch tries again
export def main [...own: string] {
    let olds = pairs
    if ($olds | is-empty) or (blockers | any {|b| $b not-in $own }) { return }
    for old in $olds {
        let new = $old | path dirname | path join ($old | path basename | str replace $OLD $NEW)
        try {
            merge $old $new
            if (kind $old) != "missing" { ^mv -T $old $"($old).left" }
            ^ln -s $new $old
            log info $"moved ($old) to ($new), with a link at the old path"
        } catch {|e| log warning $"moving ($old) to ($new): ($e.msg)" }
    }
}
