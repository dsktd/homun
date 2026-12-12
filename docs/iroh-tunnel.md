# The iroh tunnel

A remote Neomoon client that shares no network with the gateway host (no VPN, no LAN) reaches the
gateway over [iroh](https://iroh.computer): an encrypted QUIC connection between two nodes, each
named by its public key, with hole punching and a relay as the fallback. Here the iroh connection
is the login. There is no pairing and no device key: the host lists the node ids it accepts, and
an accepted connection is that device.

```
client machine                                   gateway host (containers)
Emacs --http--> 127.0.0.1:<port>                 neomoon-iroh --unix--> neomoon-gateway/tunnel
                dumbpipe connect-tcp  ==iroh==>  (allowlist)            (the gateway)
                (fixed IROH_SECRET)
```

## The parts

- **`neomoon-iroh`** (service `container/services/neomoon-iroh/`, Rust on the `iroh` crate, its
  source in `src/` there; shipped disabled, the manager's container). It accepts iroh
  connections with dumbpipe's protocol, so the client needs no program of ours. Its directory
  `~/claude/.services/neomoon-iroh/` holds `secret` (the node's key, 0600), `ticket` and `node-id`
  (written at each start, no secret in them) and `allowed`.
- **`allowed`**: one client a line, `<node id> <device> [readonly] [secrets] [approve] [alarms]`;
  `#` starts a comment. The device name is the gateway's (`[a-z0-9][a-z0-9-]{0,31}`), the words
  after it are the device's rights as `neom open device add` gives them (none: it reads and
  composes). The file is read for every connection and every 5 s while a stream is open: a
  removed line refuses the node at once and ends its open streams within 5 s. A line that does
  not parse is logged and ignored.
- **The gateway's tunnel door** (`container/neomoon-gateway/tunnel.go`): a second Unix socket,
  `~/claude/.services/neomoon-gateway/tunnel`, mode 0600. Every connection starts with one line
  from `neomoon-iroh`, `neomoon-tunnel 1 <device> <flags>`, and goes on as plain HTTP. A request
  on it is that device's, with no device key; one the client sends is ignored.
  `GET /bootstrap` there answers the client's whole `init.el` (the start-up block configured for
  the address the client asked on), so a new client needs nothing but the tunnel. That is the old
  client. The new tree's client (`container/emacs-next/remote/INSTALL.md`) gets its block from
  `GET /client/boot` there, with the same address and no key at all; its first start fetches
  `GET /client/boot.el`, then the versioned bundle.
- **The client**: `dumbpipe connect-tcp --addr 127.0.0.1:<port> <ticket>` with `IROH_SECRET` set
  to a key made on that machine and kept there (64 hex digits, 0600), and Emacs on
  `http://127.0.0.1:<port>/`. TLS is iroh's: both ends prove their key in the handshake.

## Adding and removing a client

1. On the client, make the key and print its node id (the Ed25519 public key of the secret; it
   is not a secret).
2. On the host: `claude-services start neomoon-iroh` once (remove its `disabled` marker), add
   the line `<node id> <device>` to `~/claude/.services/neomoon-iroh/allowed`, and give the
   client the content of `ticket`.
3. On the client, start the tunnel and the client. Its first start fetches `/bootstrap`.

Removing the line revokes the client. `claude-services logs neomoon-iroh` names every refused
node id, which is also a way to read a new client's id.

## Threat model

What an attacker may hold, and what it gets:

- **The ticket, or the node id of the host.** Nothing. They only say where the node is. The
  handshake ends with the client's public key, and a key that is not in `allowed` is refused there
  (`EndpointHooks::after_handshake`), before any stream is accepted and before a byte reaches the
  gateway.
- **The relay or the network path.** Ciphertext and metadata (which node ids talk, when, how
  much). iroh's QUIC is end to end between the two keys; the relay cannot read or alter it, and
  cannot pose as either node without that node's secret.
- **An allowed client's secret key.** That device, with the rights of its line, until the line is
  removed. The key never leaves the client machine and is readable only by its user; whoever
  reads that user's files has the client itself anyway.
- **An allowed client that misbehaves.** The gateway's API as that device and nothing more: the
  stream goes to the tunnel socket only, so the proxy's other routes (`/downloads/`, other
  services) are not reachable, and a request cannot name another device because the device comes
  from the line `neomoon-iroh` writes ahead of the client's bytes, never from a header.
- **A request through the proxy** (the phone's path). Unchanged: it needs a device key. The
  tunnel's identity cannot be claimed there, since it is a property of the connection, and the
  placeholder key a tunnel client's `init.el` carries (`tunnel`) is no device's key.
- **A process in a container that mounts `~/claude` and runs as its owner.** It can open the
  tunnel socket and be any device, and it can edit `allowed`. This is not new: the same process
  can already write a device of its own into the gateway's `devices/`, or type into the editor.
  The socket and `allowed` are held to the same bar as `devices/` (owner only), no lower. A
  boundary between the containers' own processes is the host verifier's job (design/ask), not
  this service's.

Not covered: a denial of service on the node (connection attempts cost a handshake each), and
traffic analysis through the relay.
