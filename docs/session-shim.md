# Session shim (`shim.sock`)

The socket that serves a session's state to Neomoon and, through the gateway, to paired devices.
Design: `design/session-shim/DESIGN.md`.

The session daemon's `session broker` also serves the session's state document on
`~/claude/.services/<role>/stream/shim.sock` (JSON lines, mode 0600; snapshot, then deltas with
`<epoch>-<seq>` cursors). Debug it with the daemon's `session tap <role|socket> [verify [<secs>]]`: it
prints the snapshot and deltas, and `verify` checks that a replica built from them equals a fresh
snapshot (the exit code says which). The broker and shim are hardened: journal, id, request and
answer files are read bounded and never through symlinks, writes are atomic, a long line is
skipped, a line to claude is capped and stripped of escapes, open permission prompts are capped
and a repeated request id acts once. The Python `session-broker` gets no new
features. Agents: read session state through the shim, not by parsing the stream files.

## Kinds and clients

What a socket can send is one list in the daemon (`session/caps.rs` of its source, printed as
`protocol` by its `schema session`, version `schema`): the kinds `snapshot`, `delta.set`,
`delta.append`, `delta.add`, `delta.remove`, `ack` (essential), `turn` (optional), `error` and
`notice` (base, always sent). A client's `hello` may carry `"kinds": [...]`, the kinds it has a
handler for, and `"schema": n`; the owner then drops every line of a kind that is not listed and,
for an essential one, sends once per kind and hello
`{"type":"notice","kind","schema","text":"unsupported: please update"}`. A dropped delta is a gap
in `seq`, so the client resyncs from a snapshot. A delta line carries the `epoch` its `seq` counts
in (a restart starts `seq` again, so the number alone does not tell): the daemon's own replica
(`session tap`) and the new tree's client (`nm-shim`, so the phone transport too) apply it only to a
document of that epoch and resync otherwise. A hello without `kinds` (an older client) gets
everything, as before. The new tree's client makes its list from its own dispatch tables
(`nm-shim-handlers`, `nm-state-ops`), so it cannot claim a kind it has no handler for, and shows a
notice or an error on the link. The contract is recorded in `tests/contract/shim-kinds.json` (the
daemon's list), `shim-client-hello.json` (what the client says) and `shim-old-client.json` (a
client from before, which must keep working), and tested on each side.

## The Lean model

The filter, the cursor, the ring, the restart and the replica have a Lean 4 model in `spec/` with
five proved promises (`spec/Shim/Spec.lean`, the one file to review) and test vectors
(`tests/contract/shim-traces.json`) that the daemon replays through its real hub. Change the
daemon's `src/session/` and `bin/neom-gate` runs `bin/neom-spec check` (seconds; the Lean of the flake
lock, which `spec/lean-toolchain` must name); change the behaviour and the model changes with it. A
change of `Spec.lean`, `Verified.lean` or `Model.lean` needs a `Spec-change: <why>` line in a commit. How: [`docs/spec.md`](spec.md).
The repair lease (the daemon's `src/lease.rs`) has a model there too (`spec/Lease/`, vectors `tests/contract/lease-traces.json`), under the same check: at most one holder believes it has the lease, whatever the order of the takers' steps.

## Input

Input over the socket (`say`, `interrupt`, `background`, `stop <agent>`, `rewind <block>`, `approve`, `deny`, each with an `id` that acts once; an
unanswered permission expires after 300 s) is off: it answers `input disabled`, because every
container that mounts `~/claude` can reach the socket file (design/session-shim, decision 5). One role
turns it on with `"session": {"shim_input": true}` in its manifest or host-local file (it applies at
the role's next start; only the session daemon's broker honours it). The daemon's
`session op <role|socket> say <text> | interrupt | background | stop <agent> | rewind <block> | approve <id> | deny <id> [<msg>]` sends one op
and prints the ack. `rewind` takes the id of a user block (`{"op":"rewind","id","block":"u12"}`) and goes back
to just before that message: the owner knows the block's entry in the session file (claude names it
when it replays the message; the document does not carry it; a message the user sent by channel,
source `cal` or `user` (as a plugin's channel `plugin:<name>:cal|user`), has no shim say, so it becomes a user block from that event), writes `{"uuid"}` to
`~/claude/.services/<role>/rewind`, and the role's `start.sh` pins a copy of the session cut there
(`container/session-fork`) and restarts claude on it. The old session file is kept, files the session
changed stay changed, and the blocks after the cut stay in the document as history, under a note. It
answers `unknown block`, `not a user message`, or `no session entry for that message yet` (not replayed
yet, or said before the owner's last 1024 messages). The gateway does not relay it. The test role for the
new Emacs tree is a host-local role (see `docs/development.md`, "Session shim test role"); the
manager does not get input until the boundary is built.

## Past sessions

A role's broker also serves the `sessions` document, read only and in the same socket form, on
`~/claude/.services/<role>/stream/sessions.sock`:
`{"sessions": {<id>: {"id", "started", "ended", "bytes", "title", "current"}}}`. A session is an id the
role's `start.log` names (every pin, rotation and rewind writes one) whose file exists in the role's
own Claude Code state, and the one pinned now; `started` and `ended` are epoch seconds (the first
entry, the file's last change), `title` the first words the user said in it (120 characters at most).
It is read again every ten seconds. Only the owner reads session files: a client gets this list, not
their text, and the gateway does not relay it.

## Other documents and the relay

The `tasks` and `inbox` documents (task records; unfinished reviews and open permission requests)
are served in the same socket form, read only, by the session daemon's `session docs` verb (service `docs`, sockets
`~/claude/.services/docs/<name>.sock`). The gateway relays all of them to a paired device, beside its
old endpoints: `GET /state/<doc>?since=<epoch>-<seq>[&wait=<s>][&kinds=a,b&schema=<n>][&window=<n>]` (`session/<role>`, `tasks`, `inbox`; `window`, 1 to 20,
is the number of turns whose blocks a first snapshot carries, so a remote client draws at once on a slow link and then
asks for the plain snapshot; without it the snapshot holds all 20, as for an older client;
a long poll answering the owner's own lines, the next cursor in `X-Neomoon-Cursor`, 204 when nothing
came; `kinds` and `schema` are the client's hello, passed to the owner as they are) and `POST /op` (`{role, op, id, ...}`; `say` needs a device that is not read-only, `approve`,
`deny`, `interrupt`, `background` and `stop` need the Approve right). The device key is checked on every request,
the gateway names the device itself, and a role with input off answers `input disabled` as above.
Recorded in `tests/contract/relay*.json`. The `look` document is the desktop's look for a remote client: the
app `nm-look` writes themes (with the source of one that is not built in), nm- and base face specs, the font and
the user's settings (not the host-specific or secret ones) to `~/claude/.services/look/look.json`, `session docs`
serves it, and a remote client applies it at start and on change; with no document it keeps its fallback theme.
The `resolved` document (`{sigs: {<sig>: {at}}}`, from `.services/warnings/resolved.json`, written by the API entry `errors resolve`) names the warnings that are handled: the app `nm-warnings` tags each _Warnings_ entry with its `nm-heal` signature and removes the tagged entries that resolve, on the desktop and on a remote client; untagged text is never touched.
In the old tree the app `warnings` (`apps/neomoon-warnings.el`) does the same on the desktop: `errors list` rows carry an 8-hex `id`, `errors resolve <id...>` writes the same file, a file watch clears the entries.
The stage is relayed read only as the document `stage`
(`{scenes: {id: scene}, topics: {topic: value}}`, snapshots, served by the gateway from
`.services/emacs/next/stage.json`, which the desktop's `nm-stage` keeps equal to its scenes and published topics).
A client that sends `caps=mux` can instead open one channel for all of it:
`GET /mux?caps=mux` (a stream of NDJSON frames: every subscribed document with its epoch and seq, op acks, the roles
that run, the bundle version and `upgrade`) and `POST /mux/up?s=<id>` (subscribe with a cursor, ops, telemetry); the
new tree's `nm-remote-link` uses it by default (`nm-remote-link-mux`) and falls back to the routes above when the
gateway has none (`design/session-shim` section 6). It needs a gateway restart.
