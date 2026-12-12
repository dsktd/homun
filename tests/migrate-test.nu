#!/usr/bin/env nu
# Tests of the launcher's move of old state to the new name (lib/migrate.nu, `nu tests/migrate-test.nu`):
# a throwaway HOME with the fake podman and systemctl of tests/fake.

use std/assert

const TESTS = path self | path expand | path dirname
const LIB = $TESTS | path dirname | path join lib migrate.nu

def put [file: path, text: string] { mkdir ($file | path dirname); $text | save -f $file }

def is-link [p: path]: nothing -> bool { (^test -L $p | complete).exit_code == 0 }

def main [] {
    let dir = mktemp -d --suffix -migrate-test
    let h = $dir | path join home
    mkdir ($dir | path join bin) ($dir | path join state)
    for n in [podman systemctl] { ln -s ($TESTS | path join fake) ($dir | path join bin $n) }
    let vars = {
        HOME: $h, XDG_CONFIG_HOME: ($h | path join .config), XDG_DATA_HOME: ($h | path join .local share)
        XDG_STATE_HOME: ($h | path join .local state), XDG_CACHE_HOME: ($h | path join .cache)
        PATH: ($env.PATH | prepend ($dir | path join bin)), FAKE_LOG: ($dir | path join calls.log), FAKE_STATE: ($dir | path join state)
    }
    let run = {|| with-env $vars { ^nu -c $"use ($LIB); migrate" | complete } }
    put ($h | path join .config homun pin) "old pin"
    put ($h | path join .config homun homun.toml) "gpu = true\n"
    put ($h | path join .local share homun live x) "live"
    put ($h | path join claude .services homun-queue a.json) "{}"
    # a switch already wrote the new pin: the new one wins, the old one is kept aside
    put ($h | path join .config neomoon pin) "new pin"

    # a running container blocks it: nothing moves, no error
    touch ($dir | path join state running)
    assert equal (do $run).exit_code 0
    assert (not (is-link ($h | path join .local share homun))) "moved with a container up"
    rm ($dir | path join state running)

    let r = do $run
    assert equal $r.exit_code 0 $r.stderr
    for p in [[.config homun] [.local share homun] [claude .services homun-queue]] {
        assert (is-link ($h | path join ...$p)) $"($p) is not a link"
    }
    assert equal (open --raw ($h | path join .local share neomoon live x)) "live"
    assert equal (open --raw ($h | path join .config neomoon pin)) "new pin"
    assert equal (open --raw ($h | path join .config neomoon homun.toml)) "gpu = true\n"
    assert equal (open --raw ($h | path join .config homun.left pin)) "old pin"
    assert equal (open --raw ($h | path join claude .services neomoon-queue a.json)) "{}"

    # again: nothing left to do
    assert equal (do $run).stderr ""
    rm -rf $dir
    print "ok   migrate"
}
