#!/usr/bin/env nu
# Every `neom <group>` prints its usage for help, -h and --help, and every `neom <group> <verb>`
# prints its generated help for --help: `nu tests/neom-help-test.nu`.

use std/assert

const RUN = path self | path dirname | path dirname | path join run.nu

def neom [...args: string]: nothing -> record { ^nu $RUN ...$args | complete }

def main [] {
    let names = ^nu -c $"source ($RUN); scope commands | where name =~ '^main [^ ]+ [^ ]+$' | get name | to json" | from json
    let groups = $names | each { split row ' ' | get 1 } | uniq
    assert ($groups | is-not-empty)
    for g in $groups {
        for w in [help -h --help] {
            let r = neom $g $w
            assert equal $r.exit_code 0 $"neom ($g) ($w): ($r.stderr)"
            assert ($r.stdout =~ $"Usage: neom ($g)") $"neom ($g) ($w): ($r.stdout)"
        }
    }
    for n in $names {
        let r = neom ...($n | str replace "main " "" | split row ' ' | append "--help")
        assert equal $r.exit_code 0 $"neom ($n) --help: ($r.stderr)"
        assert ($r.stdout =~ "Usage:") $"neom ($n) --help: ($r.stdout)"
    }
    print $"ok: ($groups | length) groups, ($names | length) commands"
}
