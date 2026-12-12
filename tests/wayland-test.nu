#!/usr/bin/env nu
# The containers' Wayland socket (`nu tests/wayland-test.nu`): lib/wayland.nu against a stand-in
# for systemctl. The socket is the filtered one of the neomoon-wayland unit; a link to the
# compositor's own socket that an older launcher left is replaced; without the protocol, the
# helper or a unit that comes up there is no socket at all; only `wayland_unfiltered` links the
# compositor's own. core/neomoon-wayland itself is tests/wayland-context-test.sh.

use std/assert

const REPO = path self | path expand | path dirname | path dirname
const LIB = $REPO | path join lib wayland.nu

# `restart` does what the unit would: ExecStartPre removes the target, then $FAKE_STATE/mode says
# whether the helper listens (ok), exits 3 (none) or never comes up (down)
const FAKE = '#!/bin/sh
echo "$(basename "$0") $*" >> "$FAKE_LOG"
unit=$XDG_CONFIG_HOME/systemd/user/neomoon-wayland.service
mode=$(cat "$FAKE_STATE/mode")
case "$2" in
    restart)
        target=$(sed -n "s/^ExecStart=.* serve //p" "$unit")
        rm -f "$target" "$FAKE_STATE/active"
        [ "$mode" = ok ] && : > "$target" && : > "$FAKE_STATE/active" ;;
    stop) rm -f "$FAKE_STATE/active" ;;
    is-active) [ -e "$FAKE_STATE/active" ] || exit 1 ;;
    is-failed) [ "$mode" = none ] || exit 1 ;;
    show) [ "$mode" = none ] && echo 3 || echo 0 ;;
esac
exit 0
'

def sandbox []: nothing -> record {
    let dir = mktemp -d --suffix -wayland-test
    for d in [bin helper state runtime ctx] { mkdir ($dir | path join $d) }
    $FAKE | save ($dir | path join bin systemctl)
    "#!/bin/sh\n" | save ($dir | path join helper neomoon-wayland)
    chmod +x ($dir | path join bin systemctl) ($dir | path join helper neomoon-wayland)
    "ok" | save ($dir | path join state mode)
    "{}" | save ($dir | path join config.json)
    touch ($dir | path join runtime wayland-1)
    {
        dir: $dir
        socket: ($dir | path join runtime wayland-1)
        target: ($dir | path join ctx wayland-0)
        unit: ($dir | path join xdg-config systemd user neomoon-wayland.service)
        env: {
            HOME: ($dir | path join home)
            XDG_CONFIG_HOME: ($dir | path join xdg-config)
            PATH: ($env.PATH | prepend [($dir | path join bin) ($dir | path join helper)])
            NEOMOON_CONFIG: ($dir | path join config.json)
            NEOMOON_CONTAINERENV: ($dir | path join not-a-container)
            NEOMOON_FLAKE: "1"
            FAKE_LOG: ($dir | path join calls.log)
            FAKE_STATE: ($dir | path join state)
        }
    }
}

# One relink; returns what it logged
def relink [sb: record, --no-helper]: nothing -> string {
    let env_ = if $no_helper { $sb.env | update PATH {|e| $e.PATH | where $it != ($sb.dir | path join helper) } } else { $sb.env }
    let r = with-env $env_ { ^nu -c $"use ($LIB); wayland relink ($sb.socket) ($sb.dir | path join ctx)" | complete }
    assert equal $r.exit_code 0 $r.stderr
    $r.stderr
}

def mode [sb: record, mode: string] { $mode | save -f ($sb.env.FAKE_STATE | path join mode) }
def restarts [sb: record]: nothing -> int { open --raw $sb.env.FAKE_LOG | lines | where $it =~ ' restart ' | length }
def raw-link [sb: record] { ^ln -f $sb.socket $sb.target }
def inode [file: path]: nothing -> int { ls -lD $file | get 0.inode }

def main [] {
    let sb = sandbox

    assert equal (relink $sb) ""
    let unit = open --raw $sb.unit
    assert str contains $unit $"Environment=WAYLAND_DISPLAY=($sb.socket)"
    assert str contains $unit $"ExecStart=($sb.dir | path join helper neomoon-wayland) serve ($sb.target)"
    assert str contains $unit "RestartPreventExitStatus=3"
    assert ($sb.target | path exists)
    assert not equal (inode $sb.target) (inode $sb.socket)
    print "ok   the socket is the unit's, not the compositor's"

    relink $sb | ignore
    assert equal (restarts $sb) 1
    print "ok   a second launch leaves a listening unit alone"

    raw-link $sb
    assert equal (relink $sb) ""
    assert not equal (inode $sb.target) (inode $sb.socket)
    assert equal (restarts $sb) 2
    print "ok   an older launcher's link to the compositor's socket is replaced"

    touch ($sb.dir | path join runtime wayland-2)
    let moved = $sb | update socket ($sb.dir | path join runtime wayland-2)
    relink $moved | ignore
    assert str contains (open --raw $sb.unit) "runtime/wayland-2"
    assert equal (restarts $sb) 3
    print "ok   another compositor socket rewrites and restarts the unit"

    for case in [[none "no wp_security_context_manager_v1"] [down "did not come up"]] {
        mode $sb $case.0
        raw-link $sb
        let said = relink $sb
        assert not ($sb.target | path exists) $"a socket with the unit ($case.0)"
        assert str contains $said $case.1
        assert str contains $said "wayland_unfiltered"
    }
    print "ok   no protocol, or a unit that stays down: no socket, and the log says why"

    mode $sb ok
    raw-link $sb
    let said = relink $sb --no-helper
    assert not ($sb.target | path exists)
    assert str contains $said "not installed"
    print "ok   no helper: no socket"

    relink $sb | ignore
    {wayland_unfiltered: true} | to json | save -f $sb.env.NEOMOON_CONFIG
    let said = relink $sb
    assert equal (inode $sb.target) (inode $sb.socket)
    assert not ($sb.unit | path exists)
    assert str contains $said "wayland_unfiltered is set"
    assert equal (relink $sb) ""
    print "ok   wayland_unfiltered links the compositor's own socket and retires the unit"

    rm -rf $sb.dir
}
