#!/usr/bin/env nu
# Tests of the cmd authoring API (container/cmd/neomoon-cmd.nu and .sh), `nu tests/cmd-api-test.nu`:
# small scripts against a fake daemon that logs every task call.

use std/assert

const TESTS = path self | path expand | path dirname
const LIB = $TESTS | path dirname | path join container cmd

def sandbox []: nothing -> record {
    let dir = mktemp -d --suffix -cmd-api-test
    let fake = $dir | path join fake
    "#!/bin/sh\nprintf '%s\\n' \"$*\" >>\"$FAKE_LOG\"\n" | save $fake
    chmod +x $fake
    {dir: $dir, env: {NEOMOON_DAEMON: $fake, FAKE_LOG: ($dir | path join log), NU_LIB_DIRS: $LIB, NEOMOON_CMD_LIB: $LIB}}
}

def run-script [box: record, ext: string, body: string, --id: string]: nothing -> record {
    let file = $box.dir | path join $"demo.($ext)"
    $body | save -f $file
    let env_ = if $id == null { $box.env } else { $box.env | insert NEOMOON_TASK_ID $id }
    let r = with-env $env_ { if $ext == nu { ^nu $file | complete } else { ^sh $file | complete } }
    let log = $box.env.FAKE_LOG
    $r | insert calls (if ($log | path exists) { open --raw $log | lines } else { [] })
}

def "test nu steps and done under neom cmd" [] {
    let box = sandbox
    let r = run-script $box nu --id cmd-demo-1 "use neomoon-cmd.nu *
cmd run {
    cmd steps build flash
    let x = cmd step build { 41 + 1 }
    cmd step flash { cmd progress 0.5 }
    $\"flashed ($x)\"
}"
    assert equal $r.exit_code 0
    assert (not ($r.calls | any {|c| $c starts-with "task start" })) "neom cmd's task is reused"
    assert ($r.calls | any {|c| $c == 'task update cmd-demo-1 progress {"done":0,"total":2}' })
    assert ($r.calls | any {|c| $c == 'task update cmd-demo-1 note build progress {"done":0,"total":2,"current":"build"}' })
    assert ($r.calls | any {|c| $c == 'task update cmd-demo-1 progress {"done":50,"total":100,"current":"flash"}' })
    assert ($r.calls | any {|c| $c == 'task update cmd-demo-1 progress {"done":2,"total":2}' })
    assert equal ($r.calls | last) 'task end cmd-demo-1 done {"message":"flashed 42"}'
    rm -rf $box.dir
}

def "test nu failure in a step ends failed" [] {
    let box = sandbox
    let r = run-script $box nu --id cmd-demo-2 "use neomoon-cmd.nu *
cmd run { cmd step build { error make {msg: 'no space'} }; cmd step never { 1 } }"
    assert equal $r.exit_code 1
    assert ($r.calls | any {|c| $c == 'task update cmd-demo-2 note failed in build: no space' })
    assert (not ($r.calls | any {|c| $c =~ 'never' }))
    assert equal ($r.calls | last) 'task end cmd-demo-2 failed {"message":"no space","step":"build"}'
    rm -rf $box.dir
}

def "test nu standalone starts its own task" [] {
    let box = sandbox
    let r = run-script $box nu "use neomoon-cmd.nu *
cmd run { 'ok' }"
    assert equal $r.exit_code 0
    let start = $r.calls | first
    assert ($start =~ '^task start cmd-demo-\d+-\d+ cmd demo pid \d+ resume \{"kind":"cmd"') $start
    let id = $start | split row ' ' | get 2
    assert equal ($r.calls | last) $'task end ($id) done {"message":"ok"}'
    rm -rf $box.dir
}

def "test sh steps, failure and done" [] {
    let box = sandbox
    let r = run-script $box sh --id cmd-sh-1 ". \"$NEOMOON_CMD_LIB/neomoon-cmd.sh\"
cmd_steps a b
cmd_step a true
cmd_progress 0.25
cmd_step b false
cmd_done never"
    assert equal $r.exit_code 1
    assert ($r.calls | any {|c| $c == 'task update cmd-sh-1 progress {"done":0,"total":2}' })
    assert ($r.calls | any {|c| $c == 'task update cmd-sh-1 note a progress {"done":0,"total":2,"current":"a"}' })
    assert ($r.calls | any {|c| $c == 'task update cmd-sh-1 progress {"done":25,"total":100,"current":"a"}' })
    assert equal ($r.calls | last) 'task end cmd-sh-1 failed {"message":"failed in b: exit 1","step":"b"}'
    rm -rf $box.dir
}

def "test sh standalone done" [] {
    let box = sandbox
    let r = run-script $box sh ". \"$NEOMOON_CMD_LIB/neomoon-cmd.sh\"
cmd_step one true
cmd_done \"all good\""
    assert equal $r.exit_code 0
    assert ($r.calls.0 =~ '^task start cmd-demo-\d+-\d+ cmd demo pid \d+ resume') $r.calls.0
    assert ($r.calls | last | str ends-with 'done {"message":"all good"}')
    rm -rf $box.dir
}

def main [] {
    test nu steps and done under neom cmd
    test nu failure in a step ends failed
    test nu standalone starts its own task
    test sh steps, failure and done
    test sh standalone done
    print "cmd-api: 5 passed"
}
