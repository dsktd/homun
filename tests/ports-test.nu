#!/usr/bin/env nu
# The port relays' health (`nu tests/ports-test.nu`): lib/ports.nu against stand-ins for systemctl,
# systemd-run, podman and claude-ns. `heal` starts again a relay that died, one started for an
# earlier start of the container and one whose host port has no listener, and leaves a healthy one
# alone; `list` names the state; opening and closing a relay never runs a podman command that
# stops, starts or removes a container.

use std/assert

const REPO = path self | path expand | path dirname | path dirname
const LIB = $REPO | path join lib ports.nu
const HOST = $REPO | path join bin neom-host

# A unit is the file state/<unit>.service holding its description; the container's PID is state/pid
const FAKE = '#!/bin/sh
echo "$(basename "$0") $*" >> "$FAKE_LOG"
case "$(basename "$0")" in
    podman) [ "$1" = inspect ] || exit 0; cat "$FAKE_STATE/pid" 2>/dev/null || { echo "no such container" >&2; exit 125; } ;;
    systemd-run)
        for a in "$@"; do
            case "$a" in --unit=*) unit=${a#--unit=} ;; --description=*) text=${a#--description=} ;; esac
        done
        echo "$text" > "$FAKE_STATE/$unit.service" ;;
    systemctl)
        for last; do :; done
        case "$2" in
            is-active) [ -e "$FAKE_STATE/$last" ] || exit 1 ;;
            show) cat "$FAKE_STATE/$last" 2>/dev/null ;;
            stop) rm -f "$FAKE_STATE/$last" ;;
        esac ;;
esac
exit 0
'

def sandbox []: nothing -> record {
    let dir = mktemp -d --suffix -ports-test
    mkdir ($dir | path join bin) ($dir | path join state) ($dir | path join net)
    for name in [podman systemd-run systemctl claude-ns] {
        $FAKE | save ($dir | path join bin $name)
        chmod +x ($dir | path join bin $name)
    }
    {ports: [{host: 8443, container: 8443, scope: lan}]} | to json | save ($dir | path join config.json)
    "100\n" | save ($dir | path join state pid)
    {
        dir: $dir
        env: {
            HOME: ($dir | path join home)
            PATH: ($env.PATH | prepend ($dir | path join bin))
            NEOMOON_CONFIG: ($dir | path join config.json)
            NEOMOON_TOML: ($dir | path join homun.toml)
            NEOMOON_CONTAINERENV: ($dir | path join not-a-container)
            NEOMOON_FLAKE: "1"
            NEOMOON_PROC_NET: ($dir | path join net)
            FAKE_LOG: ($dir | path join calls.log)
            FAKE_STATE: ($dir | path join state)
        }
    }
}

# The host's listening tcp sockets, as /proc/net/tcp shows them
def listen [sb: record, ...ports: int] {
    let rows = $ports | enumerate | each {|p|
        $"   ($p.index): 00000000:($p.item | format number | get upperhex | str replace '0x' '' | fill -a r -c '0' -w 4) 00000000:0000 0A 00000000:00000000 00:00000000 00000000  1000        0 1 1 0000000000000000 100 0 0 10 0"
    }
    ["  sl  local_address rem_address   st tx_queue rx_queue tr tm->when retrnsmt   uid  timeout inode" ...$rows] | str join "\n" | save -f ($sb.env.NEOMOON_PROC_NET | path join tcp)
}

def ports [sb: record, code: string]: nothing -> any {
    let r = with-env $sb.env { ^nu -c $"use ($LIB); ($code) | to json" | complete }
    assert equal $r.exit_code 0 $r.stderr
    $r.stdout | from json
}

def calls [sb: record, tool: string]: nothing -> list<string> {
    if ($sb.env.FAKE_LOG | path exists) { open --raw $sb.env.FAKE_LOG | lines | where {|l| $l | str starts-with $"($tool) " } } else { [] }
}

def state-of [sb: record, spec: string]: nothing -> string {
    ports $sb "ports list claude-manager" | where spec == $spec | get 0.state
}

const UNIT = "claude-port-in-tcp-8443-8443.service"

def main [] {
    let sb = sandbox
    let unit = $sb.env.FAKE_STATE | path join $UNIT

    listen $sb 8443
    assert equal (ports $sb "ports heal claude-manager") ["8443:8443/tcp: not running"]
    assert str contains (open --raw $unit) "on 0.0.0.0 pid 100"
    assert equal (ports $sb "ports heal claude-manager") []
    assert equal (state-of $sb "8443:8443/tcp") "listening"
    assert equal (calls $sb systemd-run | length) 1
    print "ok   heal starts a declared relay that is not running, then leaves it alone"

    # What `podman start` by the supervisor leaves: the container has a new PID, the relay the old one
    "200\n" | save -f ($sb.env.FAKE_STATE | path join pid)
    assert str contains (state-of $sb "8443:8443/tcp") "down: started for an earlier container start"
    assert equal (ports $sb "ports heal claude-manager") ["8443:8443/tcp: started for an earlier container start"]
    assert str contains (open --raw $unit) "pid 200"
    print "ok   heal restarts a relay left behind by a new start of the container"

    listen $sb 8080
    assert equal (state-of $sb "8443:8443/tcp") "down: not listening"
    assert equal (ports $sb "ports heal claude-manager") ["8443:8443/tcp: not listening"]
    listen $sb 8080 8443
    assert equal (ports $sb "ports heal claude-manager") []
    print "ok   heal restarts an active relay whose host port has no listener"

    rm ($sb.env.NEOMOON_PROC_NET | path join tcp)
    assert equal (ports $sb "ports heal claude-manager") []
    assert equal (state-of $sb "8443:8443/tcp") "listening"
    print "ok   an unreadable /proc/net does not count as a relay that is down"

    rm ($sb.env.FAKE_STATE | path join pid)
    let before = calls $sb systemd-run | length
    assert equal (ports $sb "ports heal claude-manager") []
    assert equal (calls $sb systemd-run | length) $before
    assert equal (state-of $sb "8443:8443/tcp") "active"
    print "ok   heal does nothing while the container is stopped"

    "200\n" | save -f ($sb.env.FAKE_STATE | path join pid)
    listen $sb 8443 9000
    ports $sb "ports open claude-manager 9000 container host; ports close 9000 container; []" | ignore
    let podman = calls $sb podman
    assert ($podman | all {|c| $c | str starts-with "podman inspect " }) ($podman | str join "\n")
    print "ok   opening and closing a relay only inspects the container"

    # The host service's tick: says what it healed once, not every tick
    let fn = open --raw $HOST | lines
    assert ($fn | any {|l| $l | str trim | $in == "heal-ports" }) "the supervise tick does not heal the ports"
    print "ok   the host service heals the ports on its supervise tick"

    rm -rf $sb.dir
}
