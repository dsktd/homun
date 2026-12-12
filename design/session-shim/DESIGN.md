# Tasks and the session shim: what exists, what is missing (M3 design)

Status: documents the code at `679e5760`; PLAN.md M3 and decision 4a. Tasks steps 1-3 build now;
the shim's remaining work waits until after M5 (phone first). The task records and writers are in
`design/m3/DESIGN.md` (not repeated); this page is the shim side and the sync both share. Paths are
under `core/homund/src/session/` unless they start with `container/`.

## 1. One sync model, six documents

Every document is served the same way: a client sends `hello` (`{"op":"hello","v":[1],"since":"<epoch>-<seq>",
"kinds":[..],"schema":n}`) and gets a snapshot, or the deltas after `since`. Owners differ, the
protocol does not (`shim.rs:1`, `docs.rs:1`).

| Document           | Owner and socket                                                                | Content                                                                                     |
| ------------------ | ------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------- |
| `session/<role>`   | the role's broker, `~/claude/.services/<role>/stream/shim.sock` (`shim.rs:576`) | `State`: session, turns, blocks, stream, permissions, todos, agents, usage (`state.rs:170`) |
| `tasks`            | `homund session docs`, `.services/docs/tasks.sock` (`docs.rs:247`)              | `{"tasks":{id: record}}` from `task::Store`                                                 |
| `inbox`            | same (`docs.rs:257`)                                                            | review entries not done, and permission requests inside their timeout (no tool input)       |
| `queue`            | same (`docs.rs:292`)                                                            | the tracker's NEXT entries; the client sorts                                                |
| `doctor`           | same (`docs.rs:333`)                                                            | `neomoon-doctor json`, every 30 s                                                           |
| `host/term/<name>` | gateway `term.go`                                                               | host terminal, outside this design                                                          |

Schema v1: `VERSION = 1` (`state.rs:22`); `homund session schema session` prints the JSON schema
(`state.rs:841`); the list of line kinds (`snapshot`, `delta_set|append|add|remove`, `ack`, `turn`,
`error`, `notice`) and `SCHEMA = 1` are in `caps.rs:20-35`, with the contract file
`tests/contract/shim-kinds.json`. A `v` the owner does not speak gets `error`.

Epoch and delta model:

- The cursor is `<epoch>-<seq>`. The epoch is a new uuid at every owner start (`docs.rs:93`) and at a
  claude restart (`shim.rs:17`); a client with another epoch gets a snapshot. Every delta line names its
  epoch (`shim.rs:130`, tracker 325), so a replica drops a line of another document.
- Deltas are `set|append|add|remove` on a JSON pointer, seq +1 each, kept in a ring of 2048
  (`shim.rs:63`, `docs.rs:55`). A gap, a bad line or a full queue (the owner closes the socket,
  `docs.rs:136`) makes the client ask `{"op":"snapshot"}`.
- Session snapshots carry the last 20 turns (`WINDOW`, `shim.rs:64`); older blocks come by
  `{"op":"get","what":"turn","id"}`; `blocks_base` shifts delta paths.
- The other documents are sets of sections keyed by id, so a delta is `set|remove /<section>/<id>`;
  sources are read once a second (`docs.rs:27`).
- Durability: the journal line is written before the hub is fed (`shim.rs:34`); a broker restart folds
  it again (`Hub::restore`, `shim.rs:309`).

Decided by the code: homund owns the schema (Rust, `state.rs`); the task store stays one JSON file per
task, and `docs.rs` only mirrors it. Both answer the two questions PLAN.md left open.

## 2. Ops and who honours them

Input ops carry an `id` and are acked `{"type":"ack","id","ok","error"?}`; an id acts once (last 1024
acks kept, `shim.rs:62`). The hub checks (`shim.rs:348-410`); the `Actor` acts.

| Op                | Effect                                                                   | Owner that honours it                                |
| ----------------- | ------------------------------------------------------------------------ | ---------------------------------------------------- |
| `say`             | a user turn tagged with the device                                       | broker (`broker.rs:395`, `Session::say`)             |
| `interrupt`       | claude `interrupt` control request                                       | broker                                               |
| `stop <agent>`    | `stop_task` for one running agent of the document                        | broker                                               |
| `approve`, `deny` | answers the permission; unknown id `unknown permission`, late `answered` | broker, `Permit::answer_from_shim` (`broker.rs:203`) |

Rules: off by default, `input disabled` unless the role sets `session.shim_input` (`shim.rs:333`,
`docs/session-shim.md`); a document daemon (`docs.rs`) answers every op but `hello` and `snapshot` with
`unknown op`. The CLI is `homund session op <role|socket> ...` (`shim.rs:699`). The gateway adds the
device's right per op: `say` needs Talk, the rest Approve (`container/neomoon-gateway/relay.go:56`).

## 3. The follow stopgap

`homund session follow <role>` (`shim.rs:880`) serves a read-only `shim.sock` by tailing the journal
`stream.jsonl`, for a role whose broker is not the session daemon (the manager's own claude, other
brokers). Its input goes the old way (`FifoActor`, `shim.rs:777`): `say`, `interrupt` and `stop` as lines on
the broker's FIFO `in`, answers as `approve/answers/<id>`. That path honours a deny and an
AskUserQuestion's answers only (`broker.rs:380`), so `approve` through follow does not allow a tool.

Retires when: (1) every role runs `session.impl = homund` with the broker owning the socket, and
(2) terminal-mode roles (interactive claude via `relay`, `relay.rs`) have a transcript tail that
yields the same document. Until then `follow` is the only way to see the manager. Open: (2) has no
design yet.

## 4. Roles, transport, capabilities

- Roles discovery: the gateway lists a role when its owner socket accepts a connection, `GET /roles`
  (`relay.go:127`); the remote client reads it at start and follows exactly those
  (`container/emacs-next/remote/nm-remote.el`). The documents `tasks|inbox|queue|doctor` are
  always followed.
- Transports: (a) desktop, the Unix socket directly (`nm-shim.el`, the default `nm-shim-transport`
  nil); (b) remote, HTTP long poll: `GET /state/<doc>?since=<cursor>&wait=<s>` returns the lines of a
  hello, the next cursor in `X-Neomoon-Cursor`, 204 on a quiet wait (25 s, 55 max; bursts of 120 ms
  join, 512 lines or 8 MiB at most, `relay.go:41-47`, `153`); input is `POST /op` (`relay.go:271`), the
  gateway sets `device` and forwards only `id text permission updated_input message agent`; (c) the
  iroh tunnel carries the same HTTP to the gateway's `tunnel` socket (`docs/iroh-tunnel.md`), so it is
  not a third protocol. The remote transport is `nm-remote-link`
  (`remote/nm-remote-link.el`), set as `nm-shim-transport` in `nm-remote.el`. A stdio transport
  exists only as the `tap` and `op` CLI; no client uses it.
- Capabilities (#322): `hello.kinds` lists the kinds a client has handlers for, `hello.schema` its
  SCHEMA. The owner drops other lines; for an essential kind it sends once per connection a `notice`
  "unsupported: please update" (`caps.rs:1-14`). The gateway passes `&kinds=` and `&schema=` through and
  filters nothing (`relay.go:21`). Without them an old client gets everything.

## 5. Security boundaries

- The socket file is reachable by every container that mounts `~/claude`, so input is off per role
  and the socket is mode 0600 (`shim.rs:592`). Owners never trust the document daemon's clients to
  write: `docs.rs` takes no input at all.
- Answers are deny-only in practice: `approve/answers/` can be written by any container process, so
  `broker.rs:380-390` turns any allow there into a deny (except AskUserQuestion data). `docs/neomoon.md` says
  not to rely on remote approval.
- Gap closed: deny-only. `Permit::answer_from_shim` refuses an `Allow` (except the answers to an
  AskUserQuestion, as `answers/` does) with "allowing works only in the terminal"; deny works. Remote
  approve stays refused until the host verifier of the Allow plan exists.
- Allow plan (`design/ask/ALLOW-PLAN-2026-12-05.md`): a host `askd` is the only verifier; Ed25519 per
  device signs `{ask, nonce, qhash, choice, device, ts}`; the hook honours an allow only from askd's
  read-only verdicts; the gateway relays bytes and is treated as hostile. The shim's `approve` becomes
  a request for a signature there, not an answer; `deny` stays direct.
- The gateway checks the device key on every request and never logs it; read-only devices cannot send
  any op.

## 6. Open questions

1. Who writes agent task records once the shim exists (PLAN.md: the shim, same record format)? The hooks
   write them now; the shim sees `agents` in the stream (`state.rs:630-674`) but nothing maps them to
   `agent-<id>` records.
2. Is `tasks` served from files read every second (`docs.rs:27`) good enough, or should the store push
   (`task.*` events) so the delta is immediate?
3. Terminal-mode roles: tail the transcript (as follow does the journal), or run them headless?
4. Remote `approve` before the Allow plan: closed: deny-only (the broker refuses an allow from the socket).
5. A native Android client on the shim (Cal 12-02) beside the Emacs client: needs `kinds` stable and a
   frozen schema file; today `SCHEMA` changes by hand.
6. Closed (`container/neomoon-gateway/mux.go`, `nm-remote-link.el`): one channel per remote client.
   `GET /mux?caps=mux` is a streaming NDJSON response (no length, so an HTTP/1.0 client reads to the
   close, which dumbpipe's TCP carries as it does the polls); `POST /mux/up?s=<id>` takes the
   client's frames: `sub {doc, since?, kinds?, schema?}` (again for a document restarts it, no
   `since` is a snapshot), `unsub`, `op {body}`, `act {body}`. Down: `{doc, epoch, seq, line}` with
   the owner's own line (snapshot or delta) as `line`, `ack`, `lost {doc, why}`, `roles`,
   `bundle {version}`, `upgrade`, `ping` every 15 s. The gateway keeps no document state: a
   subscription is one connection to the owner's socket, so resume is a `sub` with the replica's
   `<epoch>-<seq>`. The client advertises `caps=mux`; a gateway without the route (404/400) or a
   proxy that holds the stream back (no hello in 15 s) leaves it on the per-document routes, which
   all stay; a wake or a network change asks for the channel again.
