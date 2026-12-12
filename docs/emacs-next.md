# The new tree (`container/emacs-next/`)

A clean implementation of the editor, prefix `nm-`, built beside `container/emacs/` (plan:
`design/neomoon-next/PLAN.md`). A Neomacs slot runs it when its directory holds a file `next`
(`neom editor next a|b on [roles]` writes it, `off` removes it; the first line names the roles to follow, e.g.
a test role on the session daemon's broker) and the editor restarts; without the file the slot runs the old tree.
Both slots are old by default; the phone and the GNU daemon never load it (the phone has its own client, see below).
How to make slot a the new tree: "Switching the desktop" below. It lays the frame out as the wide, tall, slim (a landscape frame under 110 columns: transcript first, the board, stage and inbox as tabs) or narrow shape the frame's size calls for, with room around the text (`nm-theme-room`: line spacing, margins, fringes, the frame's border) and a header line per view in its role's colour, (regions work, main,
foot, stage; `nm-region-pick` pins a view to a region), shows the board in the work region (sessions,
agents, task records and the tracker queue from `nm-source`, which reads the task store, the tracker file
and the usage forecast with one file watch each) and, in the main region, what the board's focus names:
a session's transcript, read only (TAB folds a tool row or a ` ```more ` block of a reply; ]] and [[ step by node; a window at the end
follows, one that left it counts the new nodes in its header line until G goes to the end; an image of a
reply, `![caption](FILE)` with FILE a picture under the root, is drawn inline where the host's files are,
`M-x nm-inline-image-open` opens it; `nm-md-emphasis`, off by default, adds the emphasis hierarchy;
a ` ```mermaid ` block is drawn by the app `nm-mermaid`, below), or the detail of an agent, task or queued entry
(RET or n and p on a board row focus it, P pins the focus). A task's row ends with its progress and its note
(`12/345 syn · <last output line>` for a tracked command, `container/cmd/neomoon-track`), and its detail has the
time it took and its exit code once it ended. An ended task keeps its row for 10 minutes (`nm-board-linger`),
with `exit N` in place of the progress; the board draws on a change, so the row goes with the first one after
that. Input is ops with ids (`nm-op`): the foot region
holds a compose box (`M-x nm-talk`; C-c C-c sends), `M-x nm-approvals` shows a card per permission with Allow
(pressed twice) and Deny, and widget links and `widgetry` blocks in a reply answer as `say` ops. A message is a
record in `ui/ops`, written to `~/claude/.services/emacs/next/ops.eld` before it is sent and drawn as pending
until the owner's user block arrives; a refusal such as `input disabled` (the default, see [`docs/session-shim.md`](session-shim.md))
shows on the row with Retry and Discard, and a say with no ack is sent again with its id, which acts once. Stop
on an agent is the shim's `stop` op. `c` on the board asks which column to hide or show (`nm-board-hidden-columns`, kept). `bin/neomoon-board-diff` compares the old
board's `board get` rows with the new board's.

## Apps

`nm-fx` owns all GPU drawing: marks (the stream caret, status
LEDs, pulses, spinners) and shader layers on the GPU clock, so an idle frame has no shader and no timer; the
`nm-wisp` app (`apps/`, listed in `nm-apps`) draws each session and running subagent as a wisp (right-click
talks). A wisp has a form per mood (a ring asking, flat failed) and wobbles once when its mood changes. `nm-moments` draws one short one-shot mark for a send, a subagent done, a landing, a green gate and a new error signature (none with `nm-reduced-motion`, the one switch for motion, on by default with `$NEOMOON_REDUCED_MOTION`: it also stops every one-shot mark and puts the wisps away). `nm-wisp-persona` gives a resting wisp a recipe (data: a motion 0 to 2 and a place; `M-x nm-wisp-behave`), and,
at most `nm-wisp-persona-per-hour` times, on a session change, lets Haiku pick one through the wisp-chat service
(`nm-wisp-persona-enabled`); the old recipe language, swarm, chat, label, help and inspect are not ported. The other apps there: `nm-notes` (`M-x nm-notes-capture`: a window at the bottom, C-c C-c files the
note at the top of `context/notes.org`, C-c C-k cancels), `nm-livefix` (the allowlist gate every live guard patch
passes before `nm-heal` loads it, the `nm-livefix` settings the livefix service reads, and the view `livefix`, the
fixer's timeline: u undoes a row's patch, RET opens its request), `nm-signin` (`M-x nm-signin`: asks the signin
service to renew the manager's sign-in; o opens the page, c types the code without showing it, p pastes it, k cancels;
the phone's path is not ported), `nm-heavy` (x on a running heavy job's board row
asks, then writes its stop request), `nm-diff` (the fold of an Edit, MultiEdit or Write row is a diff with
context from the file; RET on a diff line visits it), `nm-search` (s in a transcript searches the session's
blocks in the replica and goes to the hit; S, or `M-x nm-search-sessions`, asks the role's owner for its `sessions`
document, the list of its past sessions, finds one by its first words, date or id and copies the id; the words inside
a past session are not searched, since only the owner holds session files, and a remote client has no list), `nm-modal` (in a transcript ESC drops the region, folds the open row or goes to its node's
start; RET presses the button or opens the row; `/` is isearch, `n` and `N` repeat it; `v` and `V` select,
`y` copies; under evil only ESC and RET are bound; M-j and M-k step between your own messages), `nm-role-tabs` (a tab-bar tab per role with a session, the focused one marked; " !" waits on the user, " …" a turn under way, then the unread count, a role needing the user in `nm-role-tab-attention`; a click focuses the role, a middle click or `M-x nm-role-tab-detach` gives it a frame of its own, and the tab of a role another frame has raises that frame and wears ⧉; gt / gT and mouse-8 / mouse-9 step the roles through `nm-keys-step-function`, which is `nm-region-next` (gt only) without the app, `o` still steps region tabs; not on the phone; focus is one document, so a detached frame follows it too), `nm-living` (SPC e on one of your messages opens its words in a buffer; C-c C-c sends the word changes as one message, C-c C-k drops them), `nm-plan` (SPC t p, or showing an Org buffer with a `#+PLAN:` line: that document takes the main region and the transcript the stage region until it is toggled off), `nm-rewind` (R on one of your messages in a transcript, or `M-x nm-rewind`,
asks and then sends the shim's `rewind` op with that block's id: the owner restarts the session on a copy cut just
before the message, the words go back into an empty compose box, else onto the kill ring; a refusal such as
`input disabled` shows on the op's row; see [`docs/session-shim.md`](session-shim.md), "Input"), `nm-queue` (on a queued row of the board M-k/M-j or M-up/M-down move
it, S marks it go-now, x drops it after a confirm and B opens its brief, `briefs/ID.md`, made from the entry when
new, each through the `tracker` CLI; `M-x nm-next` lists the NEXT entries of every owner (the owner in its role colour) as the view `next`, with the same keys, RET visits the entry; the board's TRAINS
come from the manager's `manager/trains.json` (the document `trains`: trains, `plan` by tracker id, hand-kept `gates`) with
the documents `tracker` (every entry of `context/tracker.org`) and `tasks`: a train's items are the tracker entries whose
milestone is the train (id or name, not DROP), the tasks with a `train` and no `item`, and its gates, in plan order, each
in the state `bin/neom-trains show tasks` derives (landed > working > lost > failed > queued; `nm-board--train-items`
is the same rule, held equal by a test); the rail shows state, must meter and the open train's items; without the file
the board falls back to the task records' `train`; a session waiting on a permission says "wait input"; `M-x nm-queue-done` shows DONE TODAY, the view `queue-done`, where r or
Reopen puts an entry back to TODO), `nm-doctor` (`M-x nm-doctor` runs `neomoon-doctor json` with the daemon's
probe and shows the checks that are not ok as the stage scene `doctor`; API entries `doctor probe` and `doctor
get`), `nm-questions` (`M-x nm-questions` answers the pending questions in the minibuffer, one after another),
`nm-behavior` (SPC t v, the behaviour menu: wisps, the behaviour agent and its rate, calm everyone, Vibe, an `nm-fx` layer that dims every region but main and foot, whimsy, `nm-wisp-whimsy`, whether resting wisps play recipes, and reduced motion; each switch is a setting, kept across a restart; the old Vibe's mpd line and timeout are not ported),
`nm-local-model` (a board row for the local model from `local-model/status.json`, none when the status is older than 60 s, and the setting `nm-local-model`, whose off writes `.services/local-model/off`), `nm-toolbox` (rows of the tools menu, SPC T, a transient built from the tools and dev rows of the key table: g opens the newest daily digest, M the Mechanic's newest report, e lists the services),
`nm-update` (`M-x nm-update`: the build, a staged image, the last roll and each role's image, read only; it has
no Recreate button), `nm-code-buttons` (Copy under every code block, Eval, pressed twice, under the elisp of a
reply: it tells the session `[eval HASH => RESULT]`) `nm-mermaid` (a ` ```mermaid ` fence is rendered in the background by `mmdr` to an SVG in `.homun/cache/diagrams/` and shown as an inline image; until then, and when the renderer fails, it stays code) and `nm-code-format` (elisp and JSON wider than the window
are shown formatted; Copy keeps the text as written). An app that acts on a board row binds its key to
`nm-board-row-key` and takes it at the point `nm-board-row-functions`. `nm-inbox` is the one list of what waits on the user (asked
permissions, the questions of `ask/pending` and the unfinished reviews, from `nm-source`) with its "N for you" pill;
a review decision runs `neom review decide` (through `nm-proc`) and then tells the manager
`[decided ENTRY/DECISION=OPTION]` as a `say` op. `nm-stage` keeps the scenes agents show (`ui/stage`, a file, six
open tabs at most), validates and patches them by id, resolves `{bind}` values from published topics, draws pictures
as `widgetry-scene` text and sends a widget press to the manager as `[stage SCENE/NODE KIND VALUE]`; its nine
entries (show, patch, publish, focus, get, snapshot, close, reset, list) are registered in `nm-api`.
`M-x nm-state-inspect` shows its replica of the shim documents.

## Switching the desktop

The desktop's editor is slot a (`neom editor use a`, the default). The switch changes only which tree slot a
starts; nothing else moves (sessions, the shim, the gateway and the phone are untouched, and the old tree's
files stay in the image). The host command is `neom editor next`; the file it writes is
`~/claude/.services/claude-neomacs/next`.

Preconditions (check them before, on the host; the switch is the user's to flip):

1. `neom editor next` shows `slot b: new tree` and slot b has run it with the manager's role long enough to
   trust it (`neom editor next b on manager`, `neom editor restart`, then use it: talk, fold a transcript,
   approve, open Next).
2. `bin/neomoon-next-check` is green on the running build and `neom doctor` shows no failing editor row.
3. Send or copy what is unsent in slot a's compose box: the new tree keeps its own ops
   (`emacs/next/ops.eld`) and does not read the old tree's drafts.
4. Allow is the host popup (`neom sign`, [`docs/ask-sign.md`](ask-sign.md)), the same under either tree, and it is
   off unless `allow` is set. If the user still allows from the old tree's terminal path, that stays so: the new
   tree only has Deny on a card.
5. Rollback is possible: the host shell works without the editor.

The flip, three host commands (Nushell):

```
neom editor next a on manager
neom editor restart
neom editor next
```

The restart restarts the container, so slot b and any open frame restart with it; open frames are new frames of
`neom emacs`. `neom editor next` must print `slot a: new tree, roles: manager`. Other roles the desktop follows
go in the third word, comma-separated (`manager,mechanic`).

Rollback, one command and a restart, and it works with the editor broken because it only removes a file:

```
neom editor next a off; neom editor restart
```

If even `neom` is unavailable: `rm ~/claude/.services/claude-neomacs/next` and restart the editor container
(`podman restart claude-emacs`).

After the flip, check (about five minutes):

- The frame shows the board in the work region, the manager's transcript in the main region and the compose box
  at the foot; `M-x nm-doctor` lists no failing row; `M-x nm-update` names the build.
- Send a message (C-c C-c in the compose box): it shows as pending, then as your block, and the manager answers.
- The board's rows match the old one: `bin/neomoon-board-diff` on live data reports no difference that matters.
- A permission asked by a session shows as a card with Deny; Allow comes from the popup, if `allow` is on.
- `M-x nm-inbox`, `M-x nm-questions`, `M-x nm-next` open; `M-x nm-signin` reaches the signin service.
- `nm-heal` records no new error signature in `emacs/errors.jsonl` over the first hour.
- Not in the new tree yet (see `design/neomoon-next/PARITY.md`): diagrams, an Allow button, most wisp recipes,
  the old long tail of apps. If one of these blocks the user's work, roll back.

## The gate

Its gate is `bin/neomoon-next-check`
(also run by `bin/neom-gate`): a line cap per module and 15,000 in all (`container/emacs-next/caps.json`), no timer
outside `nm-sched.el`, no `insert-file-contents` outside `nm-source.el` and `nm-state.el` (and the device's boot, `remote/nm-boot.el`), no app required by
core, zero byte-compile warnings, and the ERT files of `tests/el-next/`. The old tree takes fixes only.

## The remote client

The
remote client of the new tree (`emacs-next/remote/`, `nm-remote`, steps 9a to 9d of the plan) is this same
editor, not a second one, beside the old client on the same gateway: the desktop and a remote client call the
same `nm-start`, which takes a transport (`nm-transport.el`: OPEN and SEND, and what it gives, the capabilities
`files`, `cli` and `relay`): `local` is the shim's sockets (files and CLIs), `remote` is `nm-remote-link` (the
gateway's channel, or its `GET /state` long polls and `POST /op`; it relays, and has no files and no CLI, so
nothing runs an owner's CLI or serves the bus). `nm-remote` only sets the device's root and apps and calls
`(nm-start 'remote)`. The documents are one table, `nm-source-docs` (what, from whom, relayed or not; the gate
holds its relayed names equal to the gateway's `docRe`); an app that needs `files` or `cli` says so in
`nm-apps-needs` and, where the transport lacks it, is not started and Settings names it as "not available
remotely: needs host files (...)". The desktop's editor is not in its path and a laptop runs it as well as a phone. The narrow
shape (a phone, a slim desktop frame) shows the regions as tabs of one window over the compose box: Talk
(the main region: transcript or detail, with Back and Stop buttons), Work (the board, two lines a row, with
the trains), Inbox (`nm-inbox`; on a device a review decision is only the `say` op
`[decided ENTRY/DECISION=OPTION]`, which the manager records) and Settings; `C-c n o` goes to the next tab.
The strip (beside the tabs, else in the mode line) names every link that is not live with Retry now, "N for
you" and, with the `nm-catchup` app (a reader of the unread replies; a remote client loads it), "N new"; on a touch screen a swipe steps the catch-up (left the next
reply, right the previous, past the last it is done).
The remote client's own apps are `nm-remote-telemetry` (new error signatures to the gateway as telemetry) and
`nm-remote-update`; on Android `phone/nm-phone-touch` (the compose sheet and the keyboard),
`phone/nm-phone-intent` (a notification tap opens its target) and `phone/nm-phone-push` too. The last sends the
UnifiedPush endpoint the APK writes to `nm-remote/push-endpoint` as the `/act` kind `push` (args `endpoint`, an
https URL; empty unregisters); the gateway keeps it as `devices/<name>/push-endpoint` and POSTs
`{title, message, target}` there for each bus message to the user and each new pending approval (its tool
only), never with a key or request content; a failed POST is logged and the event goes on. `nm-stop` ends following.
A device boots it with `remote/nm-boot.el`, loaded by a small block in its `init.el` (step 9d): the gateway
serves the files as one version (`GET /client/bundle/manifest`: `neomoon-bundle 1 <version>` and a
`<sha256> <name> <length>` line per file in load order; `GET /client/bundle[?files=]` the files; `GET
/client/boot.el` the boot; `GET /client/boot` the block, configured on the tunnel door), the load order is
`remote/bundle.order` (written by `bin/neomoon-next-bundle` with `nm-reload-order`; the gate fails on a stale
one and the gateway then serves nothing), and the device keeps each version whole under
`~/.emacs.d/nm-remote/versions/`. A start and an update load the whole set in manifest order; an update
(`nm-remote-update`: once at start, and the Update button at the top of Settings) fetches only the files whose
hash differs. Below it a Host head has Recreate (hold to confirm) and Live on / off, the old phone's buttons: gateway
actions, taken only from a device allowed to approve. A load that fails loads the last good version whole again and says so on the settings page and
as a telemetry `error`. A running client also updates itself live (`nm-remote-update-live`, on for a laptop, off on Android):
it holds `GET /client/bundle/version?wait=25&have=V` (the version, then `upgrade` when a `remote_upgrade` waits for the
device), and on news fetches the bundle and `nm-boot-live` loads only the changed files in `bundle.order`, redraws and reports
`live update a→b: N files` as telemetry; an error is reported and the running code stays. It works with a device key over HTTPS and with no key over the iroh tunnel. The old
client stays beside it: the switch is one expression the user evaluates, and Use the old client (Settings)
or `(nm-boot-leave)` goes back; a device the old client already paired starts the new client with the key it holds (`nm-boot-adopt-paired`: no QR code, the gateway still checks that key at every request); a new device pairs with `M-x nm-pair` on the desktop (app `nm-pair`: a
one-time code, a QR code of the `neomoon://pair` link the app opens, and the gateway's pairing page, no prompt on either side). The expressions and
the details: `emacs-next/remote/INSTALL.md`. `GET /client/next` still serves the files unversioned. The old tree's `cmdlog` app (`apps/neomoon-cmdlog.el`, started by a restart or by a live reload of its manifest) writes `~/claude/.services/emacs/commands.jsonl` (command, mode, slot) so the list of apps to
port rests on use.

## Healing, the API and keys

Healing, the API and keys (step 8): `nm-heal` counts every error, `:error` warning, slow
flush, late op, block that does not draw and shim resync by signature, and a new signature is one record in
`emacs/errors.jsonl`, one `error.new` event, a hook and, for a stale definition, a reload; a guard patch
(`patch apply id path target`, only a `defun` or `advice-add` of the target) is undone with `patch undo`.
`nm-reload` (`live reload`, `M-x nm-live-reload`) loads the changed files in dependency order and redraws every
view. `nm-api` is the registry (each entry defined in the module it acts on; `api list` and `api schema` show
it) and answers the rpc form and the bus requests of its slot, so the emacs MCP tools reach slot b. `nm-keys`
is the one command table (leader `C-c n`, the `?` menu, the tools menu), `nm-apps` declares an app with
`(nm-app NAME ...)` and lists the shipped ones in `apps/apps.el`, `nm-settings` draws the `defcustom` group
`nm`. In evil's normal, motion and visual states `SPC` opens the leader menu (transients: `b` buffers, `w` windows,
`f` files, `t` toggles, `n` the command table, `T` tools, `W` the work region, `z` focus, `o` next tab) and `gt`
shows the next tab. Every region splits both ways (`SPC w v`, `SPC w s`) into an area that shows its own view
(`SPC w e`, the picker) and closes with `SPC w d`; `C-c n w` goes to the work region. Every MCP tool takes an optional `neomacs_slot` (a or b; `slot` stays the window tool's own), `neom-emacs --slot b` and `neom-ert slot b` do too, and
the editor puts `editor.start` on the event log at start, which is when the live fixer asks for the patch list.
