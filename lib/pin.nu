# The pin: the launcher commit this host is meant to run. The host's configuration writes
# ${XDG_CONFIG_HOME:-~/.config}/neomoon/pin as {"rev": "<40 hex>", "url": "<clone url>"}; the host
# service (bin/homun-host) brings the checkout it runs from to that commit. A host without the
# file has no pin and its checkout is never moved.
#
# The checkout is only moved while nothing in it is the user's own work: no uncommitted change to a
# tracked file, and no commit that was never published. The published main is one parentless
# commit that is replaced at every publish, so ancestry cannot say what was published: a commit
# counts as published when it is reachable from the pinned commit, from the commit this code last
# moved the checkout to (homun-pin in its git directory), from a remote-tracking ref of origin or from anything such
# a ref pointed to before (its reflog). Comparing HEAD with origin/main alone called every older
# publish a local commit as soon as a fetch had moved origin/main on, and the checkout then stayed
# where it was for good.

use env2.nu

export def file []: nothing -> path {
    env2 state-path ($env.XDG_CONFIG_HOME? | default ($env.HOME | path join .config)) pin
}

# The local pin: {rev, url}, a commit of the local checkout this host runs instead of the switch's
# pin, set by `neom pin local` and fetched from that checkout, so running or updating needs no
# publish (GitHub is only where Neomoon is shared). It wins over auto-follow and the switch until
# `neom pin local off`.
export def local-file []: nothing -> path {
    env2 state-path ($env.XDG_STATE_HOME? | default ($env.HOME | path join .local state)) pin-local.json
}

# The follow record (bin/homun-follow): {rev, url, base}, the commit auto-follow moved the pin to.
# Auto-follow is switched on by Nix alone: the host's module writes the marker `autofollow` next
# to the pin ({"dotfiles", "branch"}). A record counts only while that marker exists and the
# switch's own pin is still its base, so a switch to a newer pin, or switching auto-follow off,
# takes over at once.
export def follow-file []: nothing -> path {
    env2 state-path ($env.XDG_STATE_HOME? | default ($env.HOME | path join .local state)) follow.json
}

export def autofollow-file []: nothing -> path {
    env2 state-path ($env.XDG_CONFIG_HOME? | default ($env.HOME | path join .config)) autofollow
}

def valid [row: any]: nothing -> any {
    let rev = try { $row.rev } catch { "" }
    let url = try { $row.url } catch { "" }
    if ($rev | describe) != string or not ($rev =~ '^[0-9a-f]{40}$') or ($url | describe) != string or $url == "" { return null }
    {rev: $rev, url: $url}
}

# The switch's pin alone: {rev, url}, or null
export def read-base []: nothing -> any { valid (try { open --raw (file) | from json } catch { null }) }

# The record auto-follow wrote and that still applies: {rev, url}, or null
export def followed []: nothing -> any {
    let base = read-base
    if $base == null or not ((autofollow-file) | path exists) { return null }
    let row = try { open --raw (follow-file) | from json } catch { return null }
    if (try { $row.base } catch { "" }) != $base.rev { return null }
    valid $row
}

# {rev, url}, or null when there is no pin or it is not one: the local pin, else the followed
# commit, else the switch's
export def read []: nothing -> any {
    valid (try { open --raw (local-file) | from json } catch { null }) | default (followed | default (read-base))
}

def git [dir: path, args: list<string>]: nothing -> record { ^git -C $dir ...$args | complete }

def out [dir: path, args: list<string>]: nothing -> string { git $dir $args | get stdout | str trim }

def is-commit [dir: path, rev: string]: nothing -> bool { (git $dir [cat-file -e $"($rev)^{commit}"]).exit_code == 0 }

# host/path of a clone URL, so the https, ssh:// and scp-like (git@host:path) forms of one
# repository compare equal
def plain-url [url: string]: nothing -> string {
    $url | str trim | str replace -r '/+$' '' | str replace -r '\.git$' ''
    | str replace -r '^[a-z][a-z0-9+.-]*://' '' | str replace -r '^[^@/]+@' ''
    | str replace -r '^([^/:]+):([^/0-9])' '$1/$2'
}

# The checkout's HEAD, or "" when it is not a git checkout
export def head [dir: path]: nothing -> string {
    let r = git $dir [rev-parse HEAD]
    if $r.exit_code == 0 { $r.stdout | str trim } else { "" }
}

# In the checkout's git directory: .git is a file (gitdir: ...) in a worktree, so ask git where
def record-file [dir: path]: nothing -> path {
    let p = out $dir [rev-parse --path-format=absolute --git-path homun-pin]
    if $p == "" { $dir | path join .git homun-pin } else { $p }
}

# Why the checkout must stay where it is, or "" when it holds nothing of the user's own
export def local-work [dir: path, pin: record]: nothing -> string {
    # The configured value: `remote get-url` applies the user's url.<base>.insteadOf rewrites
    let origin = out $dir [config --get remote.origin.url]
    # a local pin comes from another URL than the clone's origin, the switch's
    let base = read-base | default $pin
    if (plain-url $origin) not-in [(plain-url $pin.url) (plain-url $base.url)] { return $"its origin is not ($pin.url): a checkout that is run live keeps its commits" }
    if (out $dir [status --porcelain --untracked-files=no]) != "" { return "it has uncommitted changes" }
    let recorded = try { open --raw (record-file $dir) | str trim } catch { "" }
    let refs = out $dir [for-each-ref "--format=%(refname)" refs/remotes/origin] | lines
    let was = $refs | each {|r| out $dir [log -g --format=%H $r] | lines } | flatten
    let published = [$pin.rev $recorded ...$was] | uniq | where {|c| $c =~ '^[0-9a-f]{40}$' and (is-commit $dir $c) }
    let own = out $dir [rev-list HEAD --not ...$published ...$refs] | lines
    if ($own | is-empty) { "" } else { $"it has ($own | length) commit\(s) that were never published, newest ($own | first | str substring 0..11)" }
}

# Why the checkout may not act on the host, or null: published means HEAD is the pin, and clean
export def unpublished [dir: path]: nothing -> any {
    let pin = read
    if $pin == null { return "no pin: nothing is published" }
    if (head $dir) != $pin.rev { return $"HEAD is not the pinned ($pin.rev | str substring 0..6)" }
    if (out $dir [status --porcelain --untracked-files=no]) != "" { return "the checkout has uncommitted changes" }
    null
}

# Bring the checkout to the pin: {state, why, head}. state is
#   none     no pin file, or the directory is not a git checkout
#   current  HEAD is the pinned commit already
#   moved    HEAD was moved to it
#   held     the checkout holds the user's own work (why says what) and was left alone
#   failed   the pinned commit could not be fetched or checked out
# `force` moves over unpublished commits (they stay in the reflog), never over uncommitted changes.
export def apply [dir: path, force: bool = false]: nothing -> record {
    let pin = read
    let at = head $dir
    if $pin == null or $at == "" { return {state: none, why: (if $pin == null { "no pin" } else { $"($dir) is not a git checkout" }), head: $at} }
    if $at == $pin.rev {
        $pin.rev + "\n" | save -f (record-file $dir)
        return {state: current, why: "", head: $at}
    }
    # A publish replaces the remote's history, so the pin is fetched by its id; a remote that
    # refuses an id it no longer advertises may still hand it out with its refs. Fetched before
    # local-work: a pin that contains HEAD publishes every commit of it, but only once it is here.
    let from = if (plain-url (out $dir [config --get remote.origin.url])) == (plain-url $pin.url) { "origin" } else { $pin.url }
    if not (is-commit $dir $pin.rev) { git $dir [fetch -q $from $pin.rev] | ignore }
    if not (is-commit $dir $pin.rev) { git $dir (if $from == "origin" { [fetch -q origin] } else { [fetch -q $from "+refs/heads/*:refs/remotes/local/*"] }) | ignore }
    let why = local-work $dir $pin
    if $why != "" and not ($force and ($why | str starts-with "it has ") and not ($why | str contains uncommitted)) {
        return {state: held, why: $why, head: $at}
    }
    if not (is-commit $dir $pin.rev) { return {state: failed, why: $"could not fetch ($pin.rev | str substring 0..11) from ($pin.url)", head: $at} }
    let r = git $dir [reset -q --hard $pin.rev]
    if $r.exit_code != 0 { return {state: failed, why: $"git reset failed: ($r.stderr | str trim | lines | last 1 | str join '')", head: (head $dir)} }
    $pin.rev + "\n" | save -f (record-file $dir)
    {state: moved, why: $"from ($at | str substring 0..11)", head: $pin.rev}
}
