use ns.nu
use hostcfg.nu
use homuncfg.nu

# A relay is `from container` (the host's port reaches the container's, the
# default) or `from host` (the container's port reaches the host's). Its
# `scope` is where the host side of a `from container` relay listens: `host`
# (127.0.0.1) or `lan` (0.0.0.0, every interface).
export const FROM = [container host]
export const SCOPE = [host lan]

def --env open-port [container: string, spec: string, from: string, scope: string] {
    if $from == host and $scope == lan {
        error make {msg: "scope lan only applies to relays from the container: a relay from the host listens on the container's loopback"}
    }

    let port = parse-spec $spec $from | merge {scope: $scope}
    refuse-declared $port

    load
    | where { |p| (unit $p) != (unit $port) }
    | append $port
    | store

    if (running $container) {
        stop $port
        start $port (ns pid $container)
    }
}

export def close [spec: string, from: string] {
    let port = parse-spec $spec $from
    refuse-declared $port

    stop $port

    load
    | where { |p| (unit $p) != (unit $port) }
    | store
}

# With `container`, `state` says whether each relay really serves it: `listening` (the host side of
# a relay from the container has its socket), `active` (a relay from the host: its socket is inside
# the container) or `down: <why>`. Without it, or while it is stopped, only what systemd says.
export def list [container?: string]: nothing -> table {
    let pid = if $container == null { null } else { try { ns pid $container } catch { null } }
    load
    | each { |p| {spec: (format-spec $p), from: $p.from, scope: $p.scope, state: (state $p $pid), source: (if ($p.nix? | default false) { "(nix)" } else { "" })} }
}

# Forget every relay: stop the ones in the file and empty it
export def reset [] {
    for port in (load) { stop $port }
    [] | store
}

export def --env apply [container: string] {
    heal-for (ns pid $container) | ignore
}

# Start again every relay that does not serve the running container: its unit died, it was started
# for an earlier start of the container (`podman start` and `podman restart` give the container a
# new network namespace, which the old relay cannot reach) or nothing listens on its host port.
# Returns one `<spec>: <why>` per relay it restarted; nothing while the container is stopped. The
# host service runs it on every supervise tick.
export def --env heal [container: string]: nothing -> list<string> {
    let pid = try { ns pid $container } catch { return [] }
    heal-for $pid
}

def --env heal-for [pid: int]: nothing -> list<string> {
    mut healed = []
    for port in (load) {
        let why = fault $port $pid
        if $why == null { continue }

        stop $port
        start $port $pid
        $healed = $healed | append $"(format-spec $port): ($why)"
    }
    $healed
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
    $declared | append ($saved | where {|s| (unit $s) not-in ($declared | each { unit $in }) })
}

# The relays the host config declares (the Nix module's option `ports`), marked `nix`
def declared []: nothing -> list {
    hostcfg value ports [] | each { default tcp proto | default container from | upgrade | insert nix true }
}

def refuse-declared [port: record] {
    if (unit $port) in (declared | each { unit $in }) {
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

# The unit is named after the spec and direction only, so closing a relay
# does not need its scope
def unit [port: record]: nothing -> string {
    let dir = if $port.from == host { "out" } else { "in" }
    $"claude-port-($dir)-($port.proto)-($port.host)-($port.container)"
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

def relay-pid [port: record]: nothing -> any {
    let shown = ^systemctl --user show --property=Description --value $"(unit $port).service" | complete
    let found = $shown.stdout | str trim | parse --regex " pid (?<pid>\\d+)$"

    if ($found | is-empty) { null } else { $found.0.pid | into int }
}

def running [container: string]: nothing -> bool {
    try { ns pid $container; true } catch { false }
}

def active [port: record]: nothing -> bool {
    (^systemctl --user is-active --quiet $"(unit $port).service" | complete).exit_code == 0
}

# Why a relay does not serve the container whose PID is `pid`, or null when it does
def fault [port: record, pid: int]: nothing -> any {
    if not (active $port) { return "not running" }
    if (relay-pid $port) != $pid { return "started for an earlier container start" }
    if $port.from == container and (listening $port) == false {
        # A relay started a moment ago has not bound yet
        sleep 1sec
        if (listening $port) == false { return "not listening" }
    }
    null
}

def state [port: record, pid: any]: nothing -> string {
    if $pid == null { return (if (active $port) { "active" } else { "stopped" }) }
    let why = fault $port $pid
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

def --env start [port: record, pid: int] {
    let bind = bind-address $port
    let result = ^systemd-run --user --collect --quiet $"--unit=(unit $port)" $"--description=(description $port $pid $bind)" ...(ns command ...(relay-args $port $pid $bind)) | complete
    if $result.exit_code != 0 {
        error make {msg: ($result.stderr | str trim)}
    }
}

def stop [port: record] {
    ^systemctl --user stop $"(unit $port).service" | complete | ignore
    ^systemctl --user reset-failed $"(unit $port).service" | complete | ignore
}

# HACK: an exported `def open` would shadow the builtin `open` used by `load` in this module
export alias open = open-port
