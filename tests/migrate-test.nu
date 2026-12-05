#!/usr/bin/env nu
# Tests of `neom migrate` (lib/migrate.nu) and the state-path fallback (`nu tests/migrate-test.nu`):
# run.nu against a throwaway HOME with the fake podman and systemctl of tests/fake.

use std/assert

const TESTS = path self | path expand | path dirname
const RUN = $TESTS | path dirname | path join run.nu
const ENV2 = $TESTS | path dirname | path join lib env2.nu

def sandbox []: nothing -> record {
    let dir = mktemp -d --suffix -migrate-test
    let bin = $dir | path join bin
    mkdir $bin ($dir | path join state)
    for n in [podman systemctl] { ln -s ($TESTS | path join fake) ($bin | path join $n) }
    let home = $dir | path join home
    {
        dir: $dir
        home: $home
        env: {
            HOME: $home
            XDG_CONFIG_HOME: ($home | path join .config)
            XDG_DATA_HOME: ($home | path join .local share)
            XDG_STATE_HOME: ($home | path join .local state)
            XDG_CACHE_HOME: ($home | path join .cache)
            XDG_RUNTIME_DIR: ($dir | path join runtime)
            NEOMOON_CONTAINERENV: ($dir | path join not-a-container)
            NEOMOON_FLAKE: "1"
            PATH: ($env.PATH | prepend $bin)
            FAKE_LOG: ($dir | path join calls.log)
            FAKE_STATE: ($dir | path join state)
        }
    }
}

def migrate [sb: record, ...args: string]: nothing -> record {
    with-env $sb.env { ^nu $RUN migrate ...$args | complete }
}

def put [file: path, text: string] { mkdir ($file | path dirname); $text | save -f $file }

def is-link [p: path]: nothing -> bool { (^test -L $p | complete).exit_code == 0 }

def main [] {
    let sb = sandbox
    let h = $sb.home
    put ($h | path join .config homun pin) "old pin"
    put ($h | path join .config homun homun.toml) "gpu = true\n"
    put ($h | path join .local share homun live x) "live"
    put ($h | path join .local state homun live.json) "{}"
    put ($h | path join .cache homun deps) "deps"
    put ($h | path join claude .services homun merge-queue a.json) "{}"
    # a switch already wrote the new pin: the new one wins, the old one is kept
    put ($h | path join .config neomoon pin) "new pin"

    # before: readers take the new file when it exists, else the old one
    let cfg = $h | path join .config
    with-env $sb.env {
        assert equal (nu -c $"use ($ENV2); env2 state-path ($cfg) pin") ($cfg | path join neomoon pin)
        assert equal (nu -c $"use ($ENV2); env2 state-path ($cfg) homun.toml") ($cfg | path join homun homun.toml)
        assert equal (nu -c $"use ($ENV2); env2 state-path ($cfg) nothing") ($cfg | path join neomoon nothing)
        let st = $h | path join .local state
        assert equal (nu -c $"use ($ENV2); env2 state-path ($st) live.json") ($st | path join homun live.json)
    }

    # a running container blocks it, and is named; dry-run only says so
    touch ($sb.dir | path join state running)
    let r = migrate $sb
    assert ($r.exit_code != 0) "migrate ran with a container up"
    assert str contains $r.stderr claude-manager
    let d = migrate $sb dry-run
    assert equal $d.exit_code 0 $d.stderr
    assert str contains $d.stdout "would refuse now"
    assert str contains $d.stdout "dry-run: moved"
    assert (not (is-link ($h | path join .local share homun))) "dry-run moved something"
    rm ($sb.dir | path join state running)

    let r = migrate $sb
    assert equal $r.exit_code 0 $r.stderr
    print $r.stdout
    for p in [[.local share] [.local state] [.cache] [claude .services]] {
        let old = $h | path join ...$p homun
        assert (is-link $old) $"($old) is not a link"
        assert equal (^readlink $old | str trim) ($h | path join ...$p neomoon)
    }
    assert equal (open ($h | path join claude .services neomoon merge-queue a.json) | to json -r) "{}"
    assert equal (open --raw ($h | path join .config neomoon homun.toml)) "gpu = true\n"
    assert equal (open --raw ($h | path join .config neomoon pin)) "new pin"
    # the conflicting pin stays in the old directory, which stays a directory
    assert equal (open --raw ($h | path join .config homun pin)) "old pin"
    assert str contains $r.stdout "kept"

    # twice: nothing new moves
    let again = migrate $sb
    assert equal $again.exit_code 0 $again.stderr
    assert (not ($again.stdout | str contains "moved")) $again.stdout
    assert str contains $again.stdout "already a link"

    rm -rf $sb.dir

    # both directories exist, nothing in conflict: the old one is emptied and becomes a link
    let sb = sandbox
    let h = $sb.home
    put ($h | path join .config homun a) "a"
    put ($h | path join .config neomoon b) "b"
    let d = migrate $sb dry-run
    assert str contains $d.stdout "linked"
    assert (not (is-link ($h | path join .config homun))) "dry-run linked"
    let r = migrate $sb
    assert equal $r.exit_code 0 $r.stderr
    assert (is-link ($h | path join .config homun)) "both-exist: no link"
    assert equal (open --raw ($h | path join .config neomoon a)) "a"
    assert equal (open --raw ($h | path join .config neomoon b)) "b"
    rm -rf $sb.dir

    # a rerun after an interrupted run (moved, never linked) makes the link
    let sb = sandbox
    let h = $sb.home
    put ($h | path join .config neomoon a) "a"
    let r = migrate $sb
    assert equal $r.exit_code 0 $r.stderr
    assert (is-link ($h | path join .config homun)) "interrupted: no link made"
    assert equal (^readlink ($h | path join .config homun) | str trim) ($h | path join .config neomoon)
    rm -rf $sb.dir

    # a lone .services/neomoon-<x> (an interrupted run) gets its link too
    let sb = sandbox
    let h = $sb.home
    put ($h | path join claude .services neomoon-queue a) "a"
    let r = migrate $sb
    assert equal $r.exit_code 0 $r.stderr
    assert (is-link ($h | path join claude .services homun-queue)) "lone subdirectory: no link made"
    assert equal (^readlink ($h | path join claude .services homun-queue) | str trim) ($h | path join claude .services neomoon-queue)
    rm -rf $sb.dir

    # an already-linked directory is left alone
    let sb = sandbox
    let h = $sb.home
    put ($h | path join .config neomoon a) "a"
    ^ln -s ($h | path join .config neomoon) ($h | path join .config homun)
    let r = migrate $sb
    assert equal $r.exit_code 0 $r.stderr
    assert str contains $r.stdout "already a link"
    assert equal (open --raw ($h | path join .config neomoon a)) "a"
    rm -rf $sb.dir
    print "ok   migrate"
}
