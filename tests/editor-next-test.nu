#!/usr/bin/env nu
# `neom editor next` (nu tests/editor-next-test.nu): the marker file that chooses a slot's tree.

use std/assert

const RUN = path self | path expand | path dirname | path dirname | path join run.nu

def neom [home: string, ...args: string]: nothing -> record {
    with-env {HOME: $home, NEOMOON_CONTAINERENV: ($home | path join not-a-container), NEOMOON_FLAKE: "1"} {
        ^nu $RUN editor next ...$args | complete
    }
}

def marker [home: string, dir: string]: nothing -> string { $home | path join claude .services $dir next }

def main [] {
    let home = mktemp -d --suffix -editor-next
    mkdir ($home | path join claude .services claude-neomacs)
    assert equal (neom $home a on).exit_code 0
    assert equal (open --raw (marker $home claude-neomacs)) "manager\n"
    assert (not ((marker $home claude-neomacs-b) | path exists))
    mkdir ($home | path join claude .services claude-neomacs-b)
    assert equal (neom $home b on test-role).exit_code 0
    assert equal (open --raw (marker $home claude-neomacs-b)) "test-role\n"
    assert ((neom $home a).stdout | str contains "slot a: new tree, roles: manager")
    assert equal (neom $home a off).exit_code 0
    assert (not ((marker $home claude-neomacs) | path exists))
    assert ((neom $home).stdout | str contains "slot a: old tree")
    assert equal (neom $home a off).exit_code 0
    print "ok   on writes the roles, off removes the file, show names both slots"
    assert ((neom $home c on).exit_code != 0)
    assert ((neom $home a maybe).exit_code != 0)
    print "ok   a bad slot or word is refused"
}
