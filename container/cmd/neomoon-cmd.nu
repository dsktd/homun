# neomoon-cmd: report a command's steps, progress and result to the task list, the same way in
# every `neom cmd` script.
#
#   use neomoon-cmd.nu *
#   cmd run {
#       cmd steps build flash
#       let out = cmd step build { nix build ... }
#       cmd step flash { ...; cmd progress 0.5 }
#       "flashed"
#   }
#
# Under `neom cmd` the task already exists ($env.NEOMOON_TASK_ID); run any other way, the first
# use starts a `cmd` task for this process. Every write goes through container/neomoon-task next
# to this file and never fails the script: no python3 or no daemon only loses the report.

const DOOR = path self | path dirname | path dirname | path join neomoon-task

# One call of the task verb; its failure is ignored
def door [...words: string] {
    if (which python3 | is-empty) or not ($DOOR | path exists) { return }
    do { ^python3 $DOOR ...$words } | complete | ignore
}

def update [...fields: string] { door update $env.NEOMOON_TASK_ID ...$fields }

export-env {
    if ($env.NEOMOON_TASK_ID? | default "" | is-empty) {
        let script = $env.PROCESS_PATH? | default cmd
        let name = $script | path basename | str replace -r '\.nu$' '' | str lowercase | str replace -ra '[^a-z0-9._-]+' '-'
        $env.NEOMOON_TASK_ID = $"cmd-($name)-(date now | format date '%s')-($nu.pid)"
        let resume = {kind: cmd, argv: [$script], cwd: $env.PWD} | to json -r
        door start $env.NEOMOON_TASK_ID cmd $name pid ($nu.pid | into string) resume $resume
    }
    $env.NEOMOON_CMD_STEPS = []
    $env.NEOMOON_CMD_DONE = 0
    $env.NEOMOON_CMD_STEP = null
}

def progress-json [done: int, total: int, current?: string] {
    {done: $done, total: $total} | merge (if $current == null { {} } else { {current: $current} }) | to json -r
}

# Declare the steps to come, so progress reads "n of total"
export def --env "cmd steps" [...names: string] {
    $env.NEOMOON_CMD_STEPS = $names
    $env.NEOMOON_CMD_DONE = 0
    update progress (progress-json 0 ($names | length))
}

# Run one step: its name is the task's note and current step while it runs; returns the body's
# value. An error is noted as `failed in <name>: <msg>` and raised again
export def --env "cmd step" [name: string, body: closure] {
    $env.NEOMOON_CMD_STEP = $name
    let total = [($env.NEOMOON_CMD_STEPS | length) ($env.NEOMOON_CMD_DONE + 1)] | math max
    update note $name progress (progress-json $env.NEOMOON_CMD_DONE $total $name)
    let out = try { do $body } catch {|e|
        update note $"failed in ($name): ($e.msg)"
        error make {msg: $e.msg}
    }
    $env.NEOMOON_CMD_DONE += 1
    update progress (progress-json $env.NEOMOON_CMD_DONE $total)
    $out
}

# Progress inside a step: a fraction 0..1, or a count with --of
export def "cmd progress" [value: number, --of: int] {
    let p = if $of == null { {done: ($value * 100 | math round | into int), total: 100} } else { {done: ($value | into int), total: $of} }
    let p = if $env.NEOMOON_CMD_STEP == null { $p } else { $p | insert current $env.NEOMOON_CMD_STEP }
    update progress ($p | to json -r)
}

# The checkpoint shown under the task's title
export def "cmd note" [text: string] { update note $text }

# Where the full output is
export def "cmd log" [path: string] { update log ($path | path expand) }

# End the task as done, with a result message
export def "cmd done" [message: string = "done"] {
    update note $message
    door end $env.NEOMOON_TASK_ID done ({message: $message} | to json -r)
}

# End the task as failed and exit 1
export def "cmd fail" [message: string] {
    update note $message
    let result = {message: $message} | merge (if $env.NEOMOON_CMD_STEP == null { {} } else { {step: $env.NEOMOON_CMD_STEP} })
    door end $env.NEOMOON_TASK_ID failed ($result | to json -r)
    print -e $"error: ($message)"
    exit 1
}

# Run the whole command: done with the body's string (or "done"), failed on any error
export def --env "cmd run" [body: closure] {
    let out = try { do --env $body } catch {|e| cmd fail $e.msg }
    cmd done (if ($out | describe) == string { $out } else { "done" })
}
