#!/usr/bin/env nu
# Tests of bin/neom-review (`nu tests/review-test.nu`): runs the CLI against a throwaway store.

use std/assert

const CLI = path self | path dirname | path dirname | path join bin neom-review

def --wrapped cli [store: path, ...args: string] {
    with-env {REVIEWS_FILE: $store, REVIEWS_NO_PUSH: "1"} { ^$nu.current-exe $CLI ...$args } | complete
}

def main [] {
    let dir = mktemp --directory
    let store = $dir | path join sub reviews.jsonl

    let a = cli $store add --kind research --title "First" --summary "one line" --link /x/y --link https://z --image /i.png --decision 'd1|Which?|a,b|b' --project p
    assert equal $a.exit_code 0
    let id = $a.stdout | str trim
    sleep 1100ms
    let b = cli $store add --kind fix --title "Second" --summary "s"
    assert equal $b.exit_code 0

    # unread first, newest first; a read one goes after the unread
    let listed = cli $store list --json
    let rows = $listed.stdout | from json
    assert equal ($rows | get title) [Second First]
    assert equal ($rows.1.decisions.0.chosen) null
    assert equal ($rows.1.links) [/x/y https://z]
    cli $store set ($rows.0.id) read | ignore
    assert equal (cli $store list --json | get stdout | from json | get title) [First Second]
    assert equal (cli $store list --status read | get stdout | str trim | lines | length) 1

    # decide records the option and marks the entry read
    assert equal (cli $store decide $id d1 a).exit_code 0
    let first = cli $store list --json | get stdout | from json | where id == $id | first
    assert equal $first.decisions.0.chosen a
    assert equal $first.status read

    # refusals
    assert not equal (cli $store decide $id d1 nope).exit_code 0
    assert not equal (cli $store decide $id nod a).exit_code 0
    assert not equal (cli $store set $id wrong).exit_code 0
    assert not equal (cli $store add --kind bogus --title t --summary s).exit_code 0
    assert not equal (cli $store add --kind fix --title t --summary "1\n2\n3\n4").exit_code 0
    assert not equal (cli $store add --kind fix --title t --summary s --decision 'd|q|a,b|c').exit_code 0
    assert not equal (cli $store set nosuch done).exit_code 0

    rm -rf $dir
    print "review-test: ok"
}
