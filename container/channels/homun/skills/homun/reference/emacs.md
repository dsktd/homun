# Neomoon's Emacs: slots, apps, MCP tools, the Stage, the eval log

## Neomoon's Emacs

UI rules for any Emacs view: `docs/emacs-ui.md` in the launcher repository.

Neomoon is an Emacs daemon, Neomacs by default (service `claude-neomacs`, socket
`~/claude/.services/claude-neomacs/socket`), with GNU Emacs (socket
`~/claude/.services/emacs/socket`) as the backup. Both run in the `claude-emacs` container;
Neomacs slot b (`claude-neomacs-b`) runs in its own, `claude-emacs-b` (same mounts, `NEOMOON_SLOT=b`,
no GNU Emacs, gateway or phone notifier; `neom editor start|stop|restart|show` and `container restart
only editor` cover both). Their `only` file is `editor` in both containers; their
sockets work from every container through the shared `~/claude`. From the manager you cannot
start or restart either; on the host: `podman exec claude-emacs claude-services restart <name>`.
`neom editor use a|b|gnu` on the host persists the choice, `container/editor-socket` resolves it for every entry point (host frames,
`neom-emacs`, the MCP emacs tools, the tracker). Calls never fall back to the other daemon: a
chosen daemon that does not answer fails them (`~/claude/.services/editor/log`, a failed doctor
row, which also names the daemon that answered the last call). The GNU service does not start
while `~/claude/.services/emacs/disabled` exists; `neom editor use gnu` removes it and starts the
backup, `neom editor use a` (or `b`, or the old `neo`) puts it back. The phone gateway stays on
the GNU socket.

A/B slots: Neomacs runs twice, slot a (`claude-neomacs`, bus name `neomacs`) and slot b
(`claude-neomacs-b`, bus name `b`, its own state, errors, settings, bus cursors and socket under
its service directory; same binary, packages and Elisp). `neom editor use a|b|gnu` names the
active one (`editor/use` holds `neomacs` for a); `neom emacs` opens a frame on it (with a Neomacs slot active, first through the host's own `neomacsclient` on that slot's socket; if that client or socket is missing or fails, through the editor container as before). `neom editor next
a|b [on [roles]|off]` chooses the tree a slot runs (the new `container/emacs-next` or the old one; the
user flips slot a, `docs/emacs-next.md` "Switching the desktop"). The active slot
is the user's; the other is the development slot (`container/emacs/neomoon-slot.el`, which follows
the file within 5 s, no restart): it sends no alarms, pushes, notifications or error reports,
refuses the user's words to roles and approval verdicts, keeps its compose drafts apart and
pauses its clock (`neomoon-slot-idle-render` lets you animate there). At a switch the newly active
slot takes the shared drafts. errwatch reads only the active slot's errors. Routing:
`neom-emacs` and the MCP emacs tools go to the development slot for an agent
(a session another session started, `CLAUDE_CODE_CHILD_SESSION`), to the active one for the
manager, Neomoon's frames and scripts; `NEOMOON_EMACS_TARGET=live|dev` or `neom-emacs --target live|dev`
overrides. `live reload` aimed at the active slot first reloads in the development slot twice and
runs `ert smoke` there (the `tests/el/<file>-test.el` of each reloaded file), and stops there:
the active slot never takes a reload while the slots run (the user, 12-11). Clean answers
`staged: dev slot clean ...`, else `failed: dev slot not clean`; either way `editor/dev/health`
keeps the outcome (`ok <args>` or the failure). The user switches to the staged slot with
`neom editor use a|b` (a one-key handoff, SPC q u, is being built). The development slot has no emacsclient fallback: down
is `noserver: dev slot not running`. Develop and shoot in the development slot; never restart the active one.
Which is which is mechanical: `container/editor-socket` (behind `neom editor use`) keeps two
symlinks, `editor/active` and `editor/dev`, at the slots' service directories, swapped atomically
on every look at `editor/use`. Live calls resolve through `active`, dev calls only through `dev`,
and the rpc router refuses a dev call (`refused: dev call blocked ...`, nothing sent, never routed to live)
unless the two links name different Neomacs directories and sockets and the dev daemon's bus
registry reports a `slot` other than the active one. Never work around a refusal or reach the
active slot by `--target live` or a raw `emacsclient` to test. The mode line badge shows `A` or
`B`, dim with `dev` in the development slot.

`claude-neomacs` ships disabled (slot b follows it); host config `neomoon.neomacs: true` (the old key `cockpit.neomacs` is still read) turns it on
(a host without it runs GNU Emacs only). Neomoon features of services a host lacks (ntfy, a paired
phone, the mechanic) are hidden or inert: check `(neomoon-has 'ntfy|'phone|'mechanic)`, never a path.
An interrupt alarm for the desk is a desk alert (`claude-attn-notify`): one line in the echo area (never a `*Warnings*` window: that is for faults), kept until dismissed: `SPC n l` lists the pending ones (`tabulated-list-mode`; RET opens the URL, `d` dismisses, `g` refreshes), `SPC n d` dismisses the newest, pending ones saved in `~/claude/.services/attn/alerts.json` and shown again at a restart, each alert and dismissal logged in `alerts.jsonl`; a tty frame also echoes it. `claude-attn-alert-hook` is where OS notifications attach.
`neomoon-ask` needs Claude Code's sign-in, which only the manager has, so `claude-emacs` asks
the manager's `ask` service over its socket (`~/claude/.services/ask/sock`).
A message from an Emacs carries a `client` attribute (neomoon-desktop or
neomoon-phone; older messages say host-gnu, host-neomacs, cockpit-gnu, cockpit-neomacs or phone).
All of its Elisp is in the launcher's `container/emacs/`: the views (`claude-*.el`, the
transcript and card among them), `widgetry/`, `apps/` and `neomoon.el`, the glue every configuration
loads. `apps/` holds the optional apps (flat, beside one manifest `neomoon-app-<name>.el` each, a
`neomoon-app-define` form naming the app's library and what it plugs into: hook functions, data
lists such as menu entries, interactive commands; `neomoon-apps.el` is the loader). Core never
requires an app, it asks a hook point (`neomoon-apps-run`, `-collect`, `-data`) and starts with the
app absent. An app is on unless its name is in `neomoon-apps-disabled` (Settings, Apps). Apps do
not count towards the 45k size gate of core, and ship to the phone like every file in `container/emacs`;
a new app is a live reload of its manifest, a feature file in `apps/` is mapped to its test
`tests/el/<feature>-test.el` like a core file. It is mounted live, so an edit applies when the file is loaded again, no build needed;
`neom-emacs load file path <file>` loads a `.el` file, from that directory or from an agent worktree's `~/claude/homun-wt/<name>/container/emacs/` only. `neom-emacs variable set name <var> value <data>` sets a variable of the tooltip-_, x-gtk-_, gcmh-_, claude-_, homun-* or widgetry-* families (never a secret one; `buffer` makes it local; `reset yes` puts back its definition); one that holds code, a path or a list is refused (`approval`): the user sets it.

Builds and tests: run them as `homun-compile <dir> <command...>` (`bin/`), not directly; it shows them as a `*compile: ...*` buffer in the user's Emacs (errors clickable), prints the output and exits with the command's status.

### Git as MCP tools

The `git` server of the `homun` plugin (`mcp__plugin_homun_git__*`; once the plugin is also shipped as `neomoon`, `mcp__plugin_neomoon_git__*`, and both are allowed) runs the treebundel steps
with fixed argv, no shell, so a commit or landing shows in the transcript as one card (hash,
subject, diffstat). Prefer it over git in Bash:

- `git_status(path)`, `git_log(path, n, range)`, `git_diff(path, staged, files)`: read-only,
  allowed without a prompt.
- `git_worktree(op, repo, workspace, branch, base)`: `add` fetches the bare clone and adds
  `~/claude/<workspace>/<repo>` on `branch` (default `feature/<workspace>`) from `base` (default
  `origin/main`, else `main`); `remove` removes it and the workspace when empty.
- `git_commit(path, message, files | all)`: stages exactly those files (or everything) and
  commits; returns `{hash, subject, stat}`.
- `homun_land(branch, worktree, wait, holder, tree)`: `bin/neom-land ... as <holder>` (default
  `manager`; `tree` is `[run, node]`); returns the landed main commit or the gate failure text.

Every tool refuses a path under `~/claude/.bare`, a value starting with `-`, and a commit message
with an attribution line (`Co-Authored-By`, `Generated with`).

### Calling it: the emacs MCP tools

The daemon has one checked door, a registry of entries `<object> <verb> [key value]...`
(`container/emacs/neomoon-api.el`). The MCP server goes through `homund rpc call`; when that says
"not serving" (a stale homund binary) it calls the primary's socket with the same entry itself and
notes it in `bus/editor/rpc/fallback.jsonl`, so the tools stay up. Reach it in this order:

1. **The `emacs` MCP tools** of the `homun` plugin (`mcp__plugin_homun_emacs__<object>_<verb>`, or `mcp__plugin_neomoon_emacs__...` under the `neomoon` plugin):
   one tool per registry entry with typed arguments, generated from the registry at session
   start. A tool list that lacks a new entry is refreshed by a new session.
2. **`neom-emacs <object> <verb> [key value]...`**, the same entries from a shell;
   `neom-emacs help` lists them.
3. **Raw `emacsclient --eval`**, only for developing Neomoon itself; it asks the user.

**Rule: prefer the MCP tools, never raw `emacsclient`.** Every raw eval is a permission prompt for
the user. Reading text or properties, refreshing a view, reading a display variable, running ERT and
byte-compiling all have tools (below); when one is missing, add an entry rather than eval.

Neither 1 nor 2 evaluates anything you pass, and both are in the eval log as `rpc`. The entries
used most:

| Tool (CLI: spaces for `_`)                                                                                              | Does                                                                                                                                                                                                                                                                                                                                                                             |
| ----------------------------------------------------------------------------------------------------------------------- | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `daemon_get` `view`                                                                                                     | the daemon read-only: `ping`, `probe`, `statistics`, `garbage-collection`, `timers`, `processes`, `file-watches`, `buffer-changes`, `messages` (`max`, `match`: `*Messages*` newest first), `clipboard` (length only)                                                                                                                                                            |
| `state_get`                                                                                                             | one JSON glance: roles, lease holder/age, host pin, running services, board row count                                                                                                                                                                                                                                                                                            |
| `doctor_get` `problems`                                                                                                 | the health checks as JSON (see "Doctor" in `operations.md`)                                                                                                                                                                                                                                                                                                                      |
| `page_open` `name`                                                                                                      | show `doctor`, `settings`, `todos`, `board` or `questions` without taking focus                                                                                                                                                                                                                                                                                                  |
| `window_get` `view`, `window_set`                                                                                       | every window and frame (`view tree` for a compact tree); show `buffer` or `file` in the window named by `slot`, `window` or `showing` (`slot slate` is the free window under the board)                                                                                                                                                                                          |
| `buffer_get`                                                                                                            | with `name`: the text from `from` (`chars`); without: the buffers (`match`, `max`)                                                                                                                                                                                                                                                                                               |
| `buffer_edit` `file`/`name` `old` `new` `agent` `accept`                                                                | edit a file open in Emacs inside its live buffer, never on disk: `old` must be unique, one undo unit, not saved; an error when the file is not open or the user's point is in `old` (retry); your wisp flies to the edit; the user's own text (blue) the edit overlaps becomes plain document text; `accept` true with `new` equal to `old` clears that mark and changes no text |
| `buffer_props` `name` `pos`/`match`                                                                                     | text property runs and overlays at a position or the first regexp hit, read-only                                                                                                                                                                                                                                                                                                 |
| `view_refresh` `buffer`                                                                                                 | draw a Neomoon view again (transcript, Stage scene, board, any claude-_/homun-_ view); without `buffer` every shown one                                                                                                                                                                                                                                                          |
| `ert_run` `file` `selector`, `compile_check` `files`, `compile_result` `id`                                             | ERT or byte-compile in a fresh batch Emacs (checkout under ~/claude); poll `compile_result` for status, summary and tail                                                                                                                                                                                                                                                         |
| `stage_show`, `stage_patch`, `stage_focus`, `stage_get`, `stage_publish`, `stage_snapshot`, `stage_close`, `stage_list` | Stage scenes in the stage region, one tab each (see "Explaining with the Stage"); `stage_snapshot` is a PNG of what the user sees                                                                                                                                                                                                                                                |
| `board_get` `redraw`, `transcript_refresh`                                                                              | the board's rows (drawn again first with `redraw yes`); render a transcript again                                                                                                                                                                                                                                                                                                |
| `transcript_focus` `slot` `back` `redraw`                                                                               | show the focus (reading) view of the main transcript in `slate` or `main`, unselected; `back` turns before the end                                                                                                                                                                                                                                                               |
| `load_file` `path`                                                                                                      | load a Neomoon `.el` file again (Neomoon's directories or a `homun-wt` worktree, under 1 MiB)                                                                                                                                                                                                                                                                                    |
| `face_get`, `face_set`                                                                                                  | attributes of `claude-*` and `widgetry-*` faces; `reset yes` puts the defface back                                                                                                                                                                                                                                                                                               |
| `variable_get`, `variable_set`                                                                                          | a variable's value (whole for Neomoon's own and display variables such as header-line-format, mode-line-format); set or `reset` one (risky ones ask the user)                                                                                                                                                                                                                    |
| `settings_get`, `settings_set`                                                                                          | the user's settings page, checked against each row's limits                                                                                                                                                                                                                                                                                                                      |
| `library_check`, `mode_set`, `fonts_check`                                                                              | feature/library lookup; any known minor mode on or off (server-mode, global-auto-revert-mode, epa-_, auth-source-_, debug-on-* ask the user; each call is in api.log); glyph coverage of a string                                                                                                                                                                                |
| `profile_start` `target`, `profile_report`                                                                              | CPU profile or redraw timing in the background, then its report                                                                                                                                                                                                                                                                                                                  |
| `frame_screenshot`, `approve_demo`                                                                                      | a PNG of a frame; a harmless demo approve card for screenshots                                                                                                                                                                                                                                                                                                                   |
| `compose_get`                                                                                                           | the compose box                                                                                                                                                                                                                                                                                                                                                                  |

A call that needs the user fails with `approval` and is not run: ask the user to do it themselves in Neomoon (there is no remote approval until a verifier outside the containers lands). The CLI-only entries of `claude-emacs` (`frame open`, `focus set`, `ask *`, `echo say`) are not tools. Answers are capped at 4000 characters; the JSON ones drop rows to fit and say how many in `cut`.
To add an entry, add one `neomoon-api-define` to `neomoon-api.el` and load the file: it is then a
tool, a CLI verb and a help line.

**Live previews of a branch's Elisp** (`claude-preview.el`): Elisp on a branch reaches Neomoon only
after the merge queue and the live reload of main. For a visual change, once your own tests pass,
call `preview_load` (`neom-emacs preview load worktree ~/claude/<ws>/homun files '["claude-x.el"]'`,
files relative to `container/emacs/`, JSON list) and the user sees it in the running Neomoon as soon
as the gate passes, before it lands. The call returns at once with `{id, branch, state: "checking"}` (the
gate runs in child Emacs processes and never blocks the daemon); to wait for the result poll
`preview_list` from outside the daemon (a sleep between calls) until the entry's `state` is `loaded` or
`failed` (`why` holds the output). Before loading anything the gate byte-compiles the files with warnings as errors and runs
their ERT files (`tests/el/<name>-test.el`) in a batch Emacs; a failure loads nothing and is state `failed`. Refused always: `init.el`, `neomoon.el` (and the old `cockpit.el` stub), `neomoon-paths.el` and the compile skip
list of `neomoon-elc.el` (the load-path files that crashed the daemon); the worktree must be
`~/claude/<ws>/homun`; at most 5 branches at a time, one entry per branch (a new load of the branch
replaces its entry). `preview_list` shows the ledger (`ledger.json` in `.services/preview/`: id, branch,
sha, worktree, files, time; the Work page shows a "previewing: <branch>" pill with Revert per entry) and
`preview_revert id` loads main's copy of each file again (a function only the branch defines stays
until a restart; the answer says which files had no main copy). A preview ends by itself: a live reload
of main supersedes it (the file leaves the entry); a dropped branch (worktree gone or on another
branch) or a failed land (`gate-failed`, `conflict`, `failed` in the merge queue) reverts it and says so;
a landed branch clears it. A restart of the daemon drops every preview. Every step is an event of source
`preview` on the event log (`preview.load`, `preview.revert`, `preview.gate-failed`,
`preview.auto-revert`, `preview.superseded`, `preview.landed`). It does not replace landing: land the
branch as always.

Emacs itself comes in two flavours: plain (stock Emacs, `init.el`, Neomoon menu on C-c c and
SPC H; SPC in evil normal/motion/visual is Doom's leader as transients, `neomoon-leader.el`,
winning over every mode's SPC; SPC m opens the mode's own transient; SPC h has the `helpful-`
commands on f v k x o F m . and `describe-*` when helpful is missing, mode on M, face on E) or a
Doom build of the user's own Doom directory, when the host config names it in
`neomoon.config` (home-manager: `programs.neomoon.config`; old key `cockpit.config`; menu on SPC o c). The user's configuration is theirs: do not edit it, and
put nothing personal into `container/emacs/`. Changing the key or rebuilding is the user's
(`neom container restart only editor`, or Update Emacs in Neomoon).

### Explaining with the Stage

Show a scene when words alone are slow: a mechanism, a flow, a plan with states, numbers that move. A short answer needs none. Draw with `stage_show`, change it with `stage_patch`, say where to look with `stage_focus`; then write one line in the reply that points at it.

Nodes (`type`; each may have a string `id`, unique in the scene; every one has a text render, so the terminal and phone read it too):

- `col`, `row` (`children`), `text`/`md` (`text`, `face` title dim ok warn err accent now), `table` (`rows`), `stepper` (`steps`, `states` of done now next failed you per step or `current`, `notes`, `layout` "line"), `meter` (`value`, `min`, `max`).
- `graph` (`nodes` each with `id` and `label`, `edges` as `[from,to]` id pairs, `layout` "layered"), `timeline` (`events` each `{at,label}`), `chart` (`kind` line bar spark hist, `data` a list of numbers), `layer` (`children`, `vars`) holding `shape` (`kind` circle rect line arrow polygon path text; `x y r w h x2 y2 size opacity fill stroke`), `widget` (`kind` meter slider toggle button selector chips; the last four are live controls: a press or change is an event, or calls Neomoon's own action for the node id; `min max step decimals choices` for sliders and pickers).
- A value may be a literal, `{"bind":"topic"}` or `{"expr":["+","a",1]}`. Expressions are data: variables from `vars`, ops `+ - * / sin cos abs min max mod pow sqrt floor lerp ease clamp`.
- Live: `stage_publish {topic, value}` (or `homun-msg send stage <topic> <json>` from a script) sets `stage.<name>.*` or `state.<owner>.*`; bound nodes redraw within a frame. `stale_ms` on the scene hatches a node whose topic stays silent that long and raises `alarm.stale` once.
- `buffer` (`buffer` a buffer name, `lines` 12): the tail of that Emacs buffer with its faces, live, e.g. a compilation or log buffer as a page. The text also rides in the scene's `bound` under `buffer:NAME` (lines of `{t,f}` spans), so the phone shows it.
- Dotted bind paths read into a published object: `{"bind":"stage.job.p.phase"}` after publishing the object `stage.job.p`. Bus values may be scalars or strings.
- Animate: a patch op `{"path":"/g/nodes/mgr/x","animate":{"to":40,"ms":400,"ease":"out"}}` stores the value at once and tweens the picture (ease linear in out inout).

Patch ops are `{path, set|insert|remove|animate}`, paths by id (`/node/field`, `/node/list/item-id/field`, `/node/list/-` appends), all or none, at most 64 ops and 20 patches/s; `if_version` refuses a stale edit. Only the owner patches or closes. Refusals are `{error, field, limit?}`: fix the field named.

Inline and Live: a fenced ` ```stage SCENE-ID ``` ` block, or `[label](neomoon:scene/SCENE-ID)`, in your reply embeds that scene in place, live on the desktop and the phone, and freezes at its final state when the scene closes (use it for short tasks that will not scroll far). Pinned scenes are all listed on the Live page (the `live` tab of the stage region, the Live tab of the phone); RET or a tap opens one full size.

Stalls: Neomoon's mode line ends with a stall dot (dim with the last lag in ms; amber for a 50-500 ms hitch; red for 500 ms or more until the user clicks it, 30 s at most; `neomoon-freeze-watch.el`). Mouse-3 on it or `M-x neomoon-freeze-report` lists the logged gaps.

Roles: `gt` / `gT` in the transcript (interface state), the mouse's forward / back buttons over a Neomoon window (over the stage they walk its tabs), `C-c c r` in the Neomoon menu (the phone menu: N) move the transcript windows and the compose box together to the next or previous role that has a session (`M-x neomoon-switch-role`; with a prefix, ask by name). The header line shows the role by its host-local name. The tab bar (app `role-tabs`, `apps/neomoon-role-tabs.el`; desktop only, the phone keeps its own tabs) has one tab per such role beside Neomoon's own tab: the role shown is the selected tab, a click shows that role (the layout stays; a tab is a role, not a window configuration), a tab marks a turn under way (…), a permission request waiting (!) and the unread count, and a role that waits on the user or has unread messages wears the face `neomoon-role-tab-attention` (static: the frame shader does not know the tab's pixels). It redraws on the unread, permission and question hooks, never on a timer. One role's transcript lives in one frame: a click on the tab of a role another frame shows (and `gt` / `gT`, which skip it) raises that frame, and that tab wears ⧉. A middle click on a tab, `gd` in the transcript menu or `M-x neomoon-role-tab-detach` gives the role a frame of its own, laid out like any Neomoon frame (this frame moves to another role if it showed that one); closing the frame only closes it, the role stays reachable by tab. The right button stays the wisps'. The Refresh schedules entry of the Neomoon menu moved from `r` to `S`.

Pointing: put `[the build step](neomoon:stage/SCENE/NODE)` in your reply and it becomes an anchor that lights that node when the user hovers it (and the node lights the text); `[the plan](neomoon:stage/SCENE)` is a chip for the whole scene, still readable after the scene closes. `stage_focus {id, node, note}` brings a scene forward with a callout on a node, never taking focus. `stage_focus {target:"file:PATH:FROM-TO"}` pulses those lines of a buffer that visits PATH, moving neither point nor windows (`shown` false when no buffer visits it).

Lifetimes (`lifetime`): `turn` (default; goes at the user's next message), `ephemeral` (the owner's turn ends), `pinned` (until the user or you unpin), `system` (its owner closes it). At most 6 scenes are open; the least recently used turn scene goes first. Closing keeps the last state. Check your work with `stage_snapshot`.

Presets (Neomoon's own, Elisp-built; copy the shape for your own scenes):

- `agent`: a subagent's run, live; opens by itself for a subagent view. Title and steps are bound text: `{"type":"col","children":[{"type":"text","id":"head","face":"title","text":{"bind":"agent.ID.head"}},{"type":"md","id":"steps","text":{"bind":"agent.ID.steps"}}]}`.
- `plan` (`neomoon-stage-steps`): a titled stepper: `{"type":"col","children":[{"type":"text","id":"title","face":"title","text":"Plan"},{"type":"stepper","id":"steps","steps":["read","patch","test"],"states":["done","now","next"],"notes":["","",""]}]}`; patch `/steps/states` as the work moves.
- `update` (`neomoon-stage-build`, scene `update`, lifetime system): an image build, a one-line stepper, a bound meter and info, buttons: `{"type":"col","children":[{"type":"stepper","id":"s","layout":"line","steps":["pull","build","roll"],"states":["done","now","next"]},{"type":"widget","id":"meter","kind":"meter","label":"build","value":{"bind":"state.update.pct"}}]}`.
- `ask` (`neomoon-stage-ask`): typed questions, each `(id text kind options)` with kind choice, many or text. Each is answered on its own: the first answer reaches you at once as a stage event (`origin=stage`, `node=<id>`, `kind=answer`, the body is the answer JSON `{id,question,choices,text,status}`, the same object the Org question buffer submits). Org question files stay the long form.
- `pulse`: not a scene: the `stage_focus` file target above.

Scene kit (desktop; `neomoon-stage-kit.el`): six live node types, so a scene that moves is a few lines of spec and no code. Each binds its own data, animates on the clock by rewriting only its changed lines, and opens what it shows on RET or a click. All take `id`, `width` (48) and `label`.

- `ring`: progress, from `topic` (a `stage_publish` value 0..1, or 0..`max`) or `start` (epoch) and `span` (seconds, 1800); `agent` adds a spinner while that agent runs and opens its run detail.
- `log`: the tail of a build, `compile` (a directory: the newest compilation buffer there, so `bin/homun-compile`'s) or `buffer` (a name); `lines` (4). `tests`: pass and fail counters parsed from the same output (ERT, cargo, pytest).
- `files`: the files `git status` names in `dir`, lit when touched; `cols` (3), `max` (9). `commits`: the commits of `dir` since `base` (main), a graph that grows a node per commit.
- `budget`: the 5h plan gauge from usage-db (shown only while the 5h window is live: its newest reset is in the future); `low` (80) turns it warning.

- More parts (`neomoon-stage-kit-parts.el`): `log`/`tests` also read a log `file`, or `latest` (a buildlog project directory: the log of its latest.json, for `tests` the newest log with a test result) and `skip` (regexp of lines to drop). `prs` (`repo`, `numbers`, `max`): title, CI state and +/- of PRs from `gh`, fetched async, cached, every 5 min or when the "fetched" span is clicked. `buildstat` (`latest`): pass or fail, duration, first error. `players` (`file`): sessions and matches of a server log's summary line. `checklist` (`items` of `text`, `state` done/now/next, `open`, `line`). `section` (`file`, `heading` regexp, `max`): the list items under a heading, each opening the file at its line. `layout` (`ron` or `file`, `rows`): box diagram of a saved panels layout, SVG. `cycle` (`steps` of `label`, `sub`, `open`, `line`; `rows`): a loop diagram, SVG. `M-x neomoon-stage-project-show` picks the project scenes yakvc, panels, undertow (`neomoon-stage-project.el`).

Example: `{"type":"col","children":[{"type":"ring","id":"r","label":"build","topic":"stage.build.pct"},{"type":"tests","id":"t","compile":"/home/u/claude/ws/repo"},{"type":"log","id":"l","compile":"/home/u/claude/ws/repo","lines":3},{"type":"files","id":"f","dir":"/home/u/claude/ws/repo"},{"type":"commits","id":"c","dir":"/home/u/claude/ws/repo"}]}`. Neomoon's own scene `agents` (`M-x neomoon-stage-kit-agents-show`) composes these per running agent and changes only on agent start and finish, build pass and fail, a merge into main and budget low.

## Emacs eval log

Every `emacsclient --eval` (or `-e`) to the container Emacs socket is logged, even through
the `emacsclient` on PATH (a shim in `/opt/homun/shims`, which leads PATH in every container;
call it by name and do not bypass it with a Nix path).
One JSON line per call goes to `~/claude/.services/emacs/eval-log.jsonl`: ts, role, session,
caller, kind (`raw`, `rpc`, or a known tool), form, code, ms, result_len, result (2000 chars).
Forms touching the secret widget have their string literals redacted. Rotated at 20 MB, 3 gz
kept. Prefer the emacs MCP tools or `neom-emacs` over raw evals; the log is how new API entries
get chosen.
