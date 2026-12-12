#!/usr/bin/env nu
# Launcher for the Manager container. Host-only subcommands refuse to run where
# /run/.containerenv exists; NEOMOON_CONTAINERENV points them at another
# marker file (the test suite uses it to run inside the container).

use std/log

const SELF: string = path self | path expand
const SCRIPT_DIR: string = $SELF | path dirname
const LIB = $SCRIPT_DIR | path join lib

use ($LIB | path join busy.nu)
use ($LIB | path join env2.nu)
use ($LIB | path join clone.nu)
use ($LIB | path join hostcfg.nu)
use ($LIB | path join live.nu)
use ($LIB | path join homuncfg.nu)
use ($LIB | path join migrate.nu)
use ($LIB | path join mounts.nu)
use ($LIB | path join need.nu)
use ($LIB | path join pin.nu)
use ($LIB | path join request.nu)
use ($LIB | path join roll.nu)
use ($LIB | path join ports.nu)
use ($LIB | path join report.nu)
use ($LIB | path join roles.nu)
use ($LIB | path join store.nu)
use ($LIB | path join wayland.nu)

const NAME = "claude-manager"
const MECHANIC = "claude-mechanic"
const EDITOR = "claude-emacs"
const EDITOR_B = "claude-emacs-b"
const IMAGE = "claude"
const SCRATCH = "/tmp/claude-0"

def root []: nothing -> path { $env.HOME | path join claude }

def state []: nothing -> path { $env.HOME | path join .local share claude }

def config []: nothing -> path { $env.HOME | path join .config claude }

# Host config key neomoon.config (the old key cockpit.config is still read): a key of Neomoon's
# own, neomoon.config the directory of the user's own Emacs configuration, neomoon.neomacs
# whether Neomacs runs too. The new key wins when both are set.
def neomoon-key [name: string]: nothing -> any {
    let cfg = hostcfg load
    let read = {|section| $cfg | get -o $section | default {} | get -o $name }
    do $read neomoon | default (do $read cockpit)
}

# The directory of the user's own Emacs configuration, or null
def neomoon-config []: nothing -> any {
    let dir = neomoon-key config
    if $dir == null { null } else { $dir | path expand --no-symlink }
}

# The containers, one role each, built from the role manifests (lib/roles.nu): `state` is the
# root of that role's own Claude state, `notify` and `wayland` say which host sockets it gets;
# what else its container sees is in `shape`.
def role-containers []: nothing -> record {
    roles seated | reduce -f {} {|r, acc|
        let access = $r.manifest.access? | default {}
        $acc | insert $r.role {
            name: $r.name, role: $r.role, kind: $r.kind, state: (if $r.state == "" { state } else { state | path join $r.state })
            notify: ($access.notify? | default false), wayland: ($access.wayland? | default false), manifest: $r.manifest
        }
    }
}

# The primary role's container: the one a bare `homun` attaches to
def manager []: nothing -> record { role-containers | get $roles.PRIMARY }

# Neomoon's editor: not a role (no session, no manifest). Its container runs the `emacs` service
# (container/emacs-container.sh) on the host's Wayland socket and is always started with the
# primary's. `editor` is its object and what CLAUDE_ROLE says inside it. Slot b of Neomacs
# (claude-neomacs-b) has a container of its own, `editor-b` here (CLAUDE_ROLE is `editor` inside
# too, with NEOMOON_SLOT=b): the same plan as slot a's, a function of the slot.
def editor [slot: string = a]: nothing -> record {
    let b = $slot == b
    {name: (if $b { $EDITOR_B } else { $EDITOR }), role: (if $b { "editor-b" } else { "editor" }), slot: $slot, state: (state | path join emacs), notify: true, wayland: true, cockpit: true, cmd: [sh /opt/homun/emacs-container.sh]}
}

# The containers next to the primary's, by their `neom <object>`: the editor (slot a, then b), then every other role's
def side-roles []: nothing -> record { {editor: (editor), editor-b: (editor b)} | merge (role-containers | reject $roles.PRIMARY) }

# Left by `homun <role> enable` (host-only config, never mounted): while it exists a bare
# `homun` and `container restart` also take care of that role's container
def role-marker [role: string]: nothing -> path { roles marker $role }

# Slot a's container is always on; b's unless its service carries a `disabled` marker (it follows a's, emacs-container.sh)
def role-enabled [role: string]: nothing -> bool {
    if $role == editor-b { not (root | path join .services claude-neomacs-b disabled | path exists) } else { $role == editor or (roles enabled $role) }
}


# The side roles that are enabled, in their fixed order
def enabled-roles []: nothing -> list<record> { side-roles | values | where {|r| role-enabled $r.role } }

# The editor containers that are enabled: slot a's, then b's
def editors []: nothing -> list<record> { enabled-roles | where role in [editor editor-b] }

# The slot `editor use` names (a for gnu or nothing): its container is the active one, the other the idle one
def active-slot []: nothing -> string {
    if (try { open --raw (root | path join .services editor use) | str trim } catch { "" }) == b { "b" } else { "a" }
}

# The host service (systemd/neomoon-host.service, bin/neom-host): the one user unit that answers the
# containers' requests, supervises the role containers and follows the pin, with this checkout
# and the tools' directories filled in, under ~/.config/systemd/user
const HOST_UNIT = "neomoon-host.service"

def unit-dir []: nothing -> path { ($env.XDG_CONFIG_HOME? | default ($env.HOME | path join .config)) | path join systemd user }

# A unit's name before the rename (nix/old-units.json), for its Conflicts=
def unit-old [unit: string]: nothing -> string { open ($SCRIPT_DIR | path join nix old-units.json) | get $unit }

# PATH for a user unit: the directories of the tools this launch found, then the usual ones
def unit-path []: nothing -> string {
    let tools = [nu podman git notify-send nix] | each {|t| which $t | get -o 0.path } | compact | path dirname
    $tools | append [($env.HOME | path join .local bin) ($env.HOME | path join .nix-profile bin) /run/current-system/sw/bin /usr/local/bin /usr/bin /bin] | uniq | str join ":"
}

# Copy systemd/<file> into the unit directory with @WRAPPER@, @PATH@ and @CONFLICTS@ filled in
def unit-render [file: string] {
    mkdir (unit-dir)
    open --raw ($SCRIPT_DIR | path join systemd $file)
    | str replace -a "@WRAPPER@" $SCRIPT_DIR | str replace -a "@PATH@" (unit-path)
    | str replace -a "@CONFLICTS@" (unit-old $file)
    | save -f (unit-dir | path join $file)
}

def host-unit-add [] {
    unit-render $HOST_UNIT
    systemctl --user daemon-reload
    systemctl --user enable $HOST_UNIT
    systemctl --user restart $HOST_UNIT
    log info $"($HOST_UNIT) answers the containers' requests, checks the role containers every 30 s and follows the pin; `neom host show` prints its state, `journalctl --user -u neomoon-host` its log"
}

def host-unit-del [] {
    systemctl --user disable --now $HOST_UNIT | complete | ignore
    rm -f (unit-dir | path join $HOST_UNIT)
    systemctl --user daemon-reload
}

def host-unit-show []: nothing -> record {
    let state = {|verb| systemctl --user $verb $HOST_UNIT | complete | get stdout | str trim }
    let file = unit-dir | path join $HOST_UNIT
    {
        unit: $HOST_UNIT
        installed: ($file | path exists)
        enabled: (do $state is-enabled)
        active: (do $state is-active)
        exec: (if ($file | path exists) { open --raw $file | lines | where ($it | str starts-with "ExecStart=") | first | str substring 10.. } else { null })
    }
}

# neomoon.service (systemd/neomoon.service): the one owner of the container,
# outside any graphical session, so logging out of Niri ends only the clients. While its unit
# file exists, every launch that would create the session starts the unit instead and attaches.
const SERVICE_UNIT = "neomoon.service"

def service-file []: nothing -> path { unit-dir | path join $SERVICE_UNIT }

def service-installed []: nothing -> bool { service-file | path exists }

def service-add [] {
    unit-render $SERVICE_UNIT
    systemctl --user daemon-reload
    systemctl --user enable $SERVICE_UNIT
    log info $"($SERVICE_UNIT) installed and enabled; `systemctl --user start ($SERVICE_UNIT)` or a bare `neom` starts it"
}

def service-del [] {
    systemctl --user disable $SERVICE_UNIT | complete | ignore
    rm -f (service-file)
    systemctl --user daemon-reload
    log info $"($SERVICE_UNIT) removed; a running container stays until `neom container restart` or a logout"
}

def service-show []: nothing -> record {
    let state = {|verb| systemctl --user $verb $SERVICE_UNIT | complete | get stdout | str trim }
    let linger = loginctl show-user $env.USER --property=Linger --value | complete | get stdout | str trim
    {installed: (service-installed), enabled: (do $state is-enabled), active: (do $state is-active), linger: ($linger == yes)}
}

# The host half of allowing a permission request (docs/ask-sign.md), for a host without the
# home-manager module, which installs the same two units: neomoon-ask.service (askd, the verifier
# the permission hook asks) and neomoon-sign.service (the popup, `neom sign watch`)
const ALLOW_UNITS = [neomoon-ask.service neomoon-sign.service]

def --env allow-add [] {
    # an older deps link has no neomoon-askd: build it again, once
    try { need neomoon-askd neomoon-sign } catch { need refresh; need neomoon-askd neomoon-sign }
    let askd = which neomoon-askd | get 0.path
    let sign = which neomoon-sign | get 0.path
    mkdir (unit-dir)
    for unit in $ALLOW_UNITS {
        open --raw ($SCRIPT_DIR | path join systemd $unit)
        | str replace -a "@ASKD@" $askd | str replace -a "@SIGN@" $sign
        | save -f (unit-dir | path join $unit)
    }
    systemctl --user daemon-reload
    systemctl --user enable ...$ALLOW_UNITS
    systemctl --user restart ...$ALLOW_UNITS
    log info "neomoon-ask and neomoon-sign installed and started; `neom container restart` gives the manager's container askd's socket, and `neom doctor` (the row \"Allow verifier\") says whether its hook reaches it"
}

def allow-del [] {
    systemctl --user disable --now ...$ALLOW_UNITS | complete | ignore
    for unit in $ALLOW_UNITS { rm -f (unit-dir | path join $unit) }
    systemctl --user daemon-reload
    log info "neomoon-ask and neomoon-sign removed: permission requests are allowed at the terminal prompt only"
}

def allow-show []: nothing -> table {
    $ALLOW_UNITS | each {|unit|
        let state = {|verb| systemctl --user $verb $unit | complete | get stdout | str trim }
        {unit: $unit, installed: (unit-dir | path join $unit | path exists), enabled: (do $state is-enabled), active: (do $state is-active)}
    }
}

# Make sure the unit's container runs: start the unit, or restart it when the container is gone
# (RemainAfterExit keeps the unit active after a crash)
def --env service-up [fresh: bool] {
    let verb = if $fresh or not (is-running) { "restart" } else { "start" }
    let r = ^systemctl --user $verb $SERVICE_UNIT | complete
    if $r.exit_code != 0 {
        error make {msg: $"systemctl --user ($verb) ($SERVICE_UNIT) failed; see `journalctl --user -u ($SERVICE_UNIT)`\n($r.stderr | str trim)"}
    }
}

# The directory the containers mount at /run/claude-wayland.d, holding their Wayland socket as
# wayland-0: the directory, not the socket, so a launch from a later graphical login (or a
# compositor that came back) can put that session's socket there while the container keeps
# running. The socket is a filtered one, never the compositor's own (lib/wayland.nu).
def wayland-dir []: nothing -> path {
    let dir = runtime-dir | path join claude-wayland.d
    mkdir $dir
    $dir
}

def --env wayland-relink [] {
    let socket = wayland-socket
    if $socket == null { return }
    wayland relink $socket (wayland-dir)
}

# The running containers that see another inode than the host's current Wayland socket: their bind
# mount of wayland-dir keeps pointing at the old directory if that was deleted and recreated (a
# reboot wipes the runtime dir), and then only a recreate fixes it
def wayland-stale []: nothing -> list<string> {
    let host = wayland-dir | path join wayland-0
    if not ($host | path exists) { return [] }
    let inode = ls -l $host | get 0.inode | into string
    [$NAME $EDITOR $EDITOR_B] | where {|name|
        let seen = ^timeout 5 podman exec $name stat -L -c %i /run/claude-wayland.d/wayland-0 | complete
        $seen.exit_code == 0 and ($seen.stdout | str trim) != $inode
    }
}

# Waits up to 10 s for the host's Wayland socket, so the editor never starts without a seat
def wayland-await [] {
    for _ in 1..10 {
        wayland-relink
        if (wayland-socket) != null { return }
        sleep 1sec
    }
    log warning "no working Wayland seat after 10 s: the editor starts without a display"
}

# Before a frame: a stale editor mount is fixed by recreating the editor container, with one line
# instead of an error
def --env wayland-heal [] {
    wayland-await
    let stale = wayland-stale
    for e in (editors | where name in $stale) {
        print $"($e.name) saw a stale Wayland socket \(the compositor restarted): recreating it"
        stop-container $e.name
        ensure-container (side-plan $e (ensure-notify-proxy))
    }
}

# Re-links the socket on every attach, then warns about a container that sees a stale one
def wayland-link [] {
    wayland-relink
    for name in (wayland-stale) {
        log warning $"($name) sees a stale Wayland socket \(its mount predates this login): run `neom container restart` to refresh it"
    }
}

# Relays every new Manager container gets: the proxy service's port (container/services/proxy/env)
const DEFAULT_PORTS = ["8080"]

# Left by `just snap-enable`: a snapshot of ~/claude is taken before every container recreate
def snapshots-marker []: nothing -> path { config | path join snapshots }

const DEFAULT_CPUSET = ""

# The Manager's CPU pinning: `~/.config/claude/cpuset` holds the list (an empty file means no pinning), absent means no pinning unless the host config sets `cpuset`
def cpuset []: nothing -> string {
    let f = config | path join cpuset
    if ($f | path exists) { open --raw $f | str trim } else { hostcfg value cpuset $DEFAULT_CPUSET }
}

def gpu-enabled []: nothing -> bool { (homuncfg read gpu false) or (hostcfg value gpu false) }

def kvm-enabled []: nothing -> bool { (homuncfg read kvm false) or (hostcfg value kvm false) }

# Per-user scratch for files that only matter while the session is up
def runtime-dir []: nothing -> path {
    let xdg = $env.XDG_RUNTIME_DIR? | default ""
    if not ($xdg | is-empty) { return $xdg }
    let dir = $"/tmp/homun-(id -u)"
    mkdir $dir
    $dir
}

def device-set [device: string, want: bool] {
    let was = if $device == gpu { gpu-enabled } else { kvm-enabled }
    homuncfg write $device $want
    let state = if $want { 'on' } else { 'off' }
    let note = if $was == $want { $"($device) was already ($state)" } else { $"($device) is now ($state)" }
    print $"($note); applies at the next container recreate \(`neom container restart` or the Recreate button in Emacs\)"
}

def host-only [] {
    if (hostcfg in-container) {
        log error 'This command only runs on the host, not inside a container'
        exit 1
    }
}

# The host's session bus address: DBUS_SESSION_BUS_ADDRESS, else the user bus socket
# ($XDG_RUNTIME_DIR/bus) when it exists, else null. A systemd unit (the host service, neomoon.service)
# has no DBUS_SESSION_BUS_ADDRESS of its own, and a container it planned without the bus lost the
# portal and notifications until a start from a desktop shell recreated it.
def host-bus []: nothing -> any {
    let runtime = $env.XDG_RUNTIME_DIR?
    if $env.DBUS_SESSION_BUS_ADDRESS? != null {
        $env.DBUS_SESSION_BUS_ADDRESS
    } else if $runtime != null and ($runtime | path join bus | path exists) {
        $"unix:path=($runtime | path join bus)"
    } else { null }
}

def --env ensure-notify-proxy []: nothing -> any {
    const UNIT = "claude-dbus-proxy"

    let runtime_dir = $env.XDG_RUNTIME_DIR?
    let bus = host-bus
    need xdg-dbus-proxy
    if $runtime_dir == null or $bus == null or (which xdg-dbus-proxy | is-empty) {
        log warning 'xdg-dbus-proxy or session bus unavailable, desktop notifications disabled'
        return null
    }

    # The socket lives in a directory of its own, and the container mounts the
    # directory: a mounted socket file would pin the inode of a proxy that died.
    let dir = $runtime_dir | path join homun-bus
    let socket = $dir | path join bus

    # Notifications: talk. The portal: see the name and call exactly
    # OpenURI on the portal object, so the container can ask the host to open a
    # URI with its default handler and nothing else (no OpenFile, no other
    # portal, no other method).
    let rules = [
        --talk=org.freedesktop.Notifications
        --see=org.freedesktop.portal.Desktop
        --call=org.freedesktop.portal.Desktop=org.freedesktop.portal.OpenURI.OpenURI@/org/freedesktop/portal/desktop
    ]

    # A real unit file, so systemd starts the bridge with the user session and restarts it when it
    # exits (the host bus went away, a crash): nothing polls it. A filter or socket that changed
    # rewrites the file and restarts the unit.
    let want = [
        "[Unit]"
        "Description=Neomoon bridge to the host session bus (xdg-dbus-proxy)"
        "Wants=dbus.socket"
        "After=dbus.socket"
        ""
        "[Service]"
        $"ExecStartPre=/usr/bin/env rm -f ($socket)"
        $"ExecStart=(which xdg-dbus-proxy | get 0.path) ($bus) ($socket) --filter ($rules | str join ' ')"
        "Restart=always"
        "RestartSec=1"
        ""
        "[Install]"
        "WantedBy=default.target"
        ""
    ] | str join "\n"
    let file = unit-dir | path join $'($UNIT).service'
    let stale = not ($file | path exists) or (open --raw $file) != $want
    if $stale {
        log debug $'Installing ($UNIT), its filter or socket changed'
        do { systemctl --user stop $UNIT } | complete | ignore
        do { systemctl --user reset-failed $UNIT } | complete | ignore
        mkdir (unit-dir)
        $want | save -f $file
        systemctl --user daemon-reload
    }
    mkdir $dir
    # enable is idempotent; --now starts a dead or never-started unit
    let active = (do { systemctl --user is-active --quiet $UNIT } | complete).exit_code == 0
    if $stale or not $active {
        log debug $'Starting ($UNIT)'
        systemctl --user enable --now $UNIT
        for _ in 1..50 {
            if ($socket | path exists) { break }
            sleep 100ms
        }
    }

    if ($socket | path exists) { $dir } else {
        log warning $'($UNIT) failed to create ($socket), desktop notifications disabled'
        null
    }
}

# The compositor's own Wayland socket on the host, which neomoon-wayland connects to for the
# containers' filtered one in wayland-dir (the `emacs` service's env points WAYLAND_DISPLAY there)
def wayland-socket []: nothing -> any {
    let display = $env.WAYLAND_DISPLAY? | default ""
    let socket = if ($display | str starts-with "/") { $display } else { ($env.XDG_RUNTIME_DIR? | default "") | path join $display }
    if $display != "" and ($socket | str starts-with "/") and ($socket | path exists) { return $socket }
    log debug 'No Wayland socket (WAYLAND_DISPLAY/XDG_RUNTIME_DIR) to link for the emacs service'
    null
}

# The host's timezone name (Asia/Tokyo), from where /etc/localtime resolves to, or null. The file
# mount alone is not enough: the container's /etc/localtime is a symlink to Etc/UTC, so it replaces that
# zone's data, and programs that go by the zone's name (Node) stay in UTC.
def host_timezone []: nothing -> any {
    if not ('/etc/localtime' | path exists) { return null }
    let parts = ('/etc/localtime' | path expand | path split)
    let at = ($parts | enumerate | where item == zoneinfo | get -o 0.index)
    if $at == null or ($at + 1) >= ($parts | length) { null } else { $parts | skip ($at + 1) | str join '/' }
}

# What one container sees beyond its own Claude state, the things `plan` does not decide
# by itself: `workdir`, `paths` (project mounts, first), `gh` (a persisted ~/.config/gh), `extra`
# (mounts after the common ones), `env`, `volumes` (named volumes: the Nix store, Claude Code, the
# API key), `mkdirs` and `seed` for prepare. A role's come from its manifest's `session` and
# `access` (lib/roles.nu): all of ~/claude, and nothing more unless the manifest says so. The
# the editor's are fixed here: all of ~/claude, no gh, every role's Claude state read-only with the
# credentials masked, the user's inboxes and secrets writable (~/claude/design/emacs-container/DESIGN.md).
def cal-inbox []: nothing -> path { root | path join .services mechanic cal-inbox }
# Where Neomoon on an older image asks for a recreate (`<epoch> restart [force]`; bin/claude-update-on-request)
def update-inbox []: nothing -> path { root | path join .services update emacs-request }
# Neomoon's part of the host service's request spool (bin/homun-host): what only the user may
# ask for (a recreate) is taken from here, so it is rw only in the editor
def host-inbox []: nothing -> path { root | path join .services host requests cockpit }
# The user's answers to the Manager's permission prompts (container/permission-hook.sh): rw only in the editor
def approve-answers []: nothing -> path { root | path join .services approve answers }
# The user's request for /compact in the Manager's TUI (container/compact-relay reads it): rw only in the editor
# Secrets the user types into their Emacs (the secret widget): OUTSIDE ~/claude, so the shared rw root never shows it.
# Mounted at a fixed path only in the editor (rw) and the Manager (ro); the mechanic and others get nothing.
def secrets-host []: nothing -> path { $env.HOME | path join .local share claude-secrets inbox }
const SECRETS_DST = "/run/claude-secrets"
def compact-inbox []: nothing -> path { root | path join .services compact emacs-request }

# The bus (container/homun-msg): bus/<role>/inbox.jsonl for every enabled role and bus/user/ for the
# user's own inbox. bus/<role>/user/<device>/ holds the user's words to that role: only Neomoon
# writes there, so every other container sees those directories read-only, the role's own too (see
# `shape`). bus/<role>/user-state/ is where that role's reader marks what it delivered: rw for the
# role, read-only to every other one.
def bus-root []: nothing -> path { root | path join .services bus }
# Slot b's container is `editor` on the bus (CLAUDE_ROLE), so it has no directories of its own
def bus-roles []: nothing -> list<string> {
    [$roles.PRIMARY ...(side-roles | reject editor-b | values | where {|r| (role-enabled $r.role) and ($r.kind? | default container) != box } | get role)] | uniq
}
def bus-dirs []: nothing -> list<path> {
    [(bus-root | path join user) ...(bus-roles | each {|r| [(bus-root | path join $r) (bus-root | path join $r user host) (bus-root | path join $r user neomoon-desktop) (bus-root | path join $r user-state)] } | flatten)]
}
def bus-user-dirs []: nothing -> list<path> { bus-roles | each {|r| bus-root | path join $r user } }
def bus-state-dirs []: nothing -> list<path> { bus-roles | each {|r| bus-root | path join $r user-state } }

# Another role's Claude state, read-only, with /dev/null bound over the credentials file so the
# OAuth secret stays hidden (podman binds a file over a file). Only once that role has one.
def state-mounts [src: path, dst: path]: nothing -> list<record> {
    if not ($src | path exists) { return [] }
    [{src: $src, dst: $dst, mode: ro} {src: /dev/null, dst: ($dst | path join .credentials.json), mode: ro}]
}

def shape [role: record]: nothing -> record {
    let home = $env.HOME
    let all = [{src: (root), dst: (root), mode: rw}]
    let shared = [(root) (root | path join .bare) (root | path join .services) (cal-inbox) (update-inbox) (host-inbox) (approve-answers) (compact-inbox)]
    let volumes = [
        --volume=claude-nix:/nix
        $'--volume=claude-nix-cache:($home)/.cache/nix'
        $'--volume=claude-code:($home)/.local/share/claude'
        $'--volume=claude-code-bin:($home)/.local/bin'
    ]
    let others = role-containers
    if ($role.cockpit? | default false) {
        # The host's own Emacs configuration, Neomoon's flavour (container/services/emacs/run): at
        # the same path inside, mounted read-only when it is not under ~/claude already
        let config = neomoon-config
        return {
            workdir: (root), paths: $all, gh: false, mkdirs: [...$shared ...(bus-dirs) (secrets-host)], own_claude: false
            env: [--env CLAUDE_ROLE=editor ...(if ($role.slot? | default a) == b { [--env NEOMOON_SLOT=b] } else { [] }) ...(if $config == null { [] } else { [--env $'NEOMOON_USER_CONFIG=($config)'] })
                ...(if (neomoon-key neomacs | default false) { [--env NEOMOON_NEOMACS=1] } else { [] })]
            extra: [
                ...(if $config == null or not ($config | path exists) or ($config | str starts-with $'(root)/') { [] } else { [{src: $config, dst: $config, mode: ro}] })
                # The user's inboxes and secrets stay writable here and nowhere else
                {src: (secrets-host), dst: $SECRETS_DST, mode: rw}
                # Every role's Claude state, for their transcripts: the primary's as Neomoon's own
                # ~/.claude (always), the others' at /mnt/<key>-claude
                {src: ($others | get $roles.PRIMARY | get state | path join claude), dst: ($home | path join .claude), mode: ro}
                {src: /dev/null, dst: ($home | path join .claude .credentials.json), mode: ro}
                ...($others | reject $roles.PRIMARY | values | each {|o| state-mounts ($o.state | path join claude) $"/mnt/($o.role)-claude" } | flatten)
            ]
            volumes: $volumes
            seed: null
        }
    }

    let access = $role.manifest.access? | default {}
    let session = $role.manifest.session? | default {}
    let at = {|p| $p | str replace -r '^@root' (root) | str replace -r '^@home' $home | str replace -r '^@state' $role.state }
    let secrets = $access.secrets? | default null
    # The user's words and requests (the mechanic's inbox, update, approve, compact): only Neomoon
    # keeps them rw; every role overmounts them ro
    let inbox_ro = [(cal-inbox) (update-inbox) (host-inbox) (approve-answers) (compact-inbox)] | each {|d| {src: $d, dst: $d, mode: ro} }
    let own_state = bus-root | path join $role.role user-state
    let bus_ro = [...(bus-user-dirs) ...(bus-state-dirs | where {|d| $d != $own_state })] | each {|d| {src: $d, dst: $d, mode: ro} }
    {
        workdir: (do $at ($session.workdir? | default "@root")), paths: $all, gh: ($access.gh? | default false)
        mkdirs: [...$shared ...(bus-dirs) ...(if $secrets == null { [] } else { [(secrets-host)] })]
        # The primary's container is not told its role: it is what CLAUDE_ROLE defaults to inside
        env: (if $role.role == $roles.PRIMARY { [] } else { [--env $'CLAUDE_ROLE=($role.role)'] })
        extra: [
            ...$inbox_ro
            # The user's words on the bus, written by Neomoon alone, and other roles' claim markers
            ...$bus_ro
            ...(if $secrets == null { [] } else { [{src: (secrets-host), dst: $SECRETS_DST, mode: $secrets}] })
            ...($access.read_state_of? | default [] | each {|e|
                let key = if ($e | describe) == string { $e } else { $e.role }
                let src = $others | get $key | get state | path join claude
                state-mounts $src (if ($e | describe) != string and $e.at? == "@host" { $src } else { $"/mnt/($key)-claude" })
            } | flatten)
        ]
        volumes: [...$volumes ...($access.volumes? | default [] | each {|v| $'--volume=($v.name):(do $at $v.at)' })]
        seed: (if $session.seed? == null { null } else { {src: ($SCRIPT_DIR | path join $session.seed.src), dst: (do $at $session.seed.dst)} })
    }
}

# Where neomoon-term writes its mirror (its default), and the containers that mount it: the
# manager's and Neomoon's (the editor slots run the term API entries)
def term-mirror []: nothing -> path { $env.HOME | path join .local state neomoon-term mirror }
def term-mirror-role [role: record]: nothing -> bool { $role.role == $roles.PRIMARY or ($role.cockpit? | default false) }

# askd, the host's verifier of permission asks (docs/ask-sign.md), as the container sees it whose
# permission hook asks it, the primary role's: the directory of its socket at /run/neomoon (the
# directory, not the socket, so a restarted askd is still there) and inside it its verdicts at
# /run/neomoon/ask. Both read only: a socket takes connections through a read-only mount, and the
# hook refuses a verdict directory it can write. Without askd on the host both are empty and the
# terminal prompt is the only way to allow, as before.
def ask-mounts [role: record]: nothing -> list<record> {
    if $role.role != $roles.PRIMARY { return [] }
    [
        {src: (runtime-dir | path join neomoon-ask), dst: /run/neomoon, mode: ro}
        {src: ($env.HOME | path join .local state neomoon ask), dst: /run/neomoon/ask, mode: ro}
    ]
}

# A box seat (docs/custom-roles.md): one program and nothing of Neomoon's. It gets none of the
# role base of `shape`: no ~/claude, Claude state, bus or host config, GPU, display or CLAUDE_ROLE.
# Its network is internal; with `box.egress` the container <name>-egress, which is the box's only
# way out, is its `companion` and starts and stops with it.
# Where a box finds container/box/ (the entry scripts); the pin is the pinned checkout's container/
const BOX_ENTRY = "/opt/homun-pin/box"

def egress-name [name: string]: nothing -> string { $"($name)-egress" }

# The host's upstream nameservers, for a proxy that resolves outside names itself: /etc/resolv.conf's,
# or systemd-resolved's own upstream list when that file names only its loopback stub. None found:
# rootless podman's pasta forwarder, 169.254.1.1.
def upstream-dns []: nothing -> list<string> {
    let read = {|f| try { open --raw $f | lines | parse -r '^\s*nameserver\s+(?<ip>\S+)' | get ip } catch { [] } | where {|ip| not (($ip | str starts-with 127.) or $ip == "::1") } }
    let out = do $read /etc/resolv.conf | append (do $read /run/systemd/resolve/resolv.conf) | uniq
    if ($out | is-empty) { ["169.254.1.1"] } else { $out }
}

def box-plan [role: record]: nothing -> record {
    let box = $role.manifest.box? | default {}
    let at = {|p| $p | str replace -r '^@root' (root) | str replace -r '^@home' $env.HOME | str replace -r '^@state' $role.state }
    let net = $"neomoon-box-($role.role)"
    let entry = $"--volume=($SCRIPT_DIR | path join container box):($BOX_ENTRY):ro"
    let mounts = $box.mounts? | default [] | each {|m| {src: (do $at $m.src), at: $m.at, mode: ($m.mode? | default ro)} }
    let patterns = $box.egress? | default []
    let ename = egress-name $role.name
    let proxy = $"http://($ename):8888"
    # Not the image's entrypoint: it sets up a Neomoon role (Claude install, Nix profile) and exits here;
    # no tty (overrides ensure-container's --tty): conmon fails to receive the box's console fd
    let hard = [--entrypoint=/usr/bin/env --tty=false --interactive=false --read-only --tmpfs=/tmp --cap-drop=all --security-opt=no-new-privileges --env HOME=/tmp]
    let code = live code $SCRIPT_DIR (($role.manifest?.code? | default "") == pin)
    let common = {role: $role.role, live: false, code: $code, companion: null, box: true}
    let prep = {mkdirs: ($mounts | where mode == rw | get src), touches: [], seed: null, networks: [$net]}
    # The proxy's own log goes beside the box's, when the box's log directory is a rw mount
    let logdir = $box.log? | default /tmp/box.log | path dirname
    let logs = $mounts | where at == $logdir and mode == rw
    let companion = if ($patterns | is-empty) { null } else {
        $common | merge {
            box: false, name: $ename, cmd: [python3 -I $"($BOX_ENTRY)/egress" ...$patterns], health: (health {manifest: {}}), prep: ($prep | merge {mkdirs: []})
            args: [
                --name=($ename) --hostname=($ename) $"--network=($net)" --network=podman ...$hard --pids-limit=128 --memory=256m --volume=claude-nix:/nix:ro $entry
                # Its resolvers, asked by the proxy itself: podman's --dns only feeds aardvark, which
                # does not forward outside names on the box's internal network
                --env $"EGRESS_DNS=(upstream-dns | str join ',')"
                ...($logs | each {|m| [$"--volume=($m.src):($m.at):rw" --env $"EGRESS_LOG=($m.at)/egress.log"] } | flatten)
            ]
        }
    }
    $common | merge {
        name: $role.name, companion: $companion, prep: $prep, health: (health $role)
        cmd: [sh $"($BOX_ENTRY)/run" ($box.release? | default "") ($box.program? | default "") ($box.log? | default /tmp/box.log) ...($box.args? | default [])]
        args: [
            --name=($role.name) --hostname=($role.name) $"--network=($net)" ...$hard --pids-limit=256 --memory=512m
            ...(if $companion == null { [] } else { [HTTP_PROXY HTTPS_PROXY http_proxy https_proxy] | each {|k| [--env $"($k)=($proxy)"] } | flatten | append [--env "NO_PROXY=127.0.0.1,localhost" --env "no_proxy=127.0.0.1,localhost"] })
            ...($box.env? | default {} | items {|k, v| [--env $"($k)=($v)"] } | flatten)
            --volume=claude-nix:/nix:ro $entry
            ...($mounts | each {|m| $"--volume=($m.src):($m.at):($m.mode)" })
            # the rootfs is read-only: podman needs a writable parent to make each secret's mountpoint
            ...($box.secrets? | default [] | each {|s| $s.at | path dirname } | uniq | each {|d| $"--tmpfs=($d)" })
            ...($box.secrets? | default [] | each {|s| $"--secret=($s.name),target=($s.at)" })
        ]
    }
}

# The podman arguments and host preparation for one role's container; `shape` holds what
# differs between the roles.
def plan [role: record, notify_socket: any, wayland_socket: any]: nothing -> record {
    if ($role.kind? | default container) == box { return (box-plan $role) }
    let state = $role.state
    let shape = shape $role
    let code = live code $SCRIPT_DIR (($role.manifest?.code? | default "") == pin)

    # Claude's state, persisted on the host; `kind` is what prepare creates so podman does not guess
    let state_mounts = [
        ...(if ($shape.own_claude? | default true) {[
            {src: ($state | path join claude), dst: ($env.HOME | path join .claude), kind: dir}
            {src: ($state | path join claude.json), dst: ($env.HOME | path join .claude.json), kind: file}
        ]} else { [] })
        ...(if $shape.gh { [{src: ($state | path join gh), dst: ($env.HOME | path join .config gh), kind: dir}] } else { [] })
        # A directory, not a file: git writes config via .lock + rename, which fails (EBUSY) on a file bind mount.
        # prep touches config inside it, since --global only uses this file instead of ~/.gitconfig when it exists.
        {src: ($state | path join git), dst: ($env.HOME | path join .config git), kind: dir}
        {src: ($state | path join scratch), dst: $SCRATCH, kind: dir}
    ]

    let mounts = [
        ...$shape.paths
        ...($state_mounts | each {|m| {src: $m.src, dst: $m.dst, mode: rw} })

        # Over the image's copy, so edits to the checkout's scripts apply without a rebuild. Only when the
        # source is really there: a missing directory would be mounted as an empty one, hiding the image's copy.
        # /opt/homun is the live copy when live is on and the role is not pinned (lib/live.nu), else the
        # pinned checkout's; /opt/homun-pin is always the pinned checkout's, the fallback of every script.
        ...(if ($SCRIPT_DIR | path join container entrypoint.sh | path exists) {
            [
                {src: $code.src, dst: /opt/homun, mode: ro}
                {src: ($SCRIPT_DIR | path join container), dst: /opt/homun-pin, mode: ro}
                # The whole launcher (bin/ needs its sibling container/), for the tools Emacs and the
                # services call when there is no ~/claude/_tools/homun checkout (a fresh install)
                {src: $SCRIPT_DIR, dst: /opt/homun-launcher, mode: ro}
            ]
        } else { [] })

        # The agent identity (name, pronouns, emoji), when the user has one; else the image's container/agent.json
        ...(if ($env.HOME | path join .config claude agent.json | path exists) {
            [{src: ($env.HOME | path join .config claude agent.json), dst: /run/claude-agent.json, mode: ro}]
        } else { [] })

        # The host config, read by container tools too (the emacs build)
        ...(if (hostcfg file | path exists) { [{src: (hostcfg file), dst: /run/claude-config.json, mode: ro}] } else { [] })

        # The host-local roles (lib/roles.nu): identities and new roles, never in the repo. One file
        # at a time, resolved: home-manager writes them as links into the host's store, which the
        # container has not (a dangling link: no shim_input, no impl, input disabled on the remotes)
        ...(if (roles dir | path exists) {
            ls (roles dir) | where {|f| $f.name ends-with .json } | sort-by name
            | each {|f| {src: ($f.name | path expand), dst: ($roles.MOUNT | path join ($f.name | path basename)), mode: ro} }
        } else { [] })

        # The host's timezone, so dates inside (and in the status line's usage samples) read in local time.
        # Resolved first: on NixOS it is a symlink into the store, and the container has no store at that path.
        ...(if ('/etc/localtime' | path exists) { [{src: ('/etc/localtime' | path expand), dst: /etc/localtime, mode: ro}] } else { [] })

        # The host terminal's mirror (core/neomoon-term), read only, for the manager and Neomoon's term tools
        ...(if (term-mirror-role $role) { [{src: (term-mirror), dst: (term-mirror), mode: ro}] } else { [] })

        ...(ask-mounts $role)

        ...(if $notify_socket == null { [] } else { [{src: $notify_socket, dst: /run/homun-bus, mode: rw}] })
        # Read-only: a client connects to the socket through it, and nothing in a container can put a
        # socket of its own where the others (and the next start of the editor) look for the display
        ...(if $wayland_socket == null { [] } else { [{src: $wayland_socket, dst: /run/claude-wayland.d, mode: ro}] })

        ...$shape.extra
    ]

    let args = [
        --name=($role.name)
        --hostname=($role.name)
        --workdir=($shape.workdir)

        --env $'PS1=(ansi magenta_bold)\h(ansi reset)$ '
        --env ENABLE_LSP_TOOL=1
        ...(hostcfg value edge {} | get -o domain | if $in == null { [] } else { [--env $'NEOMOON_EDGE_DOMAIN=($in)'] })
        --env COLORTERM=truecolor
        --env HOME=($env.HOME)
        --env $'NEOMOON_CODE=(if $code.live { "live" } else { "pin" })'
        --env $'HOMUN_CODE=(if $code.live { "live" } else { "pin" })'
        ...$shape.env
        ...(host_timezone | if $in == null { [] } else { [--env $'TZ=($in)'] })
        ...(if $notify_socket == null { [] } else { [--env DBUS_SESSION_BUS_ADDRESS=unix:path=/run/homun-bus/bus] })

        ...($mounts | each {|m| $'--volume=($m.src):($m.dst):($m.mode)' })
        ...$shape.volumes

        ...(if (gpu-enabled) { [--device /dev/dri ...(if ('/dev/udmabuf' | path exists) { [--device /dev/udmabuf] } else { [] }) --group-add keep-groups $'--security-opt=seccomp=($SCRIPT_DIR | path join seccomp.json)'] } else { [] })
        ...(if (kvm-enabled) { [--device /dev/kvm] | append (if (gpu-enabled) { [] } else { [--group-add keep-groups] }) } else { [] })

        --security-opt=unmask=/proc/*

        ...(if ($role.manifest?.access?.cpuset? | default false) and (cpuset) != "" { [$'--cpuset-cpus=(cpuset)'] } else { [] })
    ]

    let prep = {
        mkdirs: [...$shape.mkdirs ...($state_mounts | where kind == dir | get src) ...(if (term-mirror-role $role) { [(term-mirror)] } else { [] })
            # the verdicts, then the mount point for them inside the socket's directory
            ...(ask-mounts $role | reverse | each {|m| if $m.dst == /run/neomoon { $m.src | path join ask } else { $m.src } })]
        touches: [...($state_mounts | where kind == file | get src) ($state | path join git config)]
        networks: []
        # The Manager's operating guide, or a side role's permissions; a copy that exists is never overwritten
        seed: $shape.seed
    }

    {name: $role.name, role: $role.role, args: $args, prep: $prep, cmd: ($role.cmd? | default []), health: (health $role), live: ($role.manifest?.access?.live_mounts? | default false), code: $code, companion: null, box: false}
}

# Container-level resilience, kept out of `args` so it does not count as a change of plan
# (plan-hash): podman restarts a role's container that exits non-zero, and a health check (the
# manifest's `health`; Neomoon's daemon answering on its socket) tells bin/claude-supervise
# when it is alive but not working. The image has no pgrep (no procps), so the commands read
# /proc directly. A role with `restart: none` has no restart policy: an exit 75 means an update
# was requested and claude-attach must see the stopped container.
def health [role: record]: nothing -> list<string> {
    let cmd = if ($role.slot? | default a) == b {
        # Slot b's container: its own daemon (no GNU Emacs here)
        $"/nix/var/nix/profiles/emacs/bin/emacsclient -s (root)/.services/claude-neomacs-b/socket -e t"
    } else if ($role.cockpit? | default false) {
        # Either daemon answering is healthy: GNU Emacs, the backup, is off by default
        $"/nix/var/nix/profiles/emacs/bin/emacsclient -s (root)/.services/claude-neomacs/socket -e t || /nix/var/nix/profiles/emacs/bin/emacsclient -s (root)/.services/emacs/socket -e t"
    } else {
        $role.manifest.health? | default "" | str replace --all '@root' (root)
    }
    [
        --stop-timeout=5
        ...(if ($role.manifest?.restart? | default "") == none { [] } else { [--restart=on-failure:5] })
        ...(if $cmd == "" { [] } else { [--health-cmd=($cmd) --health-interval=30s --health-timeout=10s --health-retries=3 --health-start-period=10m] })
    ]
}

def prepare [prep: record] {
    roles fold
    for d in $prep.mkdirs {
        mkdir $d
        # The user's secrets: the directory and its parent are for them alone
        if $d == (secrets-host) { ^chmod 700 $d ($d | path dirname) }
    }
    for f in $prep.touches { touch $f }
    for n in $prep.networks {
        if (^podman network exists $n | complete).exit_code != 0 { ^podman network create --internal $n | ignore }
    }

    if $prep.seed != null and not ($prep.seed.dst | path exists) {
        log info $'Seeding ($prep.seed.dst)'
        open --raw $prep.seed.src | str replace --all '@HOME@' $env.HOME | save $prep.seed.dst
    }
}

def is-running [name: string = $NAME]: nothing -> bool {
    (podman ps --filter $'name=^($name)$' --format '{{.Names}}' | str trim) == $name
}

# Left by an explicit `homun ... stop`, removed by any start: bin/claude-supervise leaves a
# container its user stopped on purpose alone
def stopped-marker [name: string]: nothing -> path { config | path join $"stopped-($name)" }

def stop-on-purpose [name: string = $NAME] {
    mkdir (config)
    touch (stopped-marker $name)
    stop-container $name
}

def stop-container [name: string = $NAME] {
    stop-one $name
    stop-one (egress-name $name)  # a box's proxy goes with it
}

def stop-one [name: string] {
    if not (is-running $name) { return }

    log info $"Stopping container ($name)"
    podman stop $name | ignore
    remove-container $name
}

# The container is started without --rm so claude-attach can read its exit code
# after it ends (podman attach returns 0 whatever that code was); remove what is
# left of it before starting another under the same name
def remove-container [name: string = $NAME] {
    podman rm --ignore $name | complete | ignore
}

const PLAN_LABEL = "claude.plan"

# A hash of the planned podman arguments, stored on the container as a label: a running container
# whose label differs (or has none) was started with other mounts or env than the plan now says
def plan-hash [plan: record]: nothing -> string {
    $plan.args | to json --raw | hash sha256 | str substring 0..15
}

# The notification socket's directory a start would mount, without starting its proxy (ensure-notify-proxy does that)
def planned-notify-socket []: nothing -> any {
    if $env.XDG_RUNTIME_DIR? == null or (host-bus) == null { null } else { $env.XDG_RUNTIME_DIR | path join homun-bus }
}

# `homun container plan [<key>]`: one role's plan as plain lines in a fixed order, to keep and diff
# across changes of the launcher. Starts nothing; `hash` is what the container's label would carry.
def plan-text [key: string]: nothing -> string {
    let all = {($roles.PRIMARY): (manager)} | merge (side-roles)
    let base = $key | str replace -r '-egress$' '' | if $in == editor-a { "editor" } else { $in }  # `<box>-egress` is a box's proxy
    if $base not-in ($all | columns) {
        error make {msg: $"unknown role '($key)'; one of: ($all | columns | str join ', ')"}
    }
    let plan = side-plan ($all | get $base) (planned-notify-socket) | if ($key | str ends-with "-egress") { $in.companion } else { $in }
    if $plan == null { error make {msg: $"($base) has no egress container"} }
    [
        $"# neom container plan ($key)"
        $"name ($plan.name)"
        $"role ($plan.role)"
        $"hash (plan-hash $plan)"
        (code-line $plan.code)
        "[args]" ...$plan.args
        "[cmd]" ...$plan.cmd
        "[health]" ...$plan.health
        "[prep]"
        ...($plan.prep.mkdirs | each {|d| $"mkdir ($d)" })
        ...($plan.prep.touches | each {|f| $"touch ($f)" })
        ...($plan.prep.networks | each {|n| $"network ($n)" })
        ...(if $plan.prep.seed == null { [] } else { [$"seed ($plan.prep.seed.src) -> ($plan.prep.seed.dst)"] })
    ] | str join "\n"
}

# `code live <rev> (pin <rev>)`, or `code pin <rev>`: where /opt/homun comes from. The revs are not in the
# podman arguments, so a live advance never changes the plan hash.
def code-line [code: record]: nothing -> string {
    let pinned = pin read | get -o rev | default "" | str substring 0..6 | if $in == "" { "-" } else { $in }
    if $code.live { $"code live ($code.rev | str substring 0..6) \(pin ($pinned)\)" } else { $"code pin ($pinned)" }
}

def plan-changed [plan: record]: nothing -> bool {
    let r = ^podman inspect --format $'{{index .Config.Labels "($PLAN_LABEL)"}}' $plan.name | complete
    $r.exit_code != 0 or ($r.stdout | str trim) != (plan-hash $plan)
}

# A new machine has no image yet: build it once instead of failing to start
def ensure-image [] {
    if (^podman image exists $IMAGE | complete).exit_code == 0 { return }
    print $"image ($IMAGE) does not exist yet; building it"
    need just
    just -f ($SCRIPT_DIR | path join justfile) build
}

def --env ensure-container [plan: record] {
    let name = $plan.name
    if $plan.companion != null { ensure-container $plan.companion }
    rm -f (stopped-marker $name)
    if (is-running $name) {
        log debug $'Container ($name) is already running'
        return
    }

    log info $'Starting ($name) in the background'
    ensure-image
    prepare $plan.prep
    remove-container $name

    try {
        # NEOMOON_IMAGE: one role recreated on another image (its previous one: lib/roll.nu)
        podman run --detach --interactive --tty $"--label=($PLAN_LABEL)=(plan-hash $plan)" ...$plan.health ...$plan.args (env2 NEOMOON_IMAGE HOMUN_IMAGE $IMAGE) ...$plan.cmd | ignore
    } catch {|err|
        log debug $"podman run failed \(possibly already started concurrently\): ($err.msg)"
    }

    if not (is-running $name) {
        error make {msg: $'Failed to start container ($name)'}
    }

    # Ad-hoc mounts and relays last as long as the container: a new one forgets them.
    # Only the declared defaults come back, and only for the container they target.
    if $plan.live { mounts reset; mounts apply $name }
    # A box gets only the relays of its `host_ports` (lib/ports.nu)
    if $plan.live or $plan.box {
        ports reset $name
        if $plan.role == $roles.PRIMARY {
            # The host config's declared relays come back (apply); a default it declares keeps its scope
            let declared = ports list $name | get spec
            for port in $DEFAULT_PORTS {
                if $"($port):($port)/tcp" not-in $declared {
                    try { ports open-port $name $port container host } catch {|err| log warning $"port ($port): ($err.msg)" }
                }
            }
        }
        # A relay that cannot start is told, never fails the start; the supervisor tries again
        for line in (ports apply $name | where { $in | str contains ": failed: " }) { log warning $"port relay ($name) ($line)" }
    }
}

# Checks and preparation for a restart, before the old container is stopped
def preflight [plan: record] {
    ensure-image
    prepare $plan.prep
    for arg in $plan.args {
        # --volume=<host path>:<container path>:<mode>; named volumes have no slash
        let src = $arg | parse --regex '^--volume=(/[^:]*):' | get -o 0.capture0
        if $src != null and not ($src | path exists) {
            error make {msg: $"mount source ($src) does not exist"}
        }
    }
    if $plan.live {
        mounts check
        ports check
    }
}

# A container's plan: the display and the notification socket only where it has them
def side-plan [role: record, notify_socket: any]: nothing -> record {
    plan $role (if $role.notify { $notify_socket } else { null }) (if ($role.wayland? | default false) { wayland-dir } else { null })
}

def --env side-notify [role: record]: nothing -> any { if $role.notify { ensure-notify-proxy } else { null } }

# The container a pane role's session runs in (`seat: {kind: pane, in: <role>}`), or null when
# the key is not such a role
def pane-role [key: any]: nothing -> any {
    let seat = if $key == null { {} } else { roles load | get -o $key | default {} | get -o seat | default {} }
    if ($seat.kind? | default "") != pane { return null }
    roles seated | where role == ($seat.in? | default $roles.PRIMARY) | get -o 0.name
}

# A role whose session is an agent woken on a channel (the manager, the mechanic, the runner)
def agent-role [key: string]: nothing -> bool {
    (roles load | get -o $key | get -o wake | get -o channel) != null
}

# Before recreating PLANS that hold an agent: wait (lib/roll.nu's gate, `update.gate_seconds`) for
# every other agent's container that runs to be healthy, so two agents are never down at once (the
# runner keeps the manager's jobs going while the manager is recreated, and the other way round). One
# that does not come up healthy is noted and not waited for again: it is not up to be protected.
def await-agents [plans: list<record>] {
    if not ($plans | any {|p| agent-role $p.role }) { return }
    let mine = $plans | get name
    let others = [{role: manager, name: $NAME} ...(enabled-roles)]
        | where {|r| $r.name not-in $mine and (agent-role $r.role) and (is-running $r.name) }
    for o in $others {
        let why = roll gate $o.name
        if $why != null { log warning $"recreating anyway: ($why)" }
    }
}

# The verbs every side role's object shares (`neom mechanic ...`)
const SIDE_VERBS = [start stop restart attach show enable disable]

def --env side-verb [role: record, verb: string, rest: list<string>] {
    if $verb not-in [start stop restart] { return (side-verb-run $role $verb $rest) }
    let what = $"the ($role.role) container \(($role.name)\)"
    let past = {start: started, stop: stopped, restart: restarted} | get $verb
    bus-notice $"The user ($past) ($what)."
    side-verb-run $role $verb $rest
    bus-notice $"Done: ($verb) of ($what)."
}

def --env side-verb-run [role: record, verb: string, rest: list<string>] {
    let name = $role.name
    match $verb {
        start => { no-args $rest; ensure-container (side-plan $role (side-notify $role)) }
        stop => { no-args $rest; stop-on-purpose $name }
        restart => {
            no-args $rest
            if ($role.cockpit? | default false) { wayland-await }
            let plan = side-plan $role (side-notify $role)
            preflight $plan
            await-agents [$plan]
            stop-container $name
            ensure-container $plan
        }
        attach => {
            let via = if ($role.cockpit? | default false) { no-args $rest; "shell" } else { (kw $rest {via: [claude shell]}).via }
            ensure-container (side-plan $role (side-notify $role))
            if $via == shell { exec podman exec -it $name /usr/local/bin/nu }
            exec ($SCRIPT_DIR | path join bin claude-attach) --no-update $name
        }
        show => {
            no-args $rest
            print ({name: $name, running: (is-running $name), enabled: (role-enabled $role.role)})
        }
        enable => {
            host-only
            no-args $rest
            mkdir (config)
            touch (role-marker $role.role)
            log info $"($name) now starts with the Manager's container and follows its restarts; run `neom ($role.role) start` to start it now"
        }
        disable => {
            host-only
            no-args $rest
            rm -f (role-marker $role.role)
            log info $"($name) no longer starts with the Manager's container; `neom ($role.role) stop` stops a running one"
        }
    }
}

# With snapshots enabled (`just snap-enable`), take one before the old container is stopped; a
# failure aborts the restart before this function stops anything, like a failed preflight; `sudo -n`
# in the recipe means a missing sudoers rule fails at once instead of waiting for a password
def --env snapshot-before-recreate [] {
    if not (snapshots-marker | path exists) { return }
    log info "Snapshotting ~/claude/.bare and .services before the recreate"
    need just
    let r = ^just -f ($SCRIPT_DIR | path join justfile) snap pre-recreate | complete
    if $r.exit_code != 0 {
        let why = $r.stderr | str trim | lines | last 1 | append "" | first
        error make {msg: $"snapshot of .bare/.services failed, so the container was not recreated: ($why)\nThis needs a passwordless sudoers rule for `bcachefs subvolume snapshot` (see the comment block in the justfile), or remove ~/.config/claude/snapshots to turn snapshots off."}
    }
}

# What bin/claude-update needs to find this checkout and the Manager
def --env update-env [] {
    $env.CLAUDE_CONTAINER = $NAME
    $env.NEOMOON_DIR = root
    $env.HOMUN_DIR = root
    $env.NEOMOON_ARGS = [] | to json --raw
    $env.HOMUN_ARGS = $env.NEOMOON_ARGS
    $env.NEOMOON_UPDATING = runtime-dir | path join $"homun-($NAME).updating"
    $env.HOMUN_UPDATING = $env.NEOMOON_UPDATING
}

# `neom service run`, neomoon.service's ExecStart: the containers (oneshot, RemainAfterExit)
def --env service-run [] {
    host-only
    up
}

# Fail with the usage line unless rest holds min to max words (max null: no limit)
def arity [rest: list<string>, min: int, max: any, usage: string] {
    let n = $rest | length
    if $n < $min or ($max != null and $n > $max) { error make {msg: $usage} }
}

def no-args [rest: list<string>] {
    if ($rest | is-not-empty) { error make {msg: $"unexpected argument '($rest | first)'; `neom <command> --help` says what it takes"} }
}

# Positional `<keyword> <value>` pairs after a command's words, like `ip addr add ... scope link`:
# `accepted` maps each keyword to its allowed values, the first the default (an empty list takes
# any value, default null); returns keyword -> value
def kw [args: list<string>, accepted: record]: nothing -> record {
    mut result = $accepted | items {|key, values| {($key): ($values | get -o 0)} } | into record
    mut rest = $args
    while ($rest | is-not-empty) {
        let key = $rest | first
        let values = $accepted | get -o $key
        if $values == null { error make {msg: $"unknown option '($key)', expected ($accepted | items {|key, values| $"[($key) (if ($values | is-empty) { '<value>' } else { $values | str join '|' })]" } | str join ' ')"} }
        let value = $rest | get -o 1
        if $value == null { error make {msg: $"'($key)' needs a value: ($values | str join '|')"} }
        if ($values | is-not-empty) and $value not-in $values {
            error make {msg: $"'($key)' must be one of ($values | str join '|'), not '($value)'"}
        }
        $result = $result | merge {($key): $value}
        $rest = $rest | skip 2
    }
    $result
}

# The Manager's container, and each enabled side role's too, after moving old state to the new name (lib/migrate.nu)
def --env up [] {
    migrate
    let notify = ensure-notify-proxy
    wayland-link
    # The Emacs container first and on its own: neither waits for the other, a failed start of one
    # does not stop the other
    for e in (editors) { try { ensure-container (side-plan $e $notify) } catch {|err| log error $"($e.name): ($err.msg)" } }
    ensure-container (side-plan (manager) $notify)
    for role in (enabled-roles | where {|r| not ($r.cockpit? | default false) }) { ensure-container (side-plan $role $notify) }
}

# Before attaching: with neomoon.service the unit starts the container, so a launch only
# re-links this login's Wayland socket; without it, `up`
def --env launch-up [] {
    if (service-installed) { wayland-link; service-up false } else { up }
}

# Attach this terminal to the manager's Claude over podman (bin/claude-attach)
def --env attach-session [] {
    update-env
    $env.PATH = $env.PATH | prepend ($SCRIPT_DIR | path join bin)
    exec ($SCRIPT_DIR | path join bin claude-attach) $NAME
}


# `neom open device add <name> [secrets] [approve] [readonly] [alarms] | del <name> | show`: the
# remote Neomoon's device keys, devices/<name>.json in the neomoon-gateway service (only the key's
# SHA-256 is kept; the key is printed once). The first device enables and starts the gateway in the
# editor's container, deleting the last one stops it; the gateway reads the files on every request.
# Before the containers took the new name the service is still called cockpit-gateway.
def gateway-service [] {
    if (root | path join .services neomoon-gateway | path exists) { "neomoon-gateway" } else { "cockpit-gateway" }
}

def cockpit-device [rest: list<string>] {
    let svc = gateway-service
    let dir = root | path join .services $svc
    let devices = $dir | path join devices
    let words = [secrets approve readonly alarms]
    match ($rest | get -o 0 | default help) {
        show => {
            if not ($devices | path exists) { return }
            ls $devices | where name =~ '\.json$' | each {|f| open $f.name } | each {|d|
                {name: $d.name, created: ($d.created * 1_000_000_000 | into datetime), perms: ($words | where {|w| $d | get -o $w | default false } | str join ",")}
            } | print
        }
        add => {
            arity $rest 2 6 $"usage: neom open device add <name> [($words | str join '] [')]"
            let name = $rest.1
            if $name !~ '^[a-z0-9][a-z0-9-]{0,31}$' or $name == host { error make {msg: "a device name is [a-z0-9-], at most 32, and not host"} }
            let perms = $rest | skip 2
            let bad = $perms | where $it not-in $words
            if ($bad | is-not-empty) { error make {msg: $"unknown permission ($bad | str join ', '): one of ($words | str join ', ')"} }
            let file = $devices | path join $"($name).json"
            if ($file | path exists) { error make {msg: $"device ($name) exists: del it first"} }
            mkdir $devices
            let key = random binary 32 | encode hex | str downcase
            let created = (date now | into int) // 1_000_000_000
            let flags = $words | each {|w| [$w ($w in $perms)] } | into record
            let device = {name: $name, sha256: ($key | hash sha256), created: $created} | merge $flags
            $device | to json -r | save -f $"($file).tmp"
            chmod 600 $"($file).tmp"
            mv -f $"($file).tmp" $file
            rm -f ($dir | path join disabled)
            try { if (is-running $EDITOR) { podman exec $EDITOR claude-services start $svc | complete | ignore } }
            print $"device ($name) added; its key, shown once \(the remote Emacs's claude-remote-key\):"
            print $key
            print "" (cockpit-snippet $name $key $svc)
        }
        del => {
            arity $rest 2 2 "usage: neom open device del <name>"
            let file = $devices | path join $"($rest.1).json"
            if not ($file | path exists) { error make {msg: $"no device ($rest.1)"} }
            rm $file
            if (glob ($devices | path join "*.json") | is-empty) {
                touch ($dir | path join disabled)
                try { if (is-running $EDITOR) { podman exec $EDITOR claude-services stop $svc | complete | ignore } }
            }
        }
        _ => { show-help open }
    }
}

# The init.el block (container/emacs/homun-init.el) that starts the remote Neomoon with this device's
# key: it fetches the proxy's root certificate once, checks it against the pin printed here, and
# fetches the client files from the gateway over TLS that trusts only that certificate.
def cockpit-snippet [name: string, key: string, svc: string] {
    let proxy = root | path join .services proxy
    let host = try { open ($proxy | path join hosts) | lines | where $it =~ '^[A-Za-z0-9._-]+$' | first } catch { "<host>" }
    let pin = try {
        open --raw ($proxy | path join root.crt) | lines | where not ($it | str starts-with "-----") | str join | decode base64 | hash sha256
    } catch { "<no root.crt yet: start the proxy, then device del + add>" }
    let conf = $"\(setq homun-conf '\(:url \"https://($host):8443/($svc)/\" :key \"($key)\" :pin \"($pin)\" :device \"($name)\"\)\)"
    open --raw ($SELF | path dirname | path join container emacs homun-init.el) | str replace "(setq homun-conf nil)" $conf
}

# `homun share <file> [for <duration>] | list | del <token>`: stage the file under ~/claude/.services/edge/share/,
# let the edge copy it into the page host as a download (claude-edge publish file), then drop the staging copy.
def share-cmd [rest: list<string>] {
    let edge = [podman exec $NAME python3 -I /opt/homun/claude-edge]
    let word = $rest | get -o 0 | default help
    if $word == help { return (show-help share) }
    if $word == list {
        let rows = ^$edge.0 ...($edge | skip 1) published | lines | split column "\t" token left name | where name =~ '^file:'
        return (print ($rows | update name {|r| $r.name | str substring 5.. } | rename token expires file))
    }
    if $word == del {
        arity $rest 2 2 "usage: neom share del <token>"
        ^$edge.0 ...($edge | skip 1) unpublish $rest.1
        return
    }
    let opts = kw ($rest | skip 1) {for: []}
    let file = $rest.0 | path expand
    if ($file | path type) != file { error make {msg: $"($file) is not a file"} }
    let stage = root | path join .services edge share (random chars --length 16)
    mkdir $stage
    try { ^chmod 755 ($stage | path dirname) $stage }
    let copy = $stage | path join ($file | path basename)
    cp $file $copy
    let dur = $opts.for | default 24h
    let out = ^$edge.0 ...($edge | skip 1) publish file $copy for $dur | complete
    rm -rf $stage
    if $out.exit_code != 0 { error make {msg: ($out.stderr | str trim)} }
    let url = $out.stdout | lines | first
    print $url
    print $"expires in ($dur); remove earlier with neom share del <token> \(neom share list\)"
    if (which wl-copy | is-not-empty) and ($env.WAYLAND_DISPLAY? | is-not-empty) {
        try { $url | ^wl-copy e>| ignore; print "link copied" }
    }
}

# `homun send <file> [args...]`: claude-send in the foreground (C-c ends the send). A file under ~/claude is already
# visible in the container at the same path; any other is hard-linked (else copied) under ~/claude/.services/shares/
# for the duration (cheaper and tidier than a lingering mount). claude-send starts the send service itself.
def send-cmd [rest: list<string>] {
    let word = $rest | get -o 0 | default help
    if $word in [help list stop] {
        if $word == help { return (show-help send) }
        exec podman exec -it $NAME python3 -I /opt/homun/claude-send ...$rest
    }
    let file = $word | path expand
    if ($file | path type) != file { error make {msg: $"($file) is not a file"} }
    let staged = not ($file | str starts-with ((root) + "/"))
    mut path = $file
    let stage = root | path join .services shares (["stage-" (random chars --length 12)] | str join)
    if $staged {
        mkdir $stage
        try { ^chmod 755 ($stage | path dirname) $stage }
        $path = $stage | path join ($file | path basename)
        if (^ln $file $path | complete).exit_code != 0 { cp $file $path }
    }
    let args = ["wait"] ++ ($rest | skip 1)
    let code = try { ^podman exec -it $NAME python3 -I /opt/homun/claude-send $path ...$args; 0 } catch {|e| $e.exit_code? | default 1 }
    if $staged { rm -rf $stage }
    if $code != 0 { exit $code }
}

# `neom term`: the host terminal (core/neomoon-term, docs/host-term.md). `run`, `off` and `private` go to the
# neomoon-term binary; `show` prints the pending proposal from its read-only mirror.
def --env term-cmd [rest: list<string>] {
    let verb = $rest | get -o 0 | default run
    if $verb == show {
        arity $rest 0 2 "usage: neom term show [name]"
        let name = $rest | get -o 1 | default main
        let mirror = $env | get -o NEOMOON_TERM_MIRROR | default ($env.HOME | path join .local state neomoon-term mirror)
        let file = $mirror | path join $name state.json
        if not ($file | path exists) { error make {msg: $"no terminal named ($name): nothing mirrored in ($mirror)"} }
        return (print (open $file | select seq private pending last_proposal exit_code | to nuon))
    }
    # The module installs it; else the flake's deps has it (built again when an older deps lacks it)
    if (which neomoon-term | is-empty) { try { need neomoon-term } catch { need refresh; need neomoon-term } }
    if $verb in [run off private] { ^neomoon-term ...$rest } else { ^neomoon-term run ...$rest }
}

# `neom sign`: the host signer (core/neomoon-sign, docs/ask-sign.md). The arguments go to the
# binary as they are: it takes `watch` or an ask id and never a choice.
def --env sign-cmd [rest: list<string>] {
    if (which neomoon-sign | is-empty) { try { need neomoon-sign } catch { need refresh; need neomoon-sign } }
    ^neomoon-sign ...$rest
}

# `neom cmd` and `neom clip`: list ~/claude/.bin, or run / copy one of its scripts; `neom cmd run
# <command...>` runs any command as a tracked task (container/cmd/neomoon-track).
def bin-cmd [mode: string, rest: list<string>] {
    let bin = root | path join .bin
    let name = $rest | get -o 0 | default show
    if $name == show {
        arity $rest 0 1 $"usage: neom ($mode | str replace run cmd) [show]"
        if ($bin | path exists) {
            print (ls $bin | where type == file | get name | path basename | sort | each {|n|
                let desc = open --raw ($bin | path join $n) | lines | skip 1 | where $it =~ '^\s*#' | get -o 0 | default "" | str replace -r '^\s*#\s*' ''
                $"($n)  ($desc)" | str trim
            } | str join "\n")
        }
        return
    }
    if $name == help { return (show-help ($mode | str replace run cmd)) }
    if $mode == run and $name == run {
        let argv = $rest | skip 1
        if ($argv | is-empty) { error make {msg: "usage: neom cmd run [--] <command> [args...]"} }
        # behind the tracker (container/cmd/neomoon-track); alone without python3
        let argv = if (which python3 | is-empty) { $argv } else { [python3 ($SCRIPT_DIR | path join container cmd neomoon-track) -- ...$argv] }
        let code = try { ^($argv.0) ...($argv | skip 1); 0 } catch {|e| $e.exit_code? | default 1 }
        if $code != 0 { exit $code }
        return
    }
    let file = $bin | path join $name
    if $name != ($name | path basename) or $name in [. ..] or not ($file | path exists) or ($file | path type) != file or (do { ^test -x $file } | complete | get exit_code) != 0 {
        error make {msg: $"no executable '($name)' in ($bin); `neom ($mode | str replace run cmd) show` lists them"}
    }
    if $mode == clip {
        if (which wl-copy | is-empty) { error make {msg: "wl-copy not found (nixpkgs wl-clipboard)"} }
        let remote = open --raw $file | parse --regex "(?m)^let remote = '(?<cmd>[^']*)'" | get -o 0.cmd
        let line = $remote | default ([$file ...($rest | skip 1)] | str join " ")
        print $line
        let key = input --numchar 1 "copy? [y/N] "
        print ""
        if ($key | str downcase) != "y" { return }
        $line | ^wl-copy
        return (print $"copied: ($line)")
    }
    if (which bat | is-not-empty) { ^bat --paging never $file } else { print (open --raw $file) }
    let key = input --numchar 1 $"run ($name)? [y/N] "
    print ""
    if ($key | str downcase) != "y" { return }
    # a task on the list while it runs (this process's pid), ended with its exit code
    let id = $"cmd-($name | str downcase | str replace -ra '[^a-z0-9._-]+' '-')-(date now | format date '%s')"
    let resume = {kind: cmd, argv: [$file ...($rest | skip 1)], cwd: $env.PWD} | to json -r
    task-door start $id cmd $name pid ($nu.pid | into string) resume $resume
    # the script reports to that task through the cmd API (container/cmd: `use neomoon-cmd.nu *`)
    let lib = $SCRIPT_DIR | path join container cmd
    let cmd_env = {NEOMOON_TASK_ID: $id, NEOMOON_CMD_LIB: $lib, NU_LIB_DIRS: $lib}
    let code = try { with-env $cmd_env { ^$file ...($rest | skip 1) }; 0 } catch {|e| $e.exit_code? | default 1 }
    # an ending the script already wrote wins (end is idempotent); 130 and 143 are Ctrl-C and a kill
    let result = {exit: $code} | merge (if $code in [130 143] { {cancelled: true} } else { {} })
    task-door end $id (if $code == 0 { "done" } else { "failed" }) ($result | to json -r)
    if $code != 0 { exit $code }
}

# One call of the task list (container/neomoon-task) that never fails the caller: without python3,
# or a daemon that has no task verb, the work runs as before
def task-door [...words: string] {
    if (which python3 | is-empty) { return }
    do { ^python3 ($SCRIPT_DIR | path join container neomoon-task) ...$words } | complete | ignore
}

# Stop the given roles' containers and start them again. One role failing to start must not leave
# the others down: start every one, then report
def recreate-wave [plans: list<record>] {
    $plans | par-each {|p| stop-container $p.name } | ignore
    mut failed = []
    for p in $plans {
        let err = try { ensure-container $p; null } catch {|e| $e.msg }
        if $err != null { log error $err; $failed ++= [$p.name] }
    }
    if ($failed | is-not-empty) { error make {msg: $"failed to start: ($failed | str join ', ')"} }
}

# One line on stderr when the livefix service is not ok (details: `neom doctor`, row host.livefix);
# silent for the launcher's own nested calls (NEOM_NESTED)
def livefix-warn [] {
    if ($env.NEOM_NESTED? | default "") != "" { return }
    let f = root | path join .services livefix status.json
    let state = try { open $f | get -o state | default ok } catch { return }
    if $state != ok { print --stderr $"neom: livefix is ($state): live fixes are not applying \(neom doctor has details\)" }
}

# Run a command's body the way every command runs: no stray XOFF, never as root, and a failure
# printed as `neom: <msg>` plus its hint lines, exit 1 (NEOMOON_DEBUG=1 keeps the full trace)
def --env cli [body: closure] {
    livefix-warn
    # A paused terminal (C-s, XOFF) blocks every print until C-q
    if (is-terminal --stdin) { try { ^stty -ixon } }
    try {
        # Rootless by design: as root it would make root-owned state and a rootful container
        if (^id -u | str trim) == "0" and not ("/run/.containerenv" | path exists) {
            error make {msg: "neom must not run as root; run it as your own user"}
        }
        do --env $body
    } catch {|err| fail $err }
}

# The words of a command group (`homun role ...`) that no subcommand took: none runs `default`
# (null prints the usage), `help`, `-h` and `--help` print the usage, anything else is unknown
def group-cmd [group: string, rest: list<string>, default: any] {
    if ($rest | is-empty) and $default != null { return (do --env $default) }
    if ($rest | is-empty) or $rest.0 in [help -h --help] { return (print (group-usage $group)) }
    error make {msg: $"unknown command '($rest.0)'\n(group-usage $group)"}
}

# An iproute2-style usage of `neom <group>`: every subcommand with the start of its description
def group-usage [group: string]: nothing -> string {
    let rows = scope commands | where name =~ $"^main ($group) [^ ]+$" | sort-by name | each {|c|
        let text = $c.description | lines | get -o 0 | default "" | split row -r '(; |: | \(|, )' | first
        let split = $text | parse -r '^(?<args>.*?)  +(?<what>.*)$'
        let args = if ($split | is-empty) { "" } else { $split.0.args }
        {cmd: ($"($c.name | split row ' ' | last) ($args)" | str trim), what: (if ($split | is-empty) { $text } else { $split.0.what })}
    }
    let width = $rows.cmd | each { str length } | math max
    [$"Usage: neom ($group) <command>" ...($rows | each {|r| $"  ($r.cmd | fill -w $width)  ($r.what)" })] | str join "\n"
}

# Print another command's generated help (`neom open` words with no verb)
def show-help [...path: string] { print (^$nu.current-exe $SELF ...$path --help) }

# A wrapped command (one that takes -f) is not given --help by Nushell: print the generated help and
# stop, before anything is guarded or run
def help-words [rest: list<string>, cmd: string] {
    if ($rest | any {|a| $a in [-h --help] }) { print (help $"main ($cmd)"); exit 0 }
}

# Commands that end or cut running work are refused while it is ongoing (lib/busy.nu) unless the
# words hold `force`, `-f` or `--force`; returns the words without it
def guarded [rest: list<string>, cmd: string, --of: string]: nothing -> list<string> {
    help-words $rest $cmd
    let force = $rest | any {|a| $a in [force -f --force] }
    let words = $rest | where {|a| $a not-in [force -f --force] }
    let line = $"neom ($cmd) ($words | str join ' ')" | str trim
    if $of == null { busy guard $force $NAME $line } else { busy guard --own $force $of $line }
    $rest | where {|a| $a not-in [force -f --force] }
}

# A restart's guard covers every container it recreates: the manager's (with the locks) for all
# or `only manager`, and each enabled role's own work for all or `only <role>`
def guarded-restart [rest: list<string>]: nothing -> list<string> {
    let only = $rest | window 2 | where {|w| $w.0 == only } | get -o 0.1 | default all
    if $only in [all manager] { guarded $rest "container restart" | ignore }
    for r in (side-roles | reject editor editor-b | values | where {|r| ($only in [all $r.role]) and (role-enabled $r.role) }) {
        guarded $rest "container restart" --of $r.name | ignore
    }
    $rest | where {|a| $a not-in [force -f --force] }
}

# The compact status a bare `neom` prints: containers, editor, live/pin, doctor counts, update state
def home-status []: nothing -> string {
    let doc = try { with-env {NEOM_NESTED: 1} { ^$nu.current-exe $SELF doctor json } | complete | get stdout | from json } catch { null }
    let check = {|id| $doc | get -o checks | default [] | where {|c| $c.id | str ends-with $id } | last | get -o summary | default "unknown" }
    let l = try { live read } catch { {state: "off"} }
    let pinned = try { pin read | get -o rev | default "" | str substring 0..6 } catch { "" }
    let counts = $doc | get -o counts
    let health = if $counts == null { "doctor:     unavailable" } else { $"doctor:     ($counts.ok) ok, ($counts.warn) warn, ($counts.fail) fail" }
    let running = {|name| try { if (is-running $name) { "running" } else { "stopped" } } catch { "unknown" } }
    [
        $"containers: manager (do $running $NAME), editor (do $running $EDITOR), editor b (do $running $EDITOR_B)"
        $"editor:     (do $check .editor | str replace -r ' \(.*' '')"
        $"version:    live ($l.state), pin (if $pinned == '' { '-' } else { $pinned })"
        $health
        $"update:     (do $check host.update)"
    ] | str join "\n"
}

# Print the status; on a terminal then a numbered menu, and one key picks the action
def --env home-menu [] {
    print (home-status)
    if not (is-terminal --stdin) { return }
    print "\n  1) open Emacs   2) attach the terminal   3) doctor   4) restart the editor   5) help"
    print -n "key: "
    let key = input listen --types [key] | get code
    print ""
    match $key {
        "1" => { main emacs }
        "2" => { main session attach }
        "3" => { main doctor }
        "4" => { main editor restart }
        "5" => { show-help }
        _ => {}
    }
}

# The launcher: no words show the status and a menu (`neom session attach` attaches to the manager's Claude), or run a
# role's own verbs as `neom <role> <verb>` (start|stop|restart|attach|show|enable|disable) for the
# local roles with a container. `neom <object> --help` lists an object's verbs, `neom <object> <verb> --help`
# one verb's words; every command takes positional keywords, no dashed flags.
def --env main [--version (-V), ...argv: string] {
    cli {
        if $version { return (main version) }
        if ($argv | is-empty) { home-menu; return }
        if $argv == [attach] { return (main session attach) }
        let key = $argv.0
        if $key in [help -h] { return (show-help) }
        if $key in [gpu kvm] { return (main device ...$argv) }
        if $key not-in (side-roles | columns) or ($argv | get -o 1 | default show) not-in $SIDE_VERBS {
            error make {msg: $"unknown command '($argv | str join ' ')'; `neom --help` lists the commands"}
        }
        side-cmd $key ($argv | skip 1)
    }
}

# the checkout's commit and date, and whether it is the published commit the host follows (`neom --version`, `-V`); inside a container the pin is often unknown
def --env "main version" [...rest: string] {
    cli {
        no-args $rest
        let rev = pin head $SCRIPT_DIR
        let pinned = pin read | get -o rev
        let state = if $pinned == null { "pin unknown" } else if $pinned == $rev { "matches the pin" } else { $"pin is ($pinned | str substring 0..11)" }
        print $"($rev | str substring 0..11) (^git -C $SCRIPT_DIR log -1 --format=%cs | str trim), ($state)"
    }
}

# the Manager's container: make sure it runs, stop it, recreate it, print it
def --env --wrapped "main container" [...rest: string] { cli { group-cmd container $rest { main container show } } }

# make sure it runs
def --env "main container start" [...rest: string] { cli { no-args $rest; bus-notice "The user started the manager container (claude-manager)."; try { report check }; up } }

# [force]  stop it; refused while work is ongoing (claude-busy or a held lock), unless force, -f or --force
def --env --wrapped "main container stop" [...rest: string] { cli { no-args (guarded $rest "container stop"); bus-notice "The user stopped the manager container (claude-manager)."; stop-on-purpose } }

# [only manager|editor|editor-a|editor-b|<role>] [with editor] [when changed] [force]  recreate it (and the mechanic's if enabled) so a rebuilt image applies, without attaching; the editor (claude-emacs, and slot b's claude-emacs-b) only when its planned mounts/env changed, or with `with editor` / `only editor` (`editor-a` and `editor-b` for one of them); refused while work is ongoing, unless force (`only editor...` is never refused)
def --env --wrapped "main container restart" [...rest: string] {
    cli {
        # `only editor` recreates the editor's container alone, which has no work to guard
        let rest = if ($rest | window 2 | any {|w| $w.0 == only and $w.1 in [editor editor-a editor-b] }) { $rest | where {|a| $a not-in [force -f --force] } } else { guarded-restart $rest }
        # `only manager` leaves the mechanic's container alone: the form the mechanic's own
        # request is granted as (bin/claude-restart-on-request), so it does not vouch for HEAD
        # `only <role>` is one role's container, the form the rolling update uses (lib/roll.nu);
        # `when changed` then leaves a running container with an unchanged plan alone
        let opts = kw $rest {only: [all manager editor-a ...(enabled-roles | get role)], with: [none editor], when: [always changed]}
        let only = $opts.only
        bus-notice (if $only == all { "The user restarted all containers." } else { $"The user restarted the ($only) container." })
        # Preflight all, stop all, only then start the Manager and the enabled side roles, so
        # they follow the same wrapper update. The editor (the user's Emacs) is recreated only when
        # asked (`only editor`, `with editor`), when its planned arguments changed or when it is down
        # (a restart used to leave a stopped editor stopped).
        let notify = ensure-notify-proxy
        wayland-link
        let editors = editors | each {|e| side-plan $e $notify }
        let plans = (if $only in [all manager] { [(side-plan (manager) $notify)] } else { [] })
            | append (if $only == all { enabled-roles | where {|r| not ($r.cockpit? | default false) } | each {|r| side-plan $r $notify } } else { [] })
            | append (if $only not-in [all manager editor editor-a editor-b] { [(side-plan (side-roles | get $only) $notify)] } else { [] })
            | append ($editors | where {|p| $only in [editor $p.role] or ($only == editor-a and $p.role == editor) or $opts.with == editor or ($only == all and (not (is-running $p.name) or (plan-changed $p))) })
            | where {|p| $opts.when == always or not (is-running $p.name) or (plan-changed $p) }
        if ($plans | is-empty) { log info "Nothing to recreate: running with an unchanged plan"; return }
        log info $"Recreating: ($plans | get name | str join ', ')"
        $plans | each {|p| preflight $p }
        snapshot-before-recreate
        # Staggered, so that an agent always answers: with another agent (the mechanic, the runner)
        # among them, the manager alone first, gated (lib/roll.nu); only once it is healthy the rest,
        # and each agent must pass its gate too. A manager that does not come back leaves the others
        # running. Roles without an agent go in one wave. An agent left out of the restart is waited
        # for first (await-agents), so a lone recreate never overlaps another agent's.
        let first = $plans | where role == manager
        let rest = $plans | where role != manager
        let agents = $rest | where {|p| agent-role $p.role }
        await-agents $plans
        if ($first | is-not-empty) and ($agents | is-not-empty) {
            recreate-wave $first
            let why = roll gate $NAME
            if $why != null {
                request alarm-to mechanic repair $"role-failed: manager does not come up healthy after a restart \(($why)); the other roles were left running"
                error make {msg: $"($why); left running: ($rest | get name | str join ', ')"}
            }
            log info $"($NAME) is healthy; recreating: ($rest | get name | str join ', ')"
            recreate-wave $rest
            let failed = $agents | each {|a| roll gate $a.name } | compact
            if ($failed | is-not-empty) {
                request alarm role-failed $"role-failed: ($failed | str join '; ') after a restart"
                error make {msg: ($failed | str join "; ")}
            }
        } else {
            recreate-wave $plans
        }
    }
}

# [<role>]  print the podman arguments and host preparation a start of that role's container would use (manager by default; editor or any role with a container), starting nothing
def --env "main container plan" [...rest: string] {
    cli {
        arity $rest 0 1 "usage: neom container plan [<role>]"
        print (plan-text ($rest | get -o 0 | default manager))
    }
}

# the role containers a restart covers, one `<role> <container>` per line in the order of a rolling update: the manager first, the mechanic (the repair crew) last
def --env "main container roles" [...rest: string] {
    cli {
        no-args $rest
        let side = enabled-roles | where {|r| not ($r.cockpit? | default false) }
        # The idle slot's container first (lib/roll.nu recreates and gates it before the active one), named editor-a or editor-b
        let eds = editors | each {|e| $e | upsert role (if $e.role == editor { "editor-a" } else { $e.role }) } | sort-by {|e| $e.role == $"editor-(active-slot)" }
        print ([{role: manager, name: $NAME} ...$eds ...($side | where role != mechanic) ...($side | where role == mechanic)] | each {|r| $"($r.role) ($r.name)" } | str join "\n")
    }
}

# build the image
def --env "main container build" [...rest: string] { cli { no-args $rest; need just; just -f ($SCRIPT_DIR | path join justfile) build } }

# Only the bridge to the host's session bus: installs and enables its unit (ensure-notify-proxy),
# which systemd then keeps up. The host service runs this once at its start (host-bus finds the
# user bus socket when the unit has no DBUS_SESSION_BUS_ADDRESS).
def --env "main container bridge" [...rest: string] {
    cli {
        no-args $rest
        host-only
        ensure-notify-proxy | ignore
    }
}

# print its name and whether it runs
def --env "main container show" [...rest: string] { cli { no-args $rest; print {name: $NAME, running: (is-running)} } }

# the terminal of the manager's Claude, over podman: attach
def --env --wrapped "main session" [...rest: string] { cli { group-cmd session $rest null } }

# attach this terminal to the manager's Claude (starts the containers first); detach with C-p C-q
def --env "main session attach" [...rest: string] { cli { no-args $rest; launch-up; attach-session } }

# run  the ExecStart of neomoon.service (`neom host systemd add session`): start the containers
def --env "main service" [...rest: string] {
    cli { if $rest != [run] { error make {msg: "usage: neom service run"} }; service-run }
}

# a plain shell in the container
def --env "main shell" [...rest: string] { cli { no-args $rest; up; exec podman exec -it $NAME /usr/local/bin/nu } }

# the image the role containers run; a new one is built and rolled out by a home-manager switch (the host service follows the pin; `just update` in the checkout on a host without one), never from here
def --env --wrapped "main image" [...rest: string] { cli { group-cmd image $rest { main image show } } }

# the staged and the running image, each role's current and previous image
def --env "main image show" [...rest: string] { cli { image-verb show $rest } }

# <role> [force]  recreate one role's container on the current image and check it against the health gate
def --env "main image retry" [...rest: string] { cli { image-verb retry $rest } }

# <role> [force]  recreate one role's container on its previous image (the last one that passed the health gate)
def --env "main image rollback" [...rest: string] { cli { image-verb rollback $rest } }

# New code and a new image come with a home-manager switch (the host service follows the pin and runs
# `bin/claude-update sync`); here only what acts on the images as they are
def --env image-verb [verb: string, rest: list<string>] {
    host-only
    if (if $verb == show { $rest != [] } else { ($rest | length) not-in [1 2] or ($rest | get -o 1 | default force) != force }) {
        error make {msg: "usage: neom image show | neom image retry|rollback <role> [force]"}
    }
    need podman
    update-env
    nu ($SCRIPT_DIR | path join bin claude-update) $verb ...$rest
}

# the live code: the containers run the container/ of the launcher source's main instead of the pinned checkout (off by default)
def --env --wrapped "main live" [...rest: string] { cli { group-cmd live $rest { main live show } } }

# state, the live and pinned revs, and every commit between them
def --env "main live show" [...rest: string] {
    cli {
        host-only; no-args $rest
        let l = live read
        let pinned = pin read | get -o rev | default ""
        print $"live ($l.state), rev ($l.rev | str substring 0..7), prev ($l.prev | str substring 0..7), pin ($pinned | str substring 0..7)(if $l.why != "" { $', ($l.why)' } else { '' })"
        for c in (live ahead) { print $"  ($c)" }
    }
}

# turn live on: syncs once, and recreates the containers on the live copy (they refuse while work runs)
def --env "main live on" [...rest: string] {
    cli {
        host-only; no-args $rest
        live set true
        let l = live sync
        print $"live ($l.state) ($l.rev | str substring 0..7) ($l.why)"
        if $l.state in [on held] { main container restart } else { print "not live: the containers keep the pinned copy" }
    }
}

# turn live off and recreate the containers on the pinned copy (they refuse while work runs)
def --env "main live off" [...rest: string] {
    cli { host-only; no-args $rest; live set false; main container restart }
}

# <rev>  move live to another commit of the source, in place, no recreate
def --env "main live to" [...rest: string] {
    cli {
        host-only; arity $rest 1 1 "usage: neom live to <rev>"
        let l = live to ($rest | first)
        print $"live ($l.state) ($l.rev | str substring 0..7)"
    }
}

# [dry-run]  maintainer only: publish Neomoon, bump and push the dotfiles pin, wait for their CI, close the inbox issues; dry-run prints the plan and pushes nothing (the flake's `release` app, tools pinned by Nix)
def --env "main release" [...rest: string] {
    cli {
        if $rest not-in [[] [dry-run]] { error make {msg: "usage: neom release [dry-run]"} }
        exec nix --extra-experimental-features "nix-command flakes" run $"path:($SCRIPT_DIR)#release" -- ...$rest
    }
}

# the host service neomoon-host: the one user unit that answers the containers' requests (~/claude/.services/host/requests), keeps the role containers up, checks filed reports and follows the pin (~/.config/neomoon/pin)
def --env --wrapped "main host" [...rest: string] { cli { group-cmd host $rest { main host show } } }

# what the unit runs: the loop, in the foreground
def --env "main host run" [...rest: string] { cli { host-verb run $rest } }

# the unit's state, the pinned commit against the checked-out one, the last 10 requests with their results, recent failures
def --env "main host show" [...rest: string] { cli { host-verb show $rest } }

# [force]  follow the pin and build and roll the image now, in the foreground; a commit whose sync failed is tried again; force moves the checkout over unpublished commits
def --env "main host sync" [...rest: string] { cli { host-verb sync $rest } }

# [<rev>|off]  run a commit of the local checkout (default its main) on this host instead of the switch's pin: the host service fetches it from ~/claude/_tools/homun, no publish needed; off goes back to the switch's pin; then `neom host sync`
def --env "main host pin" [...rest: string] {
    cli {
        host-only; arity $rest 0 1 "usage: neom host pin [<rev>|off]"
        if ($rest | get -o 0) == off { rm -f (pin local-file); print "local pin off: the host follows the switch's pin; neom host sync applies it"; return }
        let src = live origin
        let r = ^git -C $src rev-parse --verify $"($rest | get -o 0 | default main)^{commit}" | complete
        if $r.exit_code != 0 { error make {msg: $"($rest | get -o 0 | default main) is no commit of ($src)"} }
        let rev = $r.stdout | str trim
        mkdir (pin local-file | path dirname)
        {rev: $rev, url: $src} | to json | save -f (pin local-file)
        print $"local pin ($rev | str substring 0..11) from ($src); neom host sync applies it now"
    }
}

def --env host-verb [verb: string, rest: list<string>] {
    host-only
    if ($verb == sync and $rest not-in [[] [force]]) or ($verb != sync and $rest != []) { error make {msg: "usage: neom host run | show | sync [force]"} }
    need git podman
    exec nu ($SCRIPT_DIR | path join bin neom-host) $verb ...$rest
}

# add|del|show [session|allow]  install and start neomoon-host.service in ~/.config/systemd/user, remove it, or print its state; with `session` the same for neomoon.service, which starts the containers and a detached session outside any graphical login (formerly `neom service`); with `allow` for neomoon-ask.service and neomoon-sign.service, the verifier and the popup that allow a permission request (the home-manager module installs these two itself)
def --env "main host systemd" [...rest: string] {
    cli {
        host-only
        match $rest {
            [add] => { host-unit-add }
            [del] => { host-unit-del }
            [show] | [] => { print (host-unit-show) }
            [add session] => { service-add }
            [del session] => { service-del }
            [show session] => { print (service-show) }
            [add allow] => { allow-add }
            [del allow] => { allow-del }
            [show allow] => { print (allow-show) }
            _ => { error make {msg: "usage: neom host systemd add|del|show [session|allow]"} }
        }
    }
}

# Tell the Manager over the bus (the host's door, `neom-msg send`) that a mount or port changed; a failed send stays silent.
def bus-notice [text: string] {
    try { ^sh ($SCRIPT_DIR | path join bin neom-msg) send manager watch $text out+err> /dev/null }
}

# host paths bound into the container
def --env --wrapped "main mount" [...rest: string] { cli { group-cmd mount $rest { main mount show } } }

# <path> [ro|rw] [for 7d|until 2026-12-31|forever]  bind a path, read-only unless rw; it survives recreates until its expiry, 8 hours when none is given
def --env "main mount add" [...rest: string] {
    cli {
        host-only
        arity $rest 1 null "usage: neom mount add <path> [ro|rw] [for <duration>|until <date>|forever]"
        let tail = $rest | skip 1
        let has_mode = ($tail | is-not-empty) and ($tail.0 in $mounts.MODES)
        let mode = if $has_mode { $tail.0 } else { "ro" }
        let words = if $has_mode { $tail | skip 1 } else { $tail }
        if ($words | is-not-empty) and ($words.0 not-in [for until forever]) {
            error make {msg: $"mount mode must be one of ($mounts.MODES | str join '|'), not '($words.0)'"}
        }
        let until = mounts parse-expiry $words (date now | format date "%s" | into int)
        mounts add $NAME ($rest.0 | path expand) $mode $until
        bus-notice $"The user mounted ($rest.0 | path expand) \(($mode)\)."
    }
}

# <path> [force]  unbind a path; refused while work is ongoing (claude-busy or a held lock), unless force, -f or --force
def --env --wrapped "main mount del" [...rest: string] {
    cli {
        help-words $rest "mount del"
        host-only
        let rest = guarded $rest "mount del"
        arity $rest 1 1 "usage: neom mount del <path>"
        mounts remove $NAME ($rest.0 | path expand)
        bus-notice $"The user unmounted ($rest.0 | path expand)."
    }
}

# list the mounts
def --env "main mount show" [...rest: string] { cli { host-only; no-args $rest; print (mounts list $NAME) } }

# forwarded ports
def --env --wrapped "main port" [...rest: string] { cli { group-cmd port $rest { main port show } } }

# <spec> [from container|host] [scope host|lan]  open a port
def --env "main port add" [...rest: string] {
    cli {
        host-only
        arity $rest 1 null "usage: neom port add <spec> [from container|host] [scope host|lan]"
        let opts = kw ($rest | skip 1) {from: $ports.FROM, scope: $ports.SCOPE}
        ports open-port $NAME $rest.0 $opts.from $opts.scope
        bus-notice $"The user opened port ($rest.0)."
    }
}

# <spec> [from container|host] [force]  close a port; refused while work is ongoing (claude-busy or a held lock), unless force, -f or --force
def --env --wrapped "main port del" [...rest: string] {
    cli {
        help-words $rest "port del"
        host-only
        let rest = guarded $rest "port del"
        arity $rest 1 null "usage: neom port del <spec> [from container|host]"
        let opts = kw ($rest | skip 1) {from: $ports.FROM}
        ports close $rest.0 $opts.from
        bus-notice $"The user closed port ($rest.0)."
    }
}

# list the ports; state says whether each relay is listening for the running container
def --env "main port show" [...rest: string] { cli { host-only; no-args $rest; print (ports list $NAME) } }

# bcachefs snapshots of ~/claude/.bare and ~/claude/.services (the justfile's snap recipes)
def --env --wrapped "main snap" [...rest: string] { cli { group-cmd snap $rest { main snap show } } }

# list the snapshot ids, newest first; (legacy) marks whole-~/claude ones from before .build had its own subvolume
def --env "main snap show" [...rest: string] { cli { host-only; no-args $rest; snap-just snaps } }

# [label]  take a read-only snapshot now
def --env "main snap take" [...rest: string] {
    cli { host-only; arity $rest 0 1 "usage: neom snap take [label]"; snap-just snap ...$rest }
}

# [keep] [keep-pre] [legacy]  delete old snapshots: all but the newest keep (48) hourly and keep-pre (10) pre-recreate ones; legacy also deletes every legacy one (they hold old build output)
def --env "main snap prune" [...rest: string] {
    cli {
        host-only
        let legacy = "legacy" in $rest
        let nums = $rest | where $it != legacy
        arity $nums 0 2 "usage: neom snap prune [keep] [keep-pre] [legacy]"
        if ($nums | any {|n| $n !~ '^[0-9]+$' }) { error make {msg: "keep and keep-pre are numbers"} }
        snap-just snap-prune ...$nums
        if $legacy { snap-just snap-prune-legacy 0 }
        print (^df -h ($env.HOME | path join claude) | lines | last)
    }
}

# <id>  delete one snapshot (both subvolumes' copies, or a legacy one)
def --env "main snap del" [...rest: string] {
    cli { host-only; arity $rest 1 1 "usage: neom snap del <id>"; snap-just snap-delete $rest.0 }
}

# <id> [dest]  copy a snapshot to ~/claude-restore/<id> (or dest), never in place
def --env "main snap restore" [...rest: string] {
    cli { host-only; arity $rest 1 2 "usage: neom snap restore <id> [dest]"; snap-just snap-restore ...$rest }
}

def snap-just [recipe: string, ...args: string] {
    need just
    ^just -f ($SCRIPT_DIR | path join justfile) $recipe ...$args
}

# gpu|kvm [on|off|show]  pass /dev/dri (gpu) or /dev/kvm (kvm) into the container: on declares it and off removes it, both apply at the next recreate (`container restart`); show (the default) prints on|off and whether the running container has the node. `neom gpu ...` and `neom kvm ...` work too
def --env "main device" [...rest: string] {
    cli {
        host-only
        arity $rest 1 2 "usage: neom device gpu|kvm [on|off|show]"
        let device = $rest.0
        if $device not-in [gpu kvm] { error make {msg: "usage: neom device gpu|kvm [on|off|show]"} }
        match ($rest | get -o 1 | default show) {
            on => { device-set $device true }
            off => { device-set $device false }
            show => { device-show $device (if $device == gpu { "/dev/dri" } else { "/dev/kvm" }) }
            _ => { error make {msg: "usage: neom device gpu|kvm [on|off|show]"} }
        }
    }
}

def device-show [device: string, node: string] {
    let live = if (is-running $NAME) {
        (podman inspect $NAME --format '{{json .HostConfig.Devices}}' | complete).stdout | str contains $node
    } else { false }
    let on = if $device == gpu { gpu-enabled } else { kvm-enabled }
    print $"(if $on { 'on' } else { 'off' }); running container has ($node): ($live)"
}

# the roles: built-in (roles/roles.toml) and host-local (~/.config/neomoon/roles/<key>.json, docs/custom-roles.md)
def --env --wrapped "main role" [...rest: string] { cli { group-cmd role $rest null } }

# list every role, marking local ones (override or new)
def --env "main role show" [...rest: string] {
    cli {
        no-args $rest
        let local = roles local
        let shipped = roles shipped
        print (roles load | transpose key role | each {|r| {
            key: $r.key, name: ($r.role.name? | default ""), status: ($r.role.status? | default "")
            local: (if $r.key not-in ($local | columns) { "" } else if $r.key in ($shipped | columns) { "override" } else { "new" })
            container: ($r.role.container? | default false)
        } })
    }
}

# <key>  write a local role file to edit: an override of a built-in role, else a new role
def --env "main role add" [...rest: string] {
    cli {
        host-only
        if ($rest | length) != 1 or not ($rest.0 =~ '^[a-z][a-z0-9-]*$') { error make {msg: "usage: neom role add <key>  (lowercase letters, digits, -)"} }
        let f = roles file $rest.0
        if ($f | path exists) { error make {msg: $"($f) exists already"} }
        let shipped = roles shipped
        mkdir (roles dir)
        # An override starts empty (only the fields it sets change), a new role from the scaffold
        (if $rest.0 in ($shipped | columns) { {name: ($shipped | get $rest.0 | get name)} } else { roles scaffold $rest.0 }) | to json | save $f
        log info $"wrote ($f); edit it, then `neom container restart` \(a role with "container": true then runs as homun-($rest.0)\)"
    }
}

# <key>  remove a local role file (and stop its container)
def --env "main role del" [...rest: string] {
    cli {
        host-only
        arity $rest 1 1 "usage: neom role del <key>"
        let f = roles file $rest.0
        if not ($f | path exists) { error make {msg: $"($rest.0) is not a local role \(no ($f)\)"} }
        let own = side-roles | get -o $rest.0
        if $own != null and $rest.0 not-in (roles shipped | columns) and (is-running $own.name) { stop-on-purpose $own.name }
        rm $f
    }
}

# <key> [headless|terminal]  show or set how the role's session runs, live and without a recreate: terminal is Claude Code's own interface in its tab; headless is `claude -p` behind the session broker, shown in Neomoon, with a read-only view of its stream in the tab. The same session is resumed; the turn it was in is interrupted
def --env "main role mode" [...rest: string] {
    cli {
        # How the role's session runs (container/start.sh, "Session mode"): the file is on the
        # shared mount, so this works on the host and in any container, and applies live
        let known = roles load | columns
        if ($rest | is-empty) or ($rest | length) > 2 or $rest.0 not-in $known or (($rest | length) == 2 and $rest.1 not-in [headless terminal]) {
            error make {msg: $"usage: neom role mode <key> [headless|terminal], a role of: ($known | str join ', ')"}
        }
        let dir = root | path join .services $rest.0
        if ($rest | length) == 2 { $"($rest.1)\n" | store ($dir | path join session-mode) }
        let first = {|name| let f = $dir | path join $name; if ($f | path exists) { open --raw $f | lines | get -o 0 | default "" } else { "" } }
        let asked = do $first session-mode
        let running = do $first session-running
        print $"asked: (if $asked == '' { 'the role default' } else { $asked })  running: (if $running == '' { 'unknown (its start.sh does not report it yet: restart that container once)' } else { $running })"
    }
}

# <key>  start the container of a role that has one (the mechanic's, a local role with "container": true)
def --env "main role start" [...rest: string] { cli { role-verb start $rest } }

# <key>  start that role's container with the Manager's and recreate it with every `container restart` (the runner's, for example)
def --env "main role enable" [...rest: string] { cli { role-verb enable $rest } }

# <key>  no longer start that role's container with the Manager's; a running one keeps running
def --env "main role disable" [...rest: string] { cli { role-verb disable $rest } }

# <key> [force]  stop it; refused while that container has work (its claude-busy), unless force
def --env --wrapped "main role stop" [...rest: string] { cli { role-verb stop (guarded-role $rest "role stop") } }

# <key> [force]  recreate it; refused while that container has work (its claude-busy), unless force
def --env --wrapped "main role restart" [...rest: string] { cli { role-verb restart (guarded-role $rest "role restart") } }

# `guarded` for `role stop|restart <key>`: only that role's container is read; no key or an unknown
# one passes through for role-verb's usage error
def guarded-role [rest: list<string>, cmd: string]: nothing -> list<string> {
    help-words $rest $cmd
    let seated = side-roles | reject editor editor-b
    let key = $rest | where {|a| $a not-in [force -f --force] } | get -o 0
    if $key == null or $key not-in ($seated | columns) { return ($rest | where {|a| $a not-in [force -f --force] }) }
    guarded $rest $cmd --of ($seated | get $key).name
}

# <key> [via claude|shell]  attach to it; a role whose seat is a pane has its session started in the container it lives in (a second one is refused)
def --env "main role attach" [...rest: string] { cli { role-verb attach $rest } }

def --env role-verb [verb: string, rest: list<string>] {
    if $verb == attach and (pane-role ($rest | get -o 0)) != null {
        # A role whose seat is a pane: its session is the launcher every role starts with, run
        # in the container of the role its manifest names
        let pane = pane-role $rest.0
        no-args ($rest | skip 1)
        if not (roles enabled $rest.0) { error make {msg: $"($rest.0) is not enabled on this host: add it to roles in the host config"} }
        exec podman exec -it --env TERM --env $"CLAUDE_ROLE=($rest.0)" $pane sh /opt/homun/start.sh
    }
    let seated = side-roles | reject editor editor-b
    if ($rest | is-empty) or $rest.0 not-in ($seated | columns) { error make {msg: $"usage: neom role ($verb) <key>, a role with a container of its own: ($seated | columns | str join ', ')"} }
    side-verb ($seated | get $rest.0) $verb ($rest | skip 1)
}

# Run one verb of a side role's container (`neom mechanic stop`): no verb shows it, help prints the verbs
def --env side-cmd [key: string, rest: list<string>] {
    let verb = $rest | get -o 0 | default show
    if $verb in [help -h --help] {
        return (print $"Usage: neom ($key) [($SIDE_VERBS | str join '|')]\n  stop and restart are refused while that container has work \(its claude-busy\) unless force, except the editor's; attach takes [via claude|shell]")
    }
    if $verb not-in $SIDE_VERBS { error make {msg: $"unknown command '($verb)'; neom ($key) help lists the verbs"} }
    let rest = $rest | skip 1
    # The guard reads only the target container's claude-busy; the editor's container has no work
    # to guard, so its stop and restart only drop the force words
    let rest = if $verb not-in [stop restart] { $rest } else if $key == editor { $rest | where {|a| $a not-in [force -f --force] } } else { guarded $rest $"($key) ($verb)" --of (side-roles | get $key).name }
    # `neom editor ...` covers both slots' containers (attach and the rest go to slot a's)
    for r in (if $key == editor and $verb != attach { editors } else { [(side-roles | get $key)] }) { side-verb $r $verb $rest }
}

# [start|stop|restart|attach|show|enable|disable]  the mechanic's container, claude-mechanic (the mechanic tab); `neom mechanic help` lists the verbs
def --env --wrapped "main mechanic" [...rest: string] { cli { side-cmd mechanic $rest } }

# [start|stop|restart|attach|show]  Emacs's containers, claude-emacs and slot b's claude-emacs-b (the verbs cover both, attach slot a's; always started with the Manager's; `neom emacs` opens a frame), plus use and tty below
def --env --wrapped "main editor" [...rest: string] { cli { side-cmd editor $rest } }

# [a|b|gnu]  which Emacs daemon is active, the user's: the Neomacs slot a (the default, also `neo`) or b; the other slot is for agents to develop and test in; gnu is the backup; no word shows it
def --env "main editor use" [...rest: string] {
    cli {
        host-only
        arity $rest 0 1 "usage: neom editor use [a|b|gnu]"
        let word = $rest | get -o 0 | if $in in [neo neomacs] { "a" } else { $in }
        if $word != null and $word not-in [gnu a b] { error make {msg: "usage: neom editor use [a|b|gnu]"} }
        # GNU Emacs, the backup, runs only while chosen: its `disabled` marker keeps it off on boot
        let off = root | path join .services emacs disabled
        if $word == gnu {
            rm -f $off
            try { if (is-running $EDITOR) { podman exec $EDITOR claude-services start emacs | complete | ignore } }
        } else if $word in [a b] {
            touch $off
        }
        ^python3 -I ($SCRIPT_DIR | path join container editor-socket) ...(if $word == null { [show] } else { [use $word] })
        if $word in [a b] { log info "GNU Emacs stays off from the next editor start (neom editor use gnu turns the backup on)" }
        if $word != null { log info "New calls follow it at once, and the slots within 5 seconds (the slot that becomes active takes the compose drafts, the other goes quiet: no alarms, messages or approvals, no animation); open frames stay on their daemon; `neom emacs` opens one on the active slot" }
    }
}

# [a|b [on|off [roles]]]  which tree a Neomacs slot runs: on is the new one (container/emacs-next; roles are the comma-separated roles it follows, manager by default), off the old one; no word shows both slots. Takes effect at the slot's next start (`neom editor restart`)
def --env "main editor next" [...rest: string] {
    cli {
        host-only
        arity $rest 0 3 "usage: neom editor next [a|b [on|off [roles]]]"
        let dirs = {a: claude-neomacs, b: claude-neomacs-b}
        let marker = {|slot| root | path join .services ($dirs | get $slot) next }
        let slot = $rest | get -o 0
        if $slot != null and $slot not-in [a b] { error make {msg: "usage: neom editor next [a|b [on|off [roles]]]"} }
        let word = $rest | get -o 1
        if $word != null and $word not-in [on off] { error make {msg: "usage: neom editor next [a|b [on|off [roles]]]"} }
        if $word == null {
            for s in ($slot | if $in == null { [a b] } else { [$in] }) {
                let file = do $marker $s
                let state = if ($file | path exists) { $"new tree, roles: (open --raw $file | lines | get -o 0 | default '')" } else { "old tree" }
                print $"slot ($s): ($state)"
            }
            return
        }
        let file = do $marker $slot
        if $word == off {
            rm -f $file
            log info $"slot ($slot) runs the old tree from its next start; `neom editor restart` restarts the editor now"
        } else {
            $"($rest | get -o 2 | default manager)\n" | save -f $file
            log info $"slot ($slot) runs the new tree from its next start; `neom editor next ($slot) off` and a restart go back"
        }
    }
}

# an Emacs frame in this terminal (emacsclient -t), e.g. over SSH from the phone
def --env "main editor tty" [...rest: string] {
    cli {
        # A terminal frame of the daemon in this terminal (an SSH session from the phone): emacsclient
        # runs inside the container so the daemon can open its pty; TERM and COLORTERM go along
        host-only
        no-args $rest
        ensure-container (side-plan (editor) null)
        let socket = $env.HOME | path join claude .services emacs socket
        let term = $env.TERM? | default xterm-256color
        let color = $env.COLORTERM? | default ""
        exec podman exec -it -e $"TERM=($term)" -e $"COLORTERM=($color)" $EDITOR /nix/var/nix/profiles/emacs/bin/emacsclient -t -s $socket
    }
}

# <url> [name]  clone a repository into ~/claude/.bare
def --env "main clone" [...rest: string] {
    cli {
        host-only
        arity $rest 1 2 "usage: neom clone <url> [name]"
        let repo = clone (root | path join .bare) $rest.0 ($rest | get -o 1)
        log info $'Cloned into ($repo)'
    }
}

# The fast path of `neom emacs`: the host's own neomacsclient on the selected Neomacs slot's socket
# (editor/use: `neomacs` is slot a, `b` is slot b; gnu, a missing client or a missing socket is no
# fast path). True when a frame opened; false leaves the container route to do it
def emacs-host-client [rest: list<string>]: nothing -> bool {
    let services = $env.HOME | path join claude .services
    let word = try { open --raw ($services | path join editor use) | str trim } catch { "neomacs" }
    let dir = match $word { "neomacs" | "" => "claude-neomacs", "b" => "claude-neomacs-b", _ => { return false } }
    let socket = $services | path join $dir socket
    if not ($socket | path exists) { return false }
    let target = if ($rest | is-empty) {
        [-e "(claude-frame-start)"]
    } else {
        [...(if ($rest | length) > 1 { [$"+($rest.1)"] } else { [] }) ($rest.0 | path expand)]
    }
    # The daemon names the frame (server-after-make-frame-hook, neomoon-frame-restore.el)
    try { (^neomacsclient -s $socket -n -c ...$target | complete).exit_code == 0 } catch { false }
}

# [<file> [<line>]]  open an Emacs frame; with Neomacs selected, first through the host's neomacsclient (fast), else through the editor container
def --env "main emacs" [...rest: string] {
    cli {
        host-only
        arity $rest 0 2 "usage: neom emacs [<file> [<line>]]"
        if (emacs-host-client $rest) { return }
        wayland-heal
        let target = [($rest | get -o 0 | if $in != null { path expand }) ($rest | get -o 1)] | compact
        nu ($SCRIPT_DIR | path join bin claude-emacs) frame ...$target
    }
}

# run ~/claude/.bin/<name> [args...] on the host; no name or show lists them; `run -- <command> [args...]` runs any command as a task with its elapsed time, last output line, progress (cargo, nix, tests, rsync, pv) and exit code
def --env "main cmd" [...rest: string] { cli { host-only; bin-cmd run $rest } }

# like cmd, but copy ~/claude/.bin/<name> [args...] (its full path, or the string of its `let remote = '...'` line) to the Wayland clipboard instead of running it, after showing it and asking y/N
def --env "main clip" [...rest: string] { cli { host-only; bin-cmd clip $rest } }

# [run|off|private|show] [name] [shell]  the shared host terminal (core/neomoon-term): `run` (the default) puts your shell under a pty the manager can read and pre-type into, and you press RET; `private` toggles the mirror, `off` stops it, `show` prints the pending proposal
def --env "main term" [...rest: string] { cli { host-only; term-cmd $rest } }

# [watch|<ask-id>]  the host signer (core/neomoon-sign, docs/ask-sign.md): show askd's open permission asks in a popup, one at a time (`watch`, the default), or one ask; you hold Allow, or click Deny or Later, with the pointer. Nothing on the command line answers
def --env "main sign" [...rest: string] { cli { host-only; sign-cmd $rest } }

# <file> [for <duration>]  give a host file to anyone as one https link (copied to the clipboard), default 24h; `list` shows live links, `del <token>` removes one
def --env "main share" [...rest: string] { cli { host-only; share-cmd $rest } }

# <file> [for <duration>] [close grace|confirm|bytes]  stream a host file to anyone through one link, waiting here until it closes (C-c ends it); `list`, `stop <id>`
def --env "main send" [...rest: string] { cli { host-only; send-cmd $rest } }

# the remote Neomoon (its Elisp in another Emacs, e.g. Android Emacs over the VPN): its gateway at /neomoon-gateway/ behind the proxy and the device keys it accepts
def --env --wrapped "main open" [...rest: string] { cli { group-cmd open $rest null } }

# add <name> [secrets] [approve] [readonly] [alarms] | del <name> | show  a device key (printed once) and what it may do: secrets sends secret-widget values, approve answers permission prompts, readonly only reads, alarms gets the user's alarms; the first device starts the gateway, deleting the last stops it; add also prints the device's init.el lines
def --env "main open device" [...rest: string] { cli { host-only; cockpit-device $rest } }


# [file] <title> [with logs] | show [n] | reply <n> <text> | check  file a bug report as an issue in the private repo of host config key report.repo; the body comes from stdin or $EDITOR; `with logs` adds redacted tails of the start, update and supervisor logs; show lists this host's reports or one thread, reply comments, check reports closed fixes and replies; token in ~/.config/neomoon/report-token (mode 600); never put personal names, role names or identities, usernames or host-identifying details in a report (use role words and generic placeholders)
def --env "main report" [...rest: string] {
    cli {
        # inside a container the host files it: the spool client, the token stays on the host
        if (hostcfg in-container) { ^python3 ($SCRIPT_DIR | path join bin homun-report) ...$rest } else { report $rest }
    }
}

# <branch> [<worktree>] [wait <s>] [as <role>] [priority] | queue  land a branch on main through the merge queue (bin/neom-land): lease, rebase, fast gate, plugin bump, fast-forward; `queue` lists the entries
def --env --wrapped "main land" [...rest: string] {
    cli {
        exec python3 ($SCRIPT_DIR | path join bin neom-land) ...(if ($rest | is-empty) { [queue] } else { $rest })
    }
}

# list|add|state|note ...  the tracker's own CLI, run in the manager's container (podman exec claude-manager tracker ...)
def --env --wrapped "main tracker" [...rest: string] {
    cli {
        if (hostcfg in-container) { exec tracker ...$rest }
        exec podman exec $NAME tracker ...$rest
    }
}

const SECRET_PATTERN = '(?i)(sk-[a-z0-9_-]{16,}|gh[pousr]_[a-z0-9]{20,}|github_pat_|xox[bpas]-|AKIA[0-9A-Z]{12,}|-----BEGIN|(password|passwd|secret|token|api[_-]?key)\s*[:=])'

# The decision log with ENTRY put above the newest entry (below the header)
def decision-insert [log: string, entry: string]: nothing -> string {
    let at = $log | str index-of "\n* "
    if $at < 0 { $"($log | str trim --right)\n\n($entry)\n" } else { $"($log | str substring 0..$at)($entry)\n\n($log | str substring ($at + 1)..)" }
}

# The Org entry for the decision log: `* YYYY-MM-DD HH:MM Title`, then Decision, Why, See
def decision-entry [when: string, title: string, decision: string, why: string, see: string]: nothing -> string {
    [$"* ($when) ($title)" $"- Decision: ($decision)" ...(if $why == "" { [] } else { [$"- Why: ($why)"] }) ...(if $see == "" { [] } else { [$"- See: ($see)"] })] | str join "\n"
}

# "<title>" "<decision>" ["<why>"] ["<see>"]  add an entry on top of ~/claude/context/decisions.org (the decision log); refused when it looks like a secret
def --env "main decide" [...rest: string] {
    cli {
        arity $rest 2 4 'usage: neom decide "<title>" "<decision>" ["<why>"] ["<see>"]'
        if ($rest | any {|w| $w =~ $SECRET_PATTERN }) { error make {msg: "that looks like a secret or a credential: the decision log holds none"} }
        let file = root | path join context decisions.org
        if not ($file | path exists) { error make {msg: $"no decision log at ($file)"} }
        let entry = decision-entry (date now | format date "%Y-%m-%d %H:%M") $rest.0 $rest.1 ($rest | get -o 2 | default "") ($rest | get -o 3 | default "")
        decision-insert (open --raw $file) $entry | save -f $file
        log info $"Added to ($file)"
    }
}

# [show]  the board's rows (what Neomoon's agents page shows) for a host shell, from the editor's `board get`
def --env "main agents" [...rest: string] {
    cli {
        arity $rest 0 1 "usage: neom agents [show]"
        let r = ^$nu.current-exe ($SCRIPT_DIR | path join bin neom-emacs) --target live board get | complete
        if $r.exit_code != 0 { error make {msg: $"board get failed: ($r.stderr | str trim)"} }
        let rows = try { $r.stdout | from json } catch { null }
        if ($rows | describe) =~ '^(list|table)' { print $rows } else { print ($r.stdout | str trim) }
    }
}

# ask the editor to load the Elisp changed since the last live.json move (`live reload`), without waiting for the next landing to be noticed
def --env "main reload" [...rest: string] {
    cli {
        no-args $rest
        exec $nu.current-exe ($SCRIPT_DIR | path join bin neom-emacs) --target live live reload
    }
}

# add --kind K --title T --summary S [--project P] [--link P]... [--image P]... [--decision 'id|question|opt1,opt2|recommended']... | list [--status unread|read|done] | set <id> read|done | decide <id> <decision> <option>  the review inbox: one entry per finished result for the user to read (kinds research, prototype, design, feature, fix, review), kept in ~/claude/.services/reviews/reviews.jsonl and shown on Neomoon's Reviews page; add pushes one short note to the user
def --env --wrapped "main review" [...rest: string] {
    cli {
        if ($rest | is-empty) { return (show-help review) }
        exec $nu.current-exe ($SCRIPT_DIR | path join bin neom-review) ...$rest
    }
}

# resume <id> [queue] | list [<state>] | get <id> | <verb> ...  the durable task list (agents, builds, commands, services; ~/claude/.services/tasks/records): resume prints a lost task's brief, worktree and branch, or its command, and queue hands it to a worker; the other verbs are the daemon's task verbs
def --env --wrapped "main task" [...rest: string] {
    cli {
        if ($rest | is-empty) { return (show-help task) }
        exec python3 ($SCRIPT_DIR | path join container neomoon-task) ...$rest
    }
}

# [json|ask]  the health of every container, service and component, one check each with a status (ok, warn, fail, unknown), the key facts and a hint when it is not ok; json prints the checks as one object; exit 1 when a check fails; ask (or --ask), and any failure on the host, also sends the Manager a help request over the bus
def --env --wrapped "main doctor" [...rest: string] {
    cli {
        let rest = $rest | each {|a| if $a == "--ask" { "ask" } else { $a } }
        if $rest not-in [[] [json] [ask]] { error make {msg: "usage: neom doctor [json|ask]"} }
        exec nu ($SCRIPT_DIR | path join container homun-doctor) ...$rest
    }
}

# [run] [name <n>] [error <regex>|none] [tail <lines>] -- <cmd...> | list | show [<id>]  run a host command and alarm the Manager when it fails or logs an error (tee to ~/claude/.services/watch/runs/; `run` may be left out); list the recent runs; show one run with its event and log tail
def --env --wrapped "main watch" [...rest: string] {
    cli {
        if ($rest | is-empty) { return (show-help watch) }
        host-only
        let rest = if $rest.0 in [run list show] { $rest } else { ["run" ...$rest] }
        exec $nu.current-exe ($SCRIPT_DIR | path join bin claude-watch) ...$rest
    }
}

# Print a user-facing error as `neom: <msg>` plus its hint lines and exit 1, without Nushell's
# error box and source spans; NEOMOON_DEBUG=1 keeps the full trace.
def fail [err: record] {
    if (env2 NEOMOON_DEBUG HOMUN_DEBUG | is-not-empty) { error make $err.raw }
    let lines = $err.msg | lines | enumerate | each {|l| if $l.index == 0 { $"neom: ($l.item)" } else { $l.item } }
    print -e ($lines | str join "\n")
    exit 1
}
