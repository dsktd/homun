#!/usr/bin/env nu
# The fresh-install check (design/m5/FRESH-INSTALL.md): run on the host after the one install
# command, as the user who ran it. Prints one row per check and exits 1 when any fails.
#
#   nu tests/fresh-install/check.nu                  # neom on PATH
#   nu tests/fresh-install/check.nu "nix run github:dsktd/homun --"

def row [name: string, ok: bool, detail: string]: nothing -> record {
    {check: $name, result: (if $ok { "pass" } else { "FAIL" }), detail: $detail}
}

def running []: nothing -> list<string> {
    try { ^podman ps --format '{{.Names}}' | complete | get stdout | lines } catch { [] }
}

def in-manager [cmd: string]: nothing -> bool {
    try { (^podman exec claude-manager sh -c $cmd | complete).exit_code == 0 } catch { false }
}

def main [neom: string = "neom"] {
    let up = running
    let doctor = try {
        ^sh -c $"($neom) doctor json" | complete | get stdout | from json
    } catch { null } | if ($in | describe | str starts-with record) { $in } else { null }
    let checks = $doctor | get -o checks | default []
    let fails = $checks | where status == fail
    let daemon = $checks | where {|c| $c.id in [neomoon.daemon neomoon.editor] }
    let roles = try { ^podman exec claude-manager cat /opt/homun/roles.json | from json } catch { null }
    let primaries = if $roles == null { [] } else { $roles | transpose key r | where {|x| $x.r.primary? == true } | get key }
    let extra = $up | where {|n| $n starts-with "claude-" or $n starts-with "homun-" } | where $it not-in [claude-manager claude-emacs]
    let home = $env.HOME | path join claude
    let personal = if ($home | path join CLAUDE.md | path exists) {
        open --raw ($home | path join CLAUDE.md) | lines | where {|l| $l =~ '(?i)dsktd\.net|purplg|nixserver|settop|doom' } | length
    } else { -1 }

    let table = [
        (row "manager container" ("claude-manager" in $up) "podman ps lists claude-manager")
        (row "editor container" ("claude-emacs" in $up) "podman ps lists claude-emacs")
        (row "one primary role" ($primaries == [manager]) $"primary: ($primaries | str join ', ')")
        (row "no other role containers" ($extra | is-empty) (if ($extra | is-empty) { "none" } else { $extra | str join ", " }))
        (row "manager runs Claude" (in-manager "grep -qa '[c]laude.--name' /proc/[0-9]*/cmdline") "a claude process in claude-manager")
        (row "doctor answers" ($doctor != null) (if $doctor == null { "neom doctor json gave no JSON" } else { $"($doctor.counts.ok) ok, ($doctor.counts.warn) warn, ($doctor.counts.unknown) unknown" }))
        (row "doctor has no fail" ($doctor != null and ($fails | is-empty)) ($fails | each {|c| $"($c.id): ($c.summary)" } | str join "; "))
        (row "Neomoon reachable" ($daemon | any {|c| $c.status == ok }) ($daemon | each {|c| $"($c.id) ($c.status): ($c.summary)" } | str join "; "))
        (row "~/claude/CLAUDE.md seeded" ($personal >= 0) (if $personal < 0 { "missing" } else { "present" }))
        (row "seed has no personal names" ($personal == 0) $"($personal) lines name a host, user or Doom")
    ]
    print ($table | table --index false)
    let bad = $table | where result == FAIL | length
    print $"($table | length) checks, ($bad) failed"
    if $bad > 0 { exit 1 }
}
