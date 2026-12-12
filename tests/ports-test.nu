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
        [ "$unit" = "$FAKE_FAIL" ] && { echo "Unit $unit was already loaded" >&2; exit 1; }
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
    for name in [podman systemd-run systemctl claude-ns pkill] {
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

const UNIT = "claude-port-claude-manager-in-tcp-8443-8443.service"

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
    ports $sb "ports open-port claude-manager 9000 container host; ports close 9000 container; []" | ignore
    let podman = calls $sb podman
    assert ($podman | all {|c| $c | str starts-with "podman inspect " }) ($podman | str join "\n")
    print "ok   opening and closing a relay only inspects the container"

    # Tracker #323: stopping a relay's unit killed its whole cgroup, which can hold the container's
    # helpers. The unit kills only its main process and the relay is ended by its command line.
    assert ((calls $sb systemd-run) | all {|c| $c | str contains "--property=KillMode=process" })
    let before = calls $sb pkill | length
    ports $sb "ports close 9000 container; []" | ignore
    let pk = calls $sb pkill
    assert equal ($pk | length) ($before + 1)
    assert str contains ($pk | last) "claude-ns relay 200 inbound tcp 9000 9000"
    print "ok   closing a relay never kills its unit's whole cgroup"

    # The host service's tick: says what it healed once, not every tick
    let fn = open --raw $HOST | lines
    assert ($fn | any {|l| $l | str trim | $in == "heal-ports" }) "the supervise tick does not heal the ports"
    print "ok   the host service heals the ports on its supervise tick"

    # Tracker dsktd/homun-inbox#23: relays are per container; one failing relay does not stop the rest
    {ports: [{host: 8443, container: 8443, scope: lan} {host: 5000, container: 5000, from: host} {host: 5001, container: 5001, from: host}]} | to json | save -f ($sb.dir | path join config.json)
    let calls = calls $sb systemd-run | length
    let healed = ports $sb "ports heal homun-role"
    assert equal $healed ["5000:5000/tcp: not running" "5001:5001/tcp: not running"]
    assert equal (calls $sb systemd-run | length) ($calls + 2)
    assert (($sb.env.FAKE_STATE | path join "claude-port-homun-role-out-tcp-5000-5000.service") | path exists)
    assert (($sb.env.FAKE_STATE | path join "claude-port-homun-role-in-tcp-8443-8443.service") | path exists | $in == false)
    assert equal (ports $sb "ports heal claude-manager" | length) 2
    ports $sb "ports reset homun-role; []" | ignore
    assert (($sb.env.FAKE_STATE | path join "claude-port-homun-role-out-tcp-5000-5000.service") | path exists | $in == false)
    assert (($sb.env.FAKE_STATE | path join "claude-port-claude-manager-out-tcp-5000-5000.service") | path exists)
    assert str contains (calls $sb pkill | last) "claude-ns relay 200 outbound tcp 5001 5001"
    with-env {FAKE_FAIL: "claude-port-homun-role-out-tcp-5000-5000"} {
        rm ($sb.env.FAKE_STATE | path join "claude-port-homun-role-out-tcp-5000-5000.service") ($sb.env.FAKE_STATE | path join "claude-port-homun-role-out-tcp-5001-5001.service") -f
        let r = ports ($sb | update env {|e| $e.env | merge {FAKE_FAIL: "claude-port-homun-role-out-tcp-5000-5000"}}) "ports heal homun-role"
        assert equal ($r | length) 2
        assert str contains $r.0 "5000:5000/tcp: failed: Unit"
        assert equal $r.1 "5001:5001/tcp: not running"
    }
    print "ok   outbound relays are per container, inbound ones stay with the manager, reset leaves the other container alone"

    # A box (seat kind box) gets the `from host` relays of its box.host_ports only
    let roles = $sb.env.HOME | path join .config neomoon roles
    mkdir $roles
    {seat: {kind: box, name: claude-sandbox}, box: {host_ports: [5001]}} | to json | save -f ($roles | path join sandbox.json)
    {ports: [{host: 8443, container: 8443, scope: lan} {host: 5000, container: 5000, from: host} {host: 5001, container: 5001, from: host}]} | to json | save -f ($sb.dir | path join config.json)
    assert equal (ports $sb "ports live" | where $it == claude-sandbox) [claude-sandbox]
    assert equal (ports $sb "ports heal claude-sandbox") ["5001:5001/tcp: not running"]
    assert (($sb.env.FAKE_STATE | path join "claude-port-claude-sandbox-out-tcp-5001-5001.service") | path exists)
    assert (($sb.env.FAKE_STATE | path join "claude-port-claude-sandbox-out-tcp-5000-5000.service") | path exists | $in == false)
    assert (($sb.env.FAKE_STATE | path join "claude-port-claude-sandbox-in-tcp-8443-8443.service") | path exists | $in == false)
    print "ok   a box gets the outbound relays of its host_ports and no others"

    rm -rf $sb.dir
}
