# The Wayland socket the containers get, wayland-0 in the directory they mount at
# /run/claude-wayland.d. It is never the compositor's own socket: a client of that one may bind the
# virtual pointer and keyboard, screen copy and the other privileged protocols, so a program in a
# container could make input (hold Allow on a host prompt) and read the screen. It is a socket the
# compositor listens on as a security context (wp_security_context_v1, sandbox engine "podman"),
# made by core/neomoon-wayland in the user unit neomoon-wayland: the compositor hides those
# protocols from whoever connects there. A compositor without the protocol gives no socket at all,
# unless the host config says `wayland_unfiltered: true`, which hard-links the compositor's socket
# as before.
use std/log
use hostcfg.nu
use need.nu

const UNIT = "neomoon-wayland"

def unit-file []: nothing -> path {
    ($env.XDG_CONFIG_HOME? | default ($env.HOME | path join .config)) | path join systemd user $"($UNIT).service"
}

def --wrapped systemctl-ok [...args: string]: nothing -> bool { (^systemctl --user ...$args | complete).exit_code == 0 }

def inode [file: path]: nothing -> any { try { ls -lD $file | get 0.inode } catch { null } }

# The helper's path, taken from the flake's deps when it is not installed (built again when an
# older deps lacks it); null when there is none
def --env helper []: nothing -> any {
    if (which neomoon-wayland | is-empty) and (which nix | is-not-empty) {
        try { need neomoon-wayland } catch { try { need refresh; need neomoon-wayland } catch { } }
    }
    which neomoon-wayland | get -o 0.path
}

# The compositor's own socket, hard-linked (same tmpfs, so the link works): a link, not a file
# mount, so a launch from a later login can point it at that session's socket
def unfiltered [socket: path, target: path] {
    let file = unit-file
    if ($file | path exists) {
        systemctl-ok stop $UNIT | ignore
        rm -f $file
        systemctl-ok daemon-reload | ignore
    }
    # already linked to this socket: renaming a hard link over itself is an error in nu's mv
    if (inode $target) == (inode $socket) { return }
    log warning "wayland_unfiltered is set: the containers get the compositor's own Wayland socket, whose clients can make input and read the screen"
    let partial = $"($target).($nu.pid)"
    let r = ^ln -f $socket $partial | complete
    if $r.exit_code != 0 { log warning $"cannot link the Wayland socket to ($target): ($r.stderr | str trim)"; return }
    ^mv -f $partial $target
}

# The unit that listens on `target` for the compositor of `socket`. It restarts itself for as long
# as that compositor can come back (its exit, a crash), and stays down on exit 3: no protocol.
def unit-text [bin: path, socket: path, target: path]: nothing -> string {
    [
        "[Unit]"
        "Description=Neomoon's filtered Wayland socket for the containers (wp_security_context_v1)"
        "StartLimitIntervalSec=0"
        ""
        "[Service]"
        $"Environment=WAYLAND_DISPLAY=($socket)"
        $"ExecStartPre=/usr/bin/env rm -f ($target)"
        $"ExecStart=($bin) serve ($target)"
        $"ExecStopPost=/usr/bin/env rm -f ($target)"
        "Restart=always"
        "RestartSec=2"
        "RestartPreventExitStatus=3"
        ""
    ] | str join "\n"
}

def --env filtered [socket: path, target: path] {
    let optout = "`wayland_unfiltered: true` in the host config hands them the compositor's own socket instead, with which a container can make input and read the screen"
    let bin = helper
    if $bin == null {
        rm -f $target
        log warning $"no Wayland socket for the containers: neomoon-wayland is not installed \(the flake's deps package has it). ($optout)"
        return
    }
    let file = unit-file
    let want = unit-text $bin $socket $target
    let stale = not ($file | path exists) or (open --raw $file) != $want
    if $stale {
        log debug $"Installing ($UNIT), its compositor or socket changed"
        mkdir ($file | path dirname)
        $want | save -f $file
        systemctl-ok daemon-reload | ignore
    }
    # A target that is the compositor's own socket is a link an older launcher left
    let listening = (systemctl-ok is-active --quiet $UNIT) and ($target | path exists) and (inode $target) != (inode $socket)
    if $stale or not $listening {
        systemctl-ok reset-failed $UNIT | ignore
        systemctl-ok restart $UNIT | ignore
        for _ in 1..50 {
            if ($target | path exists) or (systemctl-ok is-failed --quiet $UNIT) { break }
            sleep 100ms
        }
    }
    if ($target | path exists) and (inode $target) != (inode $socket) { return }
    # Fail closed: no socket rather than the compositor's own
    rm -f $target
    let status = ^systemctl --user show --property=ExecMainStatus --value $UNIT | complete | get stdout | str trim
    let why = if $status == "3" { "the compositor has no wp_security_context_manager_v1" } else { $"($UNIT) did not come up \(journalctl --user -u ($UNIT))" }
    log warning $"no Wayland socket for the containers: ($why). ($optout)"
}

# Puts the containers' socket for the compositor's `socket` at <dir>/wayland-0
export def --env relink [socket: path, dir: path] {
    let target = $dir | path join wayland-0
    if (hostcfg value wayland_unfiltered false) { unfiltered $socket $target } else { filtered $socket $target }
}
