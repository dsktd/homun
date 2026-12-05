# `neom migrate [dry-run]`: move the host's state from the old product name to the new one
# (rename step 8). Each pair is <base>/homun* -> <base>/neomoon*, for the bases ~/.config,
# ~/.local/share, ~/.local/state, ~/.cache (their XDG variables when set) and ~/claude/.services. A move leaves a
# symlink at the old path, so anything still holding it keeps working; every reader tries the new
# path first anyway (`env2 state-path`). Rename compat: this file names the old paths and units on
# purpose (exempt from bin/neomoon-rename-check).
#
# Safe to run twice: an old path that is already a symlink is skipped; one that is missing while the
# new one exists (an interrupted run) gets its link. When both
# exist (a switch wrote the new one first), the old one's entries are moved in one by one; an entry
# both have is left in the old directory and named, and the old directory then stays a directory.
# Refuses while a unit or container that writes these paths runs, and names them.

const OLD = "homun"
const NEW = "neomoon"
# The host units that read or write the state: stop them first
const UNITS = [
    neomoon-host.service neomoon.service neom-follow.service neom-follow.timer
    homun-host.service homun.service homun-follow.service homun-follow.timer
]

def xdg [var: string, ...dflt: string]: nothing -> path {
    $env | get -o $var | default ($env.HOME | path join ...$dflt)
}

# The bases holding a product directory
export def bases []: nothing -> list<path> {
    [(xdg XDG_CONFIG_HOME .config) (xdg XDG_DATA_HOME .local share) (xdg XDG_STATE_HOME .local state) (xdg XDG_CACHE_HOME .cache) ($env.HOME | path join claude .services)]
}

# Every {old, new} pair present under the bases: <base>/homun and, under .services, <base>/homun*;
# also a lone <base>/neomoon (or .services/neomoon-<x>), so a missing link (an interrupted run) gets made
export def pairs []: nothing -> list<record> {
    let services = $env.HOME | path join claude .services
    bases | each {|b|
        if not ($b | path exists) { return [] }
        ls -a $b | get name | each {|p| $p | path basename }
        | where {|n| $n == $OLD or $n == $NEW or ($b == $services and (($n starts-with $OLD) or ($n starts-with $"($NEW)-"))) }
        | each {|n|
            let old = if $n starts-with $NEW { $OLD ++ ($n | str substring ($NEW | str length)..) } else { $n }
            {old: ($b | path join $old), new: ($b | path join ($old | str replace $OLD $NEW))}
        }
    } | flatten | uniq
}

def kind [p: path]: nothing -> string {
    if (^test -L $p | complete).exit_code == 0 { "symlink" } else if ($p | path exists) { $p | path type } else { "missing" }
}

# What stops a migration: active units and running containers, as their names
export def blockers []: nothing -> list<string> {
    let units = $UNITS | where {|u| try { (^systemctl --user is-active --quiet $u | complete).exit_code == 0 } catch { false } }
    let names = try { ^podman ps --format '{{.Names}}' | complete | get stdout | lines | where {|n| ($n starts-with "claude-") or ($n starts-with $"($OLD)-") } } catch { [] }
    [...$units ...$names]
}

# Move `old` into `new` (both may exist); the lines it did, `dry` only says them
def merge [old: path, new: path, dry: bool]: nothing -> list<string> {
    let ko = kind $old
    let kn = kind $new
    if $kn == "missing" {
        if not $dry { ^mv -T $old $new }
        return [$"moved ($old) -> ($new)"]
    }
    if $ko == "dir" and $kn == "dir" {
        let lines = ls -a $old | get name | each {|p| merge $p ($new | path join ($p | path basename)) $dry } | flatten
        if not $dry and (kind $old) == "dir" and (ls -a $old | is-empty) { ^rmdir $old }
        return $lines
    }
    [$"kept ($old): ($new) exists too"]
}

# Migrate one pair; the lines it did
def one [pair: record, dry: bool]: nothing -> list<string> {
    let ko = kind $pair.old
    if $ko == "symlink" { return [$"skipped ($pair.old): already a link"] }
    if $ko == "missing" {
        # the move happened but the link did not (an interrupted run): make it
        if (kind $pair.new) == "missing" { return [] }
        if not $dry { ^ln -s $pair.new $pair.old }
        return [$"linked ($pair.old) -> ($pair.new)"]
    }
    if (kind $pair.new) == "missing" {
        if not $dry { ^mv -T $pair.old $pair.new; ^ln -s $pair.new $pair.old }
        return [$"moved ($pair.old) -> ($pair.new)" $"linked ($pair.old) -> ($pair.new)"]
    }
    let lines = merge $pair.old $pair.new $dry
    let left = if $dry { $lines | where {|l| $l starts-with "kept " } | is-not-empty } else { (kind $pair.old) != "missing" }
    if $left { return [...$lines $"left ($pair.old) a directory: it still holds what ($pair.new) has too"] }
    if not $dry { ^ln -s $pair.new $pair.old }
    [...$lines $"linked ($pair.old) -> ($pair.new)"]
}

# Run the migration (or with `dry`, only print it); fails, naming them, while blockers run
export def main [dry: bool] {
    let block = blockers
    if ($block | is-not-empty) {
        let msg = $"stop these first: ($block | str join ', ')"
        if $dry { print $"would refuse now: ($msg)" } else { error make {msg: $"migrate refused; ($msg) \(neom container stop, systemctl --user stop <unit>)"} }
    }
    let lines = pairs | each {|p| one $p $dry } | flatten
    let prefix = if $dry { "dry-run: " } else { "" }
    if ($lines | is-empty) { print "nothing to migrate" } else { for l in $lines { print $"($prefix)($l)" } }
}
