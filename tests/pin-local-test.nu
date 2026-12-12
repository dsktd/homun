#!/usr/bin/env nu
# The local pin (`nu tests/pin-local-test.nu`): a clone of the published repository follows a commit
# of a local checkout that was never published, fetched from that checkout, and goes back to the
# switch's pin when the local pin is removed.

use std/assert

const LIB = path self | path expand | path dirname | path dirname | path join lib pin.nu

def main [] {
    let t = mktemp -d --suffix -pin-local-test
    $env.GIT_CONFIG_GLOBAL = "/dev/null"
    $env.GIT_CONFIG_SYSTEM = "/dev/null"
    let g = {|dir, a| ^git -C $dir -c user.name=t -c user.email=t@example.invalid ...$a | complete }
    # published: one commit; local: the published history plus one commit of its own
    let published = $t | path join published
    mkdir $published
    do $g $published [init -q -b main]
    do $g $published [commit -q --allow-empty -m published]
    let pub = do $g $published [rev-parse HEAD] | get stdout | str trim
    let local = $t | path join local
    ^git clone -q $published $local
    do $g $local [commit -q --allow-empty -m local]
    let loc = do $g $local [rev-parse HEAD] | get stdout | str trim
    # the host's clone, from the published repository, at the switch's pin
    let clone = $t | path join clone
    ^git clone -q $published $clone
    let cfg = $t | path join config
    let state = $t | path join state
    mkdir ($cfg | path join neomoon) ($state | path join neomoon)
    {rev: $pub, url: $published} | to json | save ($cfg | path join neomoon pin)
    let run = {|code| with-env {XDG_CONFIG_HOME: $cfg, XDG_STATE_HOME: $state} { ^nu -c $"use ($LIB); ($code) | to json --raw" | complete | get stdout | from json } }

    assert equal (do $run $"pin apply ($clone)" | get state) current "at the switch's pin"
    {rev: $loc, url: $local} | to json | save ($state | path join neomoon pin-local.json)
    assert equal (do $run "pin read" | get rev) $loc "the local pin wins"
    let moved = do $run $"pin apply ($clone)"
    assert equal $moved.state moved $"moved to the local pin: ($moved.why)"
    assert equal (do $g $clone [rev-parse HEAD] | get stdout | str trim) $loc

    # a newer local pin that contains HEAD moves it even when HEAD is not on record (moved by hand)
    do $g $local [commit -q --allow-empty -m local2]
    let loc2 = do $g $local [rev-parse HEAD] | get stdout | str trim
    rm ...(glob ($clone | path join .git '*-pin'))  # the record of pin apply
    {rev: $loc2, url: $local} | to json | save -f ($state | path join neomoon pin-local.json)
    let ahead = do $run $"pin apply ($clone)"
    assert equal $ahead.state moved $"moved to a pin that contains HEAD: ($ahead.why)"

    rm ($state | path join neomoon pin-local.json)
    let back = do $run $"pin apply ($clone)"
    assert equal $back.state moved $"back to the switch's pin: ($back.why)"
    assert equal (do $g $clone [rev-parse HEAD] | get stdout | str trim) $pub
    rm -rf $t
    print "ok"
}
