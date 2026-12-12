use ns.nu
use hostcfg.nu
use homuncfg.nu
use roles.nu

# A relay is `from container` (the host's port reaches the container's, the
# default) or `from host` (the container's port reaches the host's). Its
# `scope` is where the host side of a `from container` relay listens: `host`
# (127.0.0.1) or `lan` (0.0.0.0, every interface).
export const FROM = [container host]
export const SCOPE = [host lan]

# A `from host` relay is made for every live container, each with a unit of its own. A `from
# container` relay holds a host port, which one container can have: only the primary role's. A box
# (seat kind box) is no live container: it gets only the `from host` relays of the ports its
# `box.host_ports` lists, and no others.

export def --env open-port [container: string, spec: string, from: string, scope: string] {
    if $from == host and $scope == lan {
        error make {msg: "scope lan only applies to relays from the container: a relay from the host listens on the container's loopback"}
    }

    let port = parse-spec $spec $from | merge {scope: $scope}
    refuse-declared $port

    load
    | where { |p| (slug $p) != (slug $port) }
    | append $port
    | store

    if (running $container) and (serves $port $container) {
        stop $port $container
        start $port $container (ns pid $container)
    }
}

export def close [spec: string, from: string] {
    let port = parse-spec $spec $from
    refuse-declared $port

    for container in (live) { stop $port $container }

    load
    | where { |p| (slug $p) != (slug $port) }
    | store
}

# `state` says whether each relay really serves the container: `listening` (the host side of a relay
# from the container has its socket), `active` (a relay from the host: its socket is inside the
# container) or `down: <why>`; while it is stopped, only what systemd says.
export def list [container: string]: nothing -> table {
    let pid = try { ns pid $container } catch { null }
    load
    | each { |p| {spec: (format-spec $p), from: $p.from, scope: $p.scope, state: (state $p $container $pid), source: (if ($p.nix? | default false) { "(nix)" } else { "" })} }
}

# The containers that get relays: the roles whose manifest has live mounts, and the boxes with host ports
export def live []: nothing -> list<string> {
    roles seated | where { ($in.manifest.access?.live_mounts? | default false) or ($in.kind == box and (host-ports $in) != []) } | get name
}

# A container's start: stop its relays; the primary's also forgets the saved ones
export def reset [container: string] {
    for port in (load) { stop $port $container }
    if $container == (roles primary-name) { [] | store }
}

# Start the relays of the container
export def --env apply [container: string]: nothing -> list<string> {
    heal $container
}

# Start again every relay that does not serve the running container: its unit died, it was started
# for an earlier start of the container (`podman start` and `podman restart` give the container a
# new network namespace, which the old relay cannot reach) or nothing listens on its host port.
# Returns one `<spec>: <why>` per relay it restarted, `<spec>: failed: <error>` for one that could
# not be started (the others are still tried); nothing while the container is stopped. The host
# service runs it on every supervise tick.
export def --env heal [container: string]: nothing -> list<string> {
    let pid = try { ns pid $container } catch { return [] }
    load | where { serves $in $container } | each {|port|
        let why = fault $port $container $pid
        if $why != null {
            stop $port $container
            try { start $port $container $pid; $"(format-spec $port): ($why)" } catch {|err| $"(format-spec $port): failed: ($err.msg)" }
        }
    } | compact
}

# Fail before a restart stops the old container: the file must parse
export def check [] {
    load | ignore
}

def parse-spec [spec: string, from: string]: nothing -> record {
    # A bare port means the same port on both sides
    let spec = $spec | str replace -r '^(\d+)(/tcp|/udp)?$' '$1:$1$2'
    let parsed = $spec | parse --regex '^(?<host>\d+):(?<container>\d+)(?:/(?<proto>tcp|udp))?$'
    if ($parsed | is-empty) {
        error make {msg: $"invalid port spec '($spec)', expected <port> or <host>:<container>[/tcp|/udp]"}
    }

    let p = $parsed | first
    let host = $p.host | into int
    let container = $p.container | into int

    for n in [$host $container] {
        if $n < 1 or $n > 65535 {
            error make {msg: $"port ($n) out of range in '($spec)'"}
        }
    }

    {
        host: $host
        container: $container
        proto: (if ($p.proto | is-empty) { "tcp" } else { $p.proto })
        from: $from
    }
}

def format-spec [port: record]: nothing -> string {
    $"($port.host):($port.container)/($port.proto)"
}

def load []: nothing -> list {
    let saved = homuncfg read port [] | each { upgrade }
    # Ports the host config declares are always there and win over a saved relay of the same unit
    let declared = declared
    $declared | append ($saved | where {|s| (slug $s) not-in ($declared | each { slug $in }) })
}

# The relays the host config declares (the Nix module's option `ports`), marked `nix`
def declared []: nothing -> list {
    hostcfg value ports [] | each { default tcp proto | default container from | upgrade | insert nix true }
}

def refuse-declared [port: record] {
    if (slug $port) in (declared | each { slug $in }) {
        error make {msg: $"port (format-spec $port) from ($port.from) is declared in the Nix config \(option ports\): remove it there and switch"}
    }
}

# Files written before `from` and `scope` existed have `from_host: bool`
# instead; the next `store` rewrites them in the current shape
def upgrade []: record -> record {
    let port = $in
    let port = if "from_host" in $port {
        $port | reject from_host | insert from (if $port.from_host { "host" } else { "container" })
    } else {
        $port
    }
    $port | default host scope
}

# Only the relays added by hand are saved; the declared ones come from the host config
def store [] { homuncfg write port ($in | where {|p| not ($p.nix? | default false) }) }

# The ports of a box that reach the host's (`box.host_ports`)
def host-ports [seat: record]: nothing -> list<int> { $seat.manifest.box?.host_ports? | default [] }

# Whether the container gets the relay (see the top of the file)
def serves [port: record, container: string]: nothing -> bool {
    let box = roles seated | where name == $container and kind == box | get -o 0
    if $box != null { return ($port.from == host and $port.container in (host-ports $box)) }
    $port.from == host or $container == (roles primary-name)
}

# The relay's identity (spec and direction, not its scope), so closing a relay does not need it
def slug [port: record]: nothing -> string {
    let dir = if $port.from == host { "out" } else { "in" }
    $"($dir)-($port.proto)-($port.host)-($port.container)"
}

# The unit of a container's relay
def unit [port: record, container: string]: nothing -> string {
    $"claude-port-($container)-(slug $port)"
}

def relay-args [port: record, pid: int, bind: string]: nothing -> list<string> {
    if $port.from == host {
        [relay $"($pid)" outbound $port.proto $"($port.container)" $"($port.host)"]
    } else {
        [relay $"($pid)" inbound $port.proto $"($port.host)" $"($port.container)" $bind]
    }
}

# Where the listening side of the relay binds: the host side of an inbound
# relay is on every interface with scope lan, everything else on loopback
def bind-address [port: record]: nothing -> string {
    if $port.scope == lan { "0.0.0.0" } else { "127.0.0.1" }
}

# The description names the relay, its bind address and the container PID it
# was started for, which `relay-pid` reads back
def description [port: record, pid: int, bind: string]: nothing -> string {
    $"claude port relay (format-spec $port) on ($bind) pid ($pid)"
}

def relay-pid [port: record, container: string]: nothing -> any {
    let shown = ^systemctl --user show --property=Description --value $"(unit $port $container).service" | complete
    let found = $shown.stdout | str trim | parse --regex " pid (?<pid>\\d+)$"

    if ($found | is-empty) { null } else { $found.0.pid | into int }
}

def running [container: string]: nothing -> bool {
    try { ns pid $container; true } catch { false }
}

def active [port: record, container: string]: nothing -> bool {
    (^systemctl --user is-active --quiet $"(unit $port $container).service" | complete).exit_code == 0
}

# Why a relay does not serve the container whose PID is `pid`, or null when it does
def fault [port: record, container: string, pid: int]: nothing -> any {
    if not (active $port $container) { return "not running" }
    if (relay-pid $port $container) != $pid { return "started for an earlier container start" }
    if $port.from == container and (listening $port) == false {
        # A relay started a moment ago has not bound yet
        sleep 1sec
        if (listening $port) == false { return "not listening" }
    }
    null
}

def state [port: record, container: string, pid: any]: nothing -> string {
    if $pid == null { return (if (active $port $container) { "active" } else { "stopped" }) }
    let why = fault $port $container $pid
    if $why != null { $"down: ($why)" } else if $port.from == container { "listening" } else { "active" }
}

# Whether a socket on the host has the relay's host port (a listening one for tcp, a bound one for
# udp), read from /proc/net (IPv4, as the relay binds); null when that cannot be read
def listening [port: record]: nothing -> any {
    let file = $env.NEOMOON_PROC_NET? | default /proc/net | path join $port.proto
    let rows = try { open --raw $file | lines | skip 1 } catch { return null }
    $rows
    | parse --regex '^\s*\d+: [0-9A-F]+:(?<port>[0-9A-F]+) \S+ (?<st>[0-9A-F]+) '
    | any { |r| ($r.port | into int --radix 16) == $port.host and ($port.proto == udp or $r.st == "0A") }
}

def --env start [port: record, container: string, pid: int] {
    let bind = bind-address $port
    let result = ^systemd-run --user --collect --quiet --property=KillMode=process $"--unit=(unit $port $container)" $"--description=(description $port $pid $bind)" ...(ns command ...(relay-args $port $pid $bind)) | complete
    if $result.exit_code != 0 {
        error make {msg: ($result.stderr | str trim)}
    }
}

# KillMode=process (see `start`): stopping the unit ends only its main process, so the relay itself
# (a child of it) is ended by its command line with the container PID it was started for, which
# other containers' relays of the same spec do not have
def stop [port: record, container: string] {
    let pid = relay-pid $port $container | default (try { ns pid $container })
    ^systemctl --user stop $"(unit $port $container).service" | complete | ignore
    if $pid != null {
        let line = relay-args $port $pid "" | skip 1 | take 5 | str join " "
        ^pkill -f $"claude-ns relay ($line)\( |$\)" | complete | ignore
    }
    ^systemctl --user reset-failed $"(unit $port $container).service" | complete | ignore
}
