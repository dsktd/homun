#!/usr/bin/env nu
# A box seat's plan (`nu tests/box-test.nu`): `neom container plan <box>` and `<box>-egress` in a
# throwaway HOME with a host-local role of seat kind box. The box has none of the role base (no
# ~/claude, Claude state, bus or role variable), sits on its internal network, gets its secrets and
# the proxy variables; the proxy container has both networks; a box without `egress` has no proxy.

use std/assert

const REPO = path self | path expand | path dirname | path dirname

def plan [home: string, key: string]: nothing -> record {
    let r = with-env {HOME: $home, XDG_RUNTIME_DIR: ($home | path join run)} { ^nu ($REPO | path join run.nu) container plan $key | complete }
    {code: $r.exit_code, lines: ($r.stdout | lines), err: $r.stderr}
}

def main [] {
    let home = mktemp -d --suffix -box-test
    mkdir ($home | path join .config neomoon roles) ($home | path join run)
    {
        seat: {kind: box, name: claude-sandbox}, health: "true"
        box: {
            release: /run/box/app/release, program: app, args: ["-c" "/run/box/ctx/c.toml"], log: /run/box/state/app.log
            env: {MODE: local}
            mounts: [{src: "@root/.services/app/ctx", at: /run/box/ctx} {src: "@root/.services/app/state", at: /run/box/state, mode: rw}]
            secrets: [{name: app-token, at: /run/secrets/token}]
            egress: ["example.com" "*.example.com"], host_ports: [8081]
        }
    } | to json | save ($home | path join .config neomoon roles sandbox.json)
    {seat: {kind: box}, box: {release: /r, program: p}} | to json | save ($home | path join .config neomoon roles bare.json)

    let box = plan $home sandbox
    let entry = $box.lines | where $it =~ ':/opt/.*-pin/box:ro$' | first | str replace -r '^.*:(/\S+):ro$' '$1'
    assert equal $box.code 0 $box.err
    let has = {|l| $l in $box.lines }
    assert (do $has "name claude-sandbox")
    assert (do $has "--network=neomoon-box-sandbox")
    assert (do $has "network neomoon-box-sandbox")
    assert (do $has "--secret=app-token,target=/run/secrets/token")
    assert (do $has "--tmpfs=/run/secrets")
    assert (do $has $"--volume=($home)/claude/.services/app/ctx:/run/box/ctx:ro")
    assert (do $has $"--volume=($home)/claude/.services/app/state:/run/box/state:rw")
    assert (do $has $"mkdir ($home)/claude/.services/app/state")
    assert (do $has "--volume=claude-nix:/nix:ro")
    assert (do $has "HTTPS_PROXY=http://claude-sandbox-egress:8888")
    assert (do $has "NO_PROXY=127.0.0.1,localhost")
    assert (do $has "MODE=local")
    assert (do $has "--cap-drop=all")
    assert (do $has "--read-only")
    assert (do $has "--entrypoint=/usr/bin/env")
    assert (do $has "--tty=false") "a box runs without a tty"
    assert ($box.lines | where $it =~ '^--volume=' | all {|l| not ($l | str contains $"($home)/claude:") })
    assert ($box.lines | where $it =~ '(CLAUDE_ROLE|claude-code|\.claude|roles|/dev/dri)' | is-empty)
    assert equal ($box.lines | skip until {|l| $l == "[cmd]" } | skip 1 | take 5) [sh $"($entry)/run" /run/box/app/release app /run/box/state/app.log]
    print "ok   a box has no ~/claude, no Claude state, its network, secrets and proxy"

    let egress = plan $home sandbox-egress
    assert equal $egress.code 0 $egress.err
    assert ("name claude-sandbox-egress" in $egress.lines)
    assert ("--network=neomoon-box-sandbox" in $egress.lines)
    assert ("--network=podman" in $egress.lines)
    assert ("--entrypoint=/usr/bin/env" in $egress.lines)
    assert equal ($egress.lines | skip until {|l| $l == "[cmd]" } | skip 1 | take 6) [python3 -I $"($entry)/egress" example.com "*.example.com" "[health]"]
    assert ($egress.lines | where $it =~ '^--volume=' | all {|l| $l =~ 'claude-nix:/nix:ro$|/box:ro$|/run/box/state:rw$' })
    assert ($"--volume=($home)/claude/.services/app/state:/run/box/state:rw" in $egress.lines)
    assert ("EGRESS_LOG=/run/box/state/egress.log" in $egress.lines)
    assert ($egress.lines | any {|l| $l starts-with "EGRESS_DNS=" })
    assert not ($egress.lines | any {|l| $l starts-with "--dns=" })
    print "ok   the proxy container has both networks, the patterns, resolvers, /nix, its script and the box log dir"

    let bare = plan $home bare
    assert equal $bare.code 0 $bare.err
    assert ($bare.lines | where $it =~ 'PROXY' | is-empty)
    assert ((plan $home bare-egress).code != 0)
    print "ok   a box without egress has no proxy variables and no proxy container"

    let manager = plan $home manager
    assert ($manager.lines | where $it =~ '^(network |--network)' | is-empty)
    assert ("--volume=claude-nix:/nix" in $manager.lines)
    print "ok   other roles' plans are unchanged by boxes"

    # host-local role files reach the containers one at a time, links resolved: home-manager links
    # them into the host's store, which a container has not (input disabled on the remotes)
    let real = $home | path join store-copy.json
    {seat: {kind: box}, box: {release: /r, program: p}} | to json | save $real
    ^ln -s $real ($home | path join .config neomoon roles linked.json)
    let mgr = plan $home manager
    let linked = $mgr.lines | where $it =~ '/linked\.json:ro$'
    assert (($linked | length) == 1 and ($linked.0 | str starts-with $"--volume=($real):")) ($linked | str join "\n")
    assert ($mgr.lines | where $it =~ '-roles:ro$' | is-empty) "no directory mount"
    print "ok   host-local role files are mounted one by one with links resolved"

    rm -rf $home
}
