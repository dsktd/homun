# Call Neomoon's API registry (container/emacs/neomoon-api.el) as words, so nothing passed is
# evaluated as Lisp: `homund rpc call` owns the bus and its one logged emacsclient fallback.

use env2.nu

const SELECT = path self | path dirname | path dirname | path join container editor-socket

# The daemon's socket: Neomacs unless `homun editor use gnu` or it does not answer (the fall back is logged)
export def socket []: nothing -> path {
    let r = ^python3 -I $SELECT | complete
    if $r.exit_code != 0 { $env.HOME | path join claude .services emacs socket } else { $r.stdout | str trim }
}

def code-of [kind: string]: nothing -> int {
    match $kind { "noserver" => 2, "unknown" => 3, "invalid" => 4, "timeout" => 5, "starting" => 6, _ => 1 }
}

# {code, body}: code 0 ok, 1 failed, 2 no server, 3 unknown entry, 4 invalid arguments, 5 timeout, 6 still starting.
export def rpc [words: list<string>]: nothing -> record {
    if (which homund | is-empty) { return {code: 2, body: "no homund"} }
    let r = with-env {NEOMOON_EVAL_KIND: (env2 NEOMOON_EVAL_KIND HOMUN_EVAL_KIND "emacs-rpc"), HOMUN_EVAL_KIND: (env2 NEOMOON_EVAL_KIND HOMUN_EVAL_KIND "emacs-rpc")} { ^homund rpc call ...$words | complete }
    if $r.exit_code == 0 { return {code: 0, body: ($r.stdout | str replace -r '\n$' '')} }
    let err = $r.stderr | str trim
    {code: (code-of ($err | split row ':' | first)), body: $err}
}
