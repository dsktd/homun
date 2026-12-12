#!/usr/bin/env nu
# Exactly one primary role (`nu tests/roles-primary-test.nu`): roles/roles.toml names the one
# lib/roles.nu calls PRIMARY, and `roles load` refuses a host-local file that makes another role
# primary or unmakes the primary, while a file that repeats the shipped value loads.

use std/assert

const LIB = path self | path expand | path dirname | path dirname | path join lib roles.nu
const TOML = path self | path expand | path dirname | path dirname | path join roles roles.toml

def load-with [files: record]: nothing -> record {
    let cfg = mktemp -d --suffix -roles-primary-test
    let dir = $cfg | path join neomoon roles
    mkdir $dir
    $files | transpose k v | each {|f| $f.v | to json | save ($dir | path join $"($f.k).json") }
    let r = with-env {XDG_CONFIG_HOME: $cfg} { ^nu -c $"use ($LIB); roles load | columns | to json" | complete }
    rm -rf $cfg
    $r
}

def main [] {
    let primaries = open $TOML | transpose k v | where {|r| $r.v.primary? == true } | get k
    assert equal $primaries [(nu -c $"use ($LIB); $roles.PRIMARY")]
    print "ok   roles.toml names one primary, the one lib/roles.nu uses"

    let p = $primaries.0
    assert equal (load-with {}).exit_code 0
    assert equal (load-with {($p): {emoji: "B", primary: true}}).exit_code 0
    assert equal (load-with {scout: {name: "Scout"}}).exit_code 0
    print "ok   host files without a new primary load"

    let second = load-with {scout: {name: "Scout", primary: true}}
    assert not equal $second.exit_code 0
    assert str contains $second.stderr "refused"
    assert str contains $second.stderr "scout.json"
    let none = load-with {($p): {primary: false}}
    assert not equal $none.exit_code 0
    assert str contains $none.stderr "refused"
    print "ok   a host file cannot add a second primary or remove the primary"
}
