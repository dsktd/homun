# What Neomoon shows: pages, board, transcript, fences

## The Work page

The stage region opens on the `work` tab (`neomoon-work.el`): every group of
`~/claude/design/homun-neomacs/work-groups.eld` (`:id :name :keys [:repos] [:milestones]`, first
key match wins, the rest is Other) with its progress bars, milestone grid and timeline, running
agents and their age, queued items (Mechanic queue, open tracker entries) and newest commits. It
reads only files on disk, watched, with a 1 s mtime check as fallback; a failed source shows as a
`!` line. To put work in the right group, edit the groups file: no code change.

The page opens with a Trains section: the restart schedule in `~/claude/.services/manager/trains.json`
(a train is one restart; each has an ETA, a state and items of a kind and a state, `must` ones
counted by its meter). The Manager keeps it with `bin/homun-trains` (`item <train> <text> kind <k>
state <s> [must|optional]`, `move <text> to <train>`, `state <train> open|closed|released|planned` (old boarding, leaving, done still work),
`show`), never by hand; the section redraws in place when the file changes.
Item states are moving to the task list (M3 step 3), behind a flag for one day: with
`NEOMOON_TRAINS_SOURCE=tasks` for `bin/homun-trains` and `neomoon-trains-source` `tasks` in Emacs
(both default `json`), a train's items are the task records tagged `train=<id>` (file one with
`neomoon-task set <id> train <t>`), state and meter from the record (running shows as working,
done as landed, lost as lost), and trains.json keeps only the plan fields under `plan.<task id>`
(`homun-trains plan <task-id> must|optional [order <n>] [notes <text>]`). `homun-trains diff`
compares the two views (items only in one, states that differ); `homun-trains migrate` reports
which items match a task record (by id in the text or an exact title) and which do not, and
`migrate apply` tags the matched tasks, writes the plan-only form (unmatched items kept under
`unmatched`) and keeps the old file as `trains.json.pre-tasks`. The tool `trains_get`
returns it as JSON, and the phone's Board starts with the open train's one line.

## The Agenda page

The `agenda` tab of the stage (`neomoon-agenda.el`) lists the tracker and the session todos as
Org agenda items grouped by `org-super-agenda` (a Doom package, declared in
`container/emacs/doom/local-packages.el`). `t` toggles a todo state, `RET` visits the item, `g`
refreshes, `?` shows the keys. Its first group, "Waiting on you", holds the WAIT items and those
naming the user as a whole word: the word is `neomoon-agenda-user` ("you" by default), set to the
user's own name in the host's Emacs configuration, never in this repository.

## The work tree

For hierarchical parallel work (a lead splits a goal into streams and tasks that agents take as
their deps land), keep the plan in `bin/homun-tree`, one JSON file per run in
`~/claude/.services/worktree/tree/<run>.json`. Change it only through the CLI, which locks,
writes by rename and refuses invalid moves:

```sh
homun-tree new <run> <title> [repo <path>]
homun-tree add <run> <id> stream|task <title> [under <parent>] [after <id>]... [scope <path>]... [budget <tokens>] [repo <path>] [branch <name>]
homun-tree set <run> <node> [repo <path>] [branch <name>]   # change where an existing node lands
homun-tree ready <run>                 # tasks whose deps have all landed: hand these out
homun-tree claim <run> <task> <agent>  # ready or failed -> running, owner = agent id
bin/neom-land <branch> <wt> as manager tree <run> <task>   # land the branch and record its commits: the way to land a launcher task
homun-tree land <run> <task> <commit>...   # a task of another repository: record commits that are on its branch
homun-tree fix <run> <task> <commit>...    # replace a landed task's commits (same check as land)
homun-tree fail <run> <task> [why]  |  homun-tree drop <run> <node>  |  homun-tree show [<run>] [json]
```

Without `repo` a run is launcher work: its tasks land on main of `~/claude/_tools/homun`, through
`bin/neom-land`. For work elsewhere, give the run a `repo` (a checkout or bare clone), or one task
or stream its own; a node without one takes its nearest ancestor's. `land` and `fix` refuse a
commit that the task's `branch` (default `main`) of that repository does not contain, so a task
whose work stays on a local branch names it and is landed by hand with `homun-tree land`.

A task stores open, running, landed, failed or dropped; ready and blocked are derived from its
deps, and a stream's state from its children (landed once all of them landed or were dropped), so
a dep may name a stream. Use the board agent id as owner: Neomoon's `tree` tab of the stage
region (`neomoon-tree.el`) shows every run, streams folding, each task with its glyph, the owner's
live activity, its repo and branch when it names one, `⇠ dep`, age and commit, and RET opens the
owner's detail.

## View the raw source

gS on a message in a transcript (interface state; also in the ? menu) opens `*source: <uuid8>*` in
the stage region and selects it: the text exactly as stored in the session file, markdown and
widget blocks untouched. t toggles to the whole record as pretty-printed JSON, q closes it.

## Rewind to here

R on one of the user's messages in a role's transcript (interface state; also R in the transcript's
? menu) asks, after a Yes/No, to rewind that role's conversation to just before the message.
Neomoon writes `{"uuid"}` to `~/claude/.services/<role>/rewind`; the role's `start.sh`
watcher runs `container/session-fork request <role>`, which copies the pinned transcript into a
new session id cut before that message (the original is only read), pins it in
`~/.claude/<role>-session`, and restarts claude on it through the mode-flip path (terminal or
headless alike). The message's text goes back into the compose box. Conversation only: files
changed since stay changed. Errors are in `~/claude/.services/<role>/rewind.log`. Never write
that request for a role yourself; it is the user's. A container whose `start.sh` predates this needs
one restart. In the new tree (`container/emacs-next/`, app `nm-rewind`) R sends the shim's input op
`rewind` with the id of the user's block instead, and the role's broker writes the same request
(`docs/session-shim.md`, "Input"): that op is the user's too, never send it for a role yourself. S
there (`nm-search-sessions`) lists the role's past sessions from the broker's read-only `sessions`
document and copies the id of the one chosen.

## Living conversation (opt-in, `neomoon-living`)

Off by default; the user turns it on in Settings (Transcript). Then the transcript is a document
the user and you keep accurate together (`container/emacs/claude-living.el`, `-draft.el`):

- The user edits: insert state (or e) in a transcript makes every message editable as raw source,
  tool output stays read-only, new entries wait. C-c C-c sends you one message, `The user edited the
document, N entries:` with a line `<who> <id>: <word diff {-old-}{+new+}>` per entry and
  `Treat this as the current document.`; take the edited text as what was said. C-c C-k drops it.
- You revise your own entry: a reply that starts with the line `revise <id>: <new text>` (to the
  end of the message) replaces that entry's text, shown as a live edit. `<id>` is the message's
  uuid, or `UUID/INDEX` for a later text block of it. Only your own entries; propose changes to
  the user's in words.
- Revisions are kept in `~/claude/.services/transcript/revisions.jsonl`; H on a revised entry
  folds its history. The phone shows only the latest text and has no draft.

## Facelift

Baseline, desktop and phone, no setting and no mode (`container/emacs/neomoon-facelift.el`;
`neomoon.el` and `homun-remote-start` load it; loading it twice is free, nothing is redrawn). A calm grey theme over the
current one: the user's messages in orange, the manager's in deep blue, another role in its role
colour (names, bars, the board's session dividers, the living afterimage); tools grey on one line
with their status flush right; slim header and mode lines.

## What Neomoon shows of your session

The user works from Neomoon, so what it draws is what they see of you:

- **Past sessions** are searchable: `g/` in a role's transcript (menu `/`) runs ripgrep over the
  user and assistant text of every session in the role's `start.log` (rotations included); RET on a
  hit opens it read-only with the turns around it.
- **Permission prompts**, a subagent's included, are cards of one `approve` queue scene on the
  Stage: the agent, the risk class the hook gave it (`homund` risk rules: read-only, writes,
  network, outside worktree, destructive), the command, Deny, and a tick box for Deny selected;
  a new card ignores presses for a second. The phone draws the same queue. **Allowing works only
  in the terminal** until a verifier outside the containers lands: every process in a container
  can write `approve/answers/`, so the hook, the brokers and the gateway honour only deny (and an
  AskUserQuestion's answers) from there, and there is no Allow button anywhere, no quiet mode.
  Do not rely on a remote approval: an unanswered prompt falls through to the terminal prompt
  after the hook's window (a headless role's is denied). No API entry or `ui_click` answers a card. **Permission cooldown** (setting
  `claude-approve-cooldown`, on in the code; the user can turn it off in Settings, so read it;
  `claude-approve-cooldown*` settings, file `approve/answers/cooldown.json`): a subagent
  that raised 3 prompts within 10 minutes is denied for 10 minutes more, and a second raw
  `emacsclient` prompt is denied at once; the reason names the `mcp__plugin_homun_*` (or `mcp__plugin_neomoon_*`) tools,
  batching, or reporting to the manager. The manager's own session is never limited; each denial
  is a `PermissionCooldown` event (errors filter) and a journal line. **Auto-deny** (the quick strip's toggle, the
  marker `~/claude/.services/approve/answers/auto-deny`): while it is on, every permission prompt
  is refused at once. Every session and subagent is told the state at its start (and after a
  compaction) by the plugin's hook `hooks/auto-deny-context.sh`: "Auto-deny is ON: ..." or
  "Auto-deny is off."; switching it on in the board asks "Why? (agents see this)" (default: the
  last reason, else "The user is away; don't wait for approvals — report back instead"); the reason
  (≤ 200 chars) is the marker's contents, shown in the Waiting-on-you header, added to that
  context and sent in every denial as "Auto-denied: <reason>" (needs an image rebuild for
  homund); off clears it; it can change later, so before a call that would prompt check
  `test -e ~/claude/.services/approve/answers/auto-deny`. While it is on, use MCP tools
  (`mcp__plugin_homun_git__*`, `mcp__plugin_homun_emacs__*`) and commands that are already
  allowed, do not try a call that would prompt, and put `needs permission: <command> — <why>` in
  your report; the manager collects these and asks the user, which can take hours. A manager that
  briefs an agent passes that rule on and relays what comes back. Requests already pending when
  the user switches it on are denied 15 seconds later with the same reason (their cards count
  down), unless answered first or the switch is taken back. The answer may come from there or from the terminal; when
  neither comes within a minute the terminal prompt is the only one left.
  A headless session (see "Session mode" in `bus.md`) has no terminal prompt: the card is the only way, and no
  answer in 5 minutes denies the tool use with a message saying so.
- **Background work**: the shell commands and agents the main session leaves in the background
  are listed with a stop button (Background tasks in the Neomoon menu), and running shell
  commands sit under the session's row on the board. Stop is a request: it arrives as a
  `tasks-stop` alarm naming the task id (an agent's, or a shell command's `b...` id); stop that
  task and nothing else.
- **Unread**: a persistent session's line on the board shows a quiet `● N` after its name while N
  of its assistant messages arrived since a window of a focused frame last showed its transcript;
  the transcript then draws an `── unread ──` divider above the first of them until it is out of
  sight, and `u` (evil `gu`) jumps there (`neomoon-unread.el`, docs/neomoon.md).
- **Board columns and peek**: a board row reads Status (the state dot and a short kind: `● impl`,
  `● research`, `● main`, `◌ job`), Activity, Tokens, Task, then Where, Type, Model, Age, Context.
  Narrow, Where goes first; Status, Activity and Tokens then take their short forms before the
  optional ones (Type, Age, Model, Context) and last of all themselves are dropped; Task stays.
  TAB on a row (`claude-board-toggle-peek`, also in the board's `?` menu, evil normal state too)
  opens a dim peek under it, the agent's last output and last three tool calls, read from the
  cached agent info (`claude-agent-info-peek`); TAB folds it, other rows keep theirs.
  The board's toggles are a transient (`claude-board-toggles-menu`): `s` on the board, SPC m s, `s` in
  its `?` menu, or the Toggles button in the controls line, which shows its key (`Toggles [s]`) only
  while the key works (board window selected, evil in normal state, a keyboard; the phone has none:
  `widgetry-no-keyboard`; any button takes `:key (KEY . COMMAND)`). One key each, with its state and
  what it does in the line: `h` activity
  history (the Latest column), `f` follow edits, `t` tail transcripts, `c` compose with the main
  transcript, `d` auto-deny (`claude-board-toggles`). A key applies at once and
  is saved with the Settings page's store (`claude-settings-set`); the menu stays open. Toggles away
  from their default are named in the board's header line.
  Buttons in a window that is not selected are inactive (`widgetry-button-active-p`): no border
  (buttons of the selected window have an accent one), no hover, text colour unchanged, and the
  first click only selects the window; only a disabled button greys its text. The phone
  (`widgetry-no-keyboard`) is always active.
- **Board, Updates, For you**: the board shows agents only (rows, the manager's context and
  state) and a "Waiting on you" section (`claude-board-waiting.el`): one row per pending permission
  prompt (Deny; the row says how to allow: in the terminal, or for a headless role `neom role mode <role> terminal` first) and per open question of the manager (jumps to its message), oldest first
  with the age; the heading names the approval modes in force. The update lives on the Updates page (`u` in the Neomoon menu, `U` on the board,
  `u` or the Neomoon menu on the phone; `neomoon-updates.el`): a verdict first (All good, Update ready: recreate when idle, or
  Broken: what) with the one fixing button (Recreate, Retry sync, Live on, Update or Restart Emacs),
  then one chip line per channel (pin, image with a build meter and pulled or built locally, live code,
  Emacs build, dotfiles CI, publish workflow; a source that is missing reads dim "unknown"; the two CI
  channels have no source yet). Folded below: the stage.log and Emacs update.log in log boxes, the
  stepper of launcher changes (main → published → pin → live per role, each phone's loaded Elisp), and
  hold-to-confirm rollback buttons.
  The stage's views are the dock (`neomoon-dock.el`): a one-line window right above the stage (region
  `dock`, `*neomoon: dock*`) with a widgetry button per view (Work, Agenda, Tree, Questions, Live, the
  scenes and pages, and every other buffer shown on the stage, files first, with a close ×), the shown
  one highlighted, and a "+N ▾" pill for what does not fit (todos go there first). `gt`/`gT` walk the
  same list. Where there is no room for a dock (the narrow marquee, the phone) the stage's mode line
  names the view and `g s` (`neomoon-dock-pick`) asks for another. There is no tab line on the stage.
  The view picker (`neomoon-picker.el`, `neomoon-view-picker`, default on, desktop only): every
  region window but compose starts its header line with a view icon; a click on it, or `SPC w e`,
  asks for a view with `completing-read` (vertico, grouped, the icon as annotation; Talk, Board, the
  stage tools, scenes, pages, other buffers), the current one marked, and the pick turns that window
  into it. The window keeps the view in its
  `neomoon-view` parameter, saved with the layout and restored after a restart. With it on there
  are no tab lines on desktop windows; the phone's tabs are unchanged.
  The plan usage is always in view (`neomoon-usage.el`; the 5h part only while the 5h window is live, i.e. the newest sample's reset is in the future, else just 7d, and the same everywhere 5h appears): `5h ███░░ 42% ↻1:20 · 7d 66% ↻3d` in every
  Neomoon frame whatever has focus (`neomoon-usage-position` frame, the default: the tab bar, or the
  header line of the board and the compose box on a frame without one; or mode-line, tab-bar or nil; `neomoon-usage-format`
  full or compact), coloured by `neomoon-usage-warning` (75) and `neomoon-usage-error` (90), with `⚠16:40`
  and a tooltip "at this pace 5h hits 100% at 16:40" when usage-db's forecast.json predicts exhaustion
  before the reset; "usage ?" without data. One cache refreshed every `neomoon-usage-interval` (30 s)
  serves the board, the stage's Work tab, the dashboard and the phone strip (compact form). A click
  opens the dashboard (`neomoon-usage-action` dashboard or grafana, `/graphs/d/forecast`).
  The mode line's "N for you" pill (the phone's top strip) opens what waits on the user: approvals,
  open question buffers, unanswered transcript buttons, a sign-in ending within a day, and the
  manager's own items. Those are the manager's to keep, in `~/claude/.services/for-you/items.json`,
  written only with `bin/homun-for-you add <id> host|playtest|approval|ask <title> [command <text>]`
  and `del <id>` once done; Emacs only reads it. File a host command or a waiting playtest there.
  The review inbox: every finished result the user should read (research, a prototype, a design, a
  feature, a fix, a review) is filed instead of left in the transcript:
  `neom review add --kind research|prototype|design|feature|fix|review --title T --summary S
[--project P] [--link PATH_OR_URL]... [--image PATH]... [--decision 'id|question|opt1,opt2|recommended']...`
  (summary at most 3 lines; `bin/neom-review` works in a container too; one short push goes to the user).
  `neom review list [--status unread]`, `set ID read|done`, `decide ID DECISION OPTION`. The entries are JSON
  lines in `~/claude/.services/reviews/reviews.jsonl`; the user reads them on Neomoon's Reviews page (R in the
  board menu, or the "N for you" pill; on the phone the Work tab's Reviews row). A decision they press is
  recorded and reaches you as the user's message `[decided ENTRY/DECISION=OPTION]`: act on it. The new tree's
  remote client (`nm-remote`, its Inbox tab) has no CLI: there the message is the only record, so when it
  comes from a device and `neom review list` shows that decision without a choice, run
  `neom review decide ENTRY DECISION OPTION` yourself first.
  The narrow and portrait layouts (not the phone) end in the foot (`neomoon-foot.el`): a window of
  `neomoon-layout-foot-lines` lines (1 to 6, default 1; a taller one lifts the compose box on a portrait
  monitor) at the very bottom, region `foot`, `*homun: foot*`, never reached by `other-window` and
  kept by `delete-other-windows`. One line: the boarding train (`neomoon-trains-line`), usage 5h/7d,
  the open error count, the GPU (busy while a job holds `~/claude/.services/locks/gpu.lock`) and the
  active build (`neomoon-foot-build-function`, unset until the progress view lands). It redraws only
  when that text changed, on a file watch (trains, errors, locks), the usage refresh or an error
  record; no timer. Wide layouts have none.
  `SPC w o` in a narrow or portrait layout peeks (`neomoon-layout-peek.el`): the wide arrangement
  squeezed into the frame until the next key or click, then the narrow one back, point and scroll
  kept. A second tap within 400 ms (`neomoon-layout-peek-double`) pins it until the next `SPC w o`;
  the selected window's mode line says "pinned". A frame under `neomoon-layout-peek-min-columns` x
  `-lines` gets the wide arrangement in a child frame over it instead. Elsewhere `SPC w o` is
  maximize as before, refused under the layout lock.

- **Activity** (`neomoon-activity.el`, buffer `*homun: activity*`): the live tool calls of one agent,
  the main session by default (`i` in the Neomoon menu, Activity in the phone's Neomoon menu, `V` in
  its transcript menu), a board row's agent with `a` on the board or in the agent detail; `s`
  switches. The feed is grouped in turns (one user prompt each): a header `── 18:52 · first words
─── 14 tools · 1m 12s` in local time, older turns folded to it and the newest open; TAB folds or
  opens a turn (on its header) or an entry's whole output. An entry has a fixed status column (`✓`,
  `✗`, a spinner with the seconds while it runs, then the duration from the tool_use and
  tool_result timestamps), then the glyph and headline of the transcript's tool rows (Read, Edit
  and Write with a short diff, Grep/Glob with hits, fetches, MCP calls, any other tool by name);
  a Bash call shows its description, its whole command wrapped (never cut) and the first line of
  its output; RET opens the full command, input and output in `*homun: activity output*`, `f`
  opens the entry's file. 200 entries. The newest file is
  shown in `*homun: activity file*` (beside the feed, or `p` on a narrow screen): the visiting
  buffer, else the file, else the transcript's text; RET there opens it at the line. Local transcripts
  are followed by file-notify; on the phone a background agent comes from the gateway's api entry
  `agent activity`, fetched again at each glance (new allowlist entry: needs a gateway restart).
  It is no stage tab by default: the Work page holds an Activity section (`neomoon-work-activity.el`),
  the shared log box (source header naming the agent, the last `neomoon-work-activity-rows` = 12 calls
  with status cells and diff bars, the rest behind "N more lines") that appends live without a
  redraw of the page; RET on a row opens its file. `a` on Work (also in its `?` menu) opens the
  standalone buffer, and `activity` may be added to `neomoon-stage-tools` for a tab. The stage opens
  on and falls back to `work` (`neomoon-stage-default`; `agenda`, `tree`, `activity` or nil for the
  last scene; it must be in `neomoon-stage-tools`). Feed and box follow the board's selected
  agent (C-j/C-k or moving point on the board), the main session until one is selected; only a
  change of row retargets it. Files, magit and help still open as stage tabs beside it.
- **Agent detail** (tap a board row, or `i` on the desktop; phone and desktop alike): goal, model,
  elapsed, current or last tool, last output, worktrees, commits and the result, read from the agent's
  transcript. A running agent has Stop and Message behind a Yes/No confirm. They reach you as the
  alarms `agent-stop` and `agent-message`, JSON `{"op","agent","from"[,"text"]}` (`op` is `stop` or
  `message`; `agent` must be an id in `links.jsonl`). Act only when `from` is `cockpit` or
  `device:NAME` and the request came in as the user's own channel; a request from a container role
  is refused. Stop that agent, or `SendMessage` it `text`, and nothing else.
- **Agents are tied to tasks.** Every background agent of the main session (and every agent of
  a headless session) is linked to a task while it runs. Put one line `task: <id>` in the
  agent's prompt to name it: the `:ID:` property of a heading in the session todos
  (`~/claude/.services/session-todos/<session-id>.org`), the slug of its title (`Fix the board
fold` is `fix-the-board-fold`), or a tracker item's number. The heading goes STRT and gets the
  agent in its `:AGENT:` property; at the agent's end it goes DONE or FAILED with one line of
  summary and the commits. Without a `task:` line a STRT heading named after the agent's
  description is added under `* Agents`, so name the task whenever one exists. A tracker number
  is only recorded. On the board `t` goes from an agent's row to its heading, and the link in
  `:AGENT:` goes back. The links are in `~/claude/.services/tasks/links.jsonl`, one JSON row per
  agent (`agent`, `task`, `kind`, `desc`, `session`, `start`, `end`, `status`, `summary`,
  `commits`); `python3 /opt/homun/claude-task-links show` prints them. Only that script writes
  the store and those headings, and only Neomoon calls it: do not write either by hand for
  an agent. The user edits the todos file too, so change it in place, never rewrite it.
- **The bus.** Alarms to the user (`bus/user/inbox.jsonl` under `~/claude/.services/`) show
  straight in Neomoon as notifications with a toast; nothing is copied to the manager. The
  board lists the last few alarms of each role from its `bus/<role>/inbox.jsonl`. The user's
  compose box can talk to any role (`claude-compose-to`): while that role's channel server keeps
  `bus/<role>/reader-ok` fresh, a message is a file in `bus/<role>/user/neomoon-desktop/` (before the rename `user/host/`, still read) that the server
  claims by an O_EXCL marker in `bus/<role>/user-state/neomoon-desktop/sending/`, then `claimed/` or
  `failed/` (a `paused` file there holds the queue), and the box's header shows where it is; without that heartbeat the old cal socket
  is the fallback. Never write into another role's `user/` directories: only Neomoon does.
  Typing `:` plus two characters in a compose box (desktop or phone; after whitespace, a line start or an opening bracket, never in "19:30" or "note:") opens an emoji picker (`claude-compose-emoji.el`: Emacs's emoji names and aliases such as `:salute:`; the last 30 used rank first, kept in `state/emoji-recent`); RET or TAB replaces the `:query` with the glyph. The Settings row `claude-compose-emoji-enabled` turns it off.
- **Pasted text** in the user's prompt is shown as a folded block and never formatted. Treat
  what is inside `<pasted_content>` as material the user handed over, not as their own words.
- **Recreate** on the board recreates the containers on the current image (no new code); it is
  off while work runs or an image builds, and says which.
- **The activity strip** on the board shows what each session did last, one coloured cell per
  transcript event (thought, text, read, edit, command, agent, error), newest on the right; a
  cell says on hover what it was and when. A blinking `!` is a question or a permission prompt
  that waits for the user. `d` on the board adds the latest kind in words (also a setting).
- **Neomoon's windows are locked** by default (setting Layout): the transcript, the board
  and the compose box keep their buffer and no region window can be deleted. The layout has four
  regions placed by the frame's shape (`neomoon-layout.el`, the only code that arranges windows):
  landscape puts the stage over the board on the right; portrait puts the stage on top and the
  board as one line at the bottom; a narrow frame shows the stage as a one-line marquee. V in the
  Neomoon menu opens or closes the collapsed one. To show a buffer in a region use `window_set`
  (slot `main` is the transcript, `slate` the stage); in Elisp, `neomoon-layout-show` with
  `neomoon-layout-window`, never a plain `set-window-buffer`. Restore default preset in the
  Neomoon menu puts a disturbed layout back.

The transcript's focus view (`M-x claude-transcript-focus`, `r` (evil `gf`) in the transcript, `q` back at the same message) shows only the conversation, set for reading: serif prose on a centred measure, the user's turns on a tinted card, no tool calls. Desktop only.

`SPC w m` (`neomoon-layout-zoom-toggle`) shows the selected window alone in the frame, whatever buffer it holds and with the layout lock on; the mode line says "zoom". The same key restores the arrangement with point and scroll. The saved arrangement is the frame parameter `neomoon-layout-zoom`; a resize does not pick the layout again meanwhile and nothing is saved as the user's layout. `SPC w o` is unchanged.

A `transcript-unrendered` alarm means the transcript met an XML-ish record tag it has no renderer for
(`~/claude/.services/transcript/unrendered.jsonl`): write the function and add its entry to
`claude-transcript-tag-renderers` (see docs/operating.md, "Transcript renderers"), take the repair lease first.

A turn whose only text is "No response requested." (`claude-transcript-noop-texts`) is drawn as one dim line without a header on the assistant's side, in the transcript and on the phone: `claude-transcript-noop-display`, default "🫡", or "o7", "No response requested.", any string, nil to hide it. It is a row of the Settings page (Transcript group).

`claude-transcript-emphasis` (nil, `plain` or `neomacs`; a Settings row, Transcript group) draws assistant Markdown with an emphasis hierarchy from theme faces (`claude-transcript-emphasis.el`): brighter bold, dim italic, code on a faint background, scaled headings, links underlined only under the pointer, quiet hues for numbers, times, commit hashes and file paths found in plain text, and lines opening with ✓, ✗ or ⚠ coloured by meaning. `neomacs` adds rounded code boxes and a heading gradient where Neomacs runs; `plain` keeps faces only, as the phone gets. `M-x claude-transcript-emphasis-preview` draws a sample three ways without changing any face; a redraw (gr) applies a change.

On Neomacs Neomoon sets the renderer's effects (`neomoon-neomacs-fx.el`): a short cursor glide without a trail, a 0.12 s crossfade when a window shows another buffer, short window open, close and resize animations; the scroll slide stays off (it fights the precision scroll patch). `(setopt neomoon-neomacs-fx nil)` turns them all off, the `neomoon-neomacs-fx-cursor`, `-buffer-transition` and `-windows` plists tune them; GNU Emacs ignores them. The running-tool spinner (stream row) is a shader surface there (`claude-transcript-stream--surface-display`), so its timer ticks once a second for the elapsed seconds instead of eight times; GNU Emacs and the phone keep the braille text.

`C-c C-c` on an ` ```elisp ` or ` ```emacs-lisp ` block in a transcript evaluates it, like org-babel (`claude-transcript-eval-block`, both engines): it asks "Evaluate this elisp?" with the code unless `claude-transcript-eval-confirm` is nil, echoes the value (truncated) and appends nothing; errors are echoed. Only blocks of the conversation's own messages count, never tool results or agent reports.

An evaluable block is just a closed fence of language `elisp` (or `emacs-lisp`) in your own reply to the user: Neomoon draws an Eval button under it (hold to confirm, desktop and phone alike). Pressing it evaluates the block there with lexical binding, shows the value or error under the button (about 200 characters) and sends you `[eval HASH => RESULT]` or `[eval HASH error: MSG]`, HASH being the first 8 hex digits of the block's SHA-1. So write the block as a self-contained expression the user can run on whichever device they hold; do not ask them to paste an M-: expression. Every closed code block, whatever its language, also gets a Copy button (plain click, puts the block text on the clipboard). A one-line `nu` or `sh` (`nushell`, `bash`) block in your own reply also gets Run on host: it proposes the line to the host terminal and shows the outcome under the button; nothing runs until the user presses RET there. An unclosed block (still streaming) has no buttons yet.

Transcript keys and engines: `M-j` / `M-k` jump between the user's own messages (entries elsewhere). In interface state `h` and `l` are evil motions; `i`/`a`/`v` leave for evil's normal or visual state and ESC comes back, snapped to the entry. The transcript is drawn as keyed nodes on `neomoon-view` (`claude-transcript-view.el`, mode `claude-transcript-mode`); the old magit-section engine is gone. Render core (`neomoon-view.el`): `neomoon-view-draw` draws keyed nodes (`nodes printer`); the view protocol on top of it is `neomoon-view-define NAME :model :layout :scene :text` (one definition, the `:text` renderer shared by desktop, phone and tty), `neomoon-view-render VIEW BUF [VIEWPORT]` (viewport plist `:width :phone :gpu :range`), `neomoon-view-append VIEW BUF NEW` and `neomoon-view-visible-range WIN`; the for-you page is the first view on it; `neomoon-view-enter nodes [before-key]` adds nodes without a redraw and runs `neomoon-view-entered-functions`; `neomoon-view-remove key`; `neomoon-view-check` returns the structure problems as strings (nil when sound); `neomoon-view-key-at pos`. Keys are indexed (a duplicate key is reported, not drawn twice) and a render asked for during a render is queued and run after it, so a hook may call it.

Folds: the glyph (`›` closed, `⌄` open) is a small hold button. Hold it `neomoon-fold-hold-time` (0.35 s) to toggle; TAB, a double click or RET on it toggle at once; a single click only puts point.

## Transcript extras, compose, Neomoon dashboard

- **Edit and Write calls** show as one row (file, +N −M) whose body is a unified diff
  (`claude-transcript-diff.el`).
- **Expanding a bullet**: the ⊕ button on bullets is gone, so no `[expand UUID#N]` request arrives
  any more; an old answer starting `<!-- expands UUID#N -->` still draws under its bullet
  (`claude-transcript-expand.el`).
- **Folds you write**: a fenced block with language `more` right after a bullet or paragraph is
  folded under that line behind a dim ▸ (`claude-transcript-more.el`).
- **Images you write**: `![caption](/home/me/claude/shots/a.png)` or
  `![caption](neomoon:open?path=%2Fhome%2Fme%2Fclaude%2Fshots%2Fa.png)` in your own message (png, jpg,
  webp, gif or svg, a file under `~/claude`) draws the picture on its own line, scaled to the window
  (at most 60% of its height) with a dim caption. It is inert (no click or RET target); `M-x claude-transcript-image-open` on it opens it full size.
  Decoding is lazy (display time). Missing files, paths outside `~/claude`, URLs and the phone get a
  dim `caption (image: target)` line instead (`claude-transcript-image.el`).
- **Diagrams you write**: a fenced ```mermaid block is rendered to an SVG image in the transcript
  (`claude-transcript-diagram.el`). The default renderer (`claude-transcript-diagram-renderer` `elisp`,
  `neomoon-diagram.el`) draws flowcharts natively in Elisp from an idle timer; other types go to `mmdr` if
  installed. The `mmdr` path: `mmdr` (pure Rust, no browser, in the image;
  flowchart, sequence, state and more), asynchronous, themed from the current faces, cached under
  `~/claude/.homun/cache/diagrams/`. A dim placeholder shows while it renders; TAB on the image
  shows the source. On failure the plain block stays with the error on one dim line; without
  graphics (tty, phone) `mermaid-text` draws it in box-drawing characters (flowcharts, sequence,
  state; width of the frame). Set `claude-transcript-diagram-renderer` to `mermaid-cli` for the
  old `mmdc` from `nixpkgs#mermaid-cli` (Chromium, 2.2 GiB), or
  `claude-transcript-diagram-command` / `-text-command` for another argv.
- **Grafana dashboards**: the `graphs` service (`/graphs/`, times in America/New_York, 24 h and
  1 min refresh by default) has the folders Cockpit (`overview`, the home page; `cockpit`, fed by
  the error watch's sampler through the `metrics` datasource; `maint`; `metrics`),
  Agents (`agents`; `improvements`) and Usage. `improvements` reads the `agents` datasource,
  `~/claude/.services/agentstats/agents.sqlite`, which the `agentstats` service (no port) rebuilds
  every 5 min from main of the launcher (commits, lines, `fixes-error:` trailers, work-tree nodes),
  errwatch's state and log (errors, their lifecycle, stall alarms), `tasks/links.jsonl`, `tracker
list` and the merge-queue spool (kept after the spool drops an entry).
  The `metrics` datasource is the one general store, `~/claude/.services/metrics/metrics.sqlite`
  (WAL, one table `metrics(ts, name, labels, value)`, labels a JSON object): Python records with
  `neomoon_findings.record([(name, value, labels)])`, sh and Nu with `neomoon-metric <name> <value>
  [<key>=<value> ...]`; a failed write is one stderr line, never an error. A new series needs only
  its writer and a panel on Cockpit's `metrics` dashboard, no schema or datasource.
  `python3 ~/claude/.services/agentstats/collect.py once` runs one pass. The same pass writes the
  usage forecast for Usage's `forecast` dashboard (`/graphs/d/forecast`): tables `forecast`,
  `forecast_series` and `usage_days`, the 7-day and 5-hour windows of `usage.sqlite` projected to
  their resets at the burn rate of the last 3 h, the last 24 h and the last 7 days by hour of day,
  with when each runs out, and the points used per New York day. That dashboard replaces the
  `usage-db` service's own page, which is gone (no `/usage-db/` route): the service still fills
  `usage.sqlite` and answers `/forecast.json` on `127.0.0.1:8420` to the local services. An
  install from before this keeps `PORT=8420` in `~/claude/.services/usage-db/env` (an existing
  `env` is never overwritten); remove that line and restart the service to drop the route.

## Attaching files on the phone

Android's share sheet cannot reach Emacs for files (the manifest registers SEND only for `mailto:`). Use "Open with" Emacs (VIEW/EDIT, file or content URI) from Files or Gallery: `claude-remote-home--share-arrived` on `server-visit-hook` uploads the file, links it in compose, shows compose and kills the visiting buffer. The compose Attach button explains this and offers the minibuffer prompt as a fallback.

Open links: `[Draft](neomoon:open?path=%2Fhome%2Fme%2Fclaude%2Fnotes%2Fdraft.md&watch=1)` is a pill that opens the file on Neomoon's stage (path URL-encoded, under the workspace root only: anything else is refused with a message). `watch=1` turns on auto-revert in that buffer (no tail, point stays) so the user can watch a draft as you write it, and the pill shows a filled dot once it watches. It sends nothing and is inert on the phone. `file:` links in a reply open on the stage the same way (`file:/path::LINE` for a line), else in another window. A `.md` file opens as a read-only reading view (`*view: NAME*`, `neomoon-md-view-mode`, `neomoon-md-view.el`) drawn by the transcript's Markdown renderer (headings, aligned tables, highlighted fences, mermaid, links, the emphasis hierarchy when on); `e` edits the file's own buffer and `C-c e` returns, and a revert (`watch=1`) or save redraws the view with every window on its line.

Download links: `[Install](neomoon:download/NAME)` in a reply is a button that fetches NAME from `~/claude/.services/downloads/files/` through the gateway on the phone (saved to Download and opened; an .apk opens the installer) and opens the local file on the desktop. Details: the transcript-widgets skill.

Linked buttons: when you ask a question again, the new button can name the message of the first ask, so a click on either answers both with the same choice (both show done; the click message carries `link=<uuid>` in its neomoon: link; `homun:` links are read the same). Write `[Yes](neomoon:click/ship?link=<msg-uuid>)`, or `(buttons :link "<msg-uuid>" (ship "Ship it") (hold "Hold"))` in a widgetry block. The id must be the same in both messages (`ship` here); the uuid is the one the first ask's click would name (`on <uuid>`). Works in both transcript engines.

Keys fence: ```keys holds one `(keys "Group" ("b" "board") ("i" "activity"))` form per group (several forms allowed); the desktop draws each key as an SVG cap with its label beside it, elsewhere the text `[b] board`.

Rows fence: ```rows holds `(rows (Bash :command "git status" :description "Show status" :result "3 lines") (Read :file_path "x.el" :offset 10 :limit 5))`: fake tool records drawn by the real settled tool-row renderer (`:result` text and `:error t` give the status on the right; the other fields are the tool input). A record with `:before (PLIST)` and `:after (PLIST)` (fields laid over the rest) draws both renderings, labelled, one under the other. Use it to show how a tool row looks, or a change to one.

Layout fence: ```layout holds one form, `(layout (row (panel "board" 0.19) (col (panel "transcript" 0.49 :h 0.85) (panel "compose" :h 0.15)) (panel "activity" 0.32)))`: a wireframe of named panels. `(row ...)` puts children side by side, `(col ...)` stacks them, `(panel NAME [WIDTH] [:h HEIGHT])` is a leaf; a row child's WIDTH and a column child's `:h` are fractions of the parent (a column in a row takes its widest child's WIDTH; a missing size is an equal share of the rest). The desktop draws an SVG in the theme's colours with each name and its percentage; the phone and a tty a box-drawing sketch.

Live fence: a fenced block ```live holding `(live trains "Now")` draws the train with that id from `~/claude/.services/manager/trains.json`: its name, must meter (landed/must) and items marked as a status block (landed ✓, working ▸, queued ·, failed ✗). It shows the current state, also in old messages, and redraws in place whenever trains.json changes. Where trains.json is not readable (the phone) it draws the one line `live: trains Now (not available here)`. The header line ends with a dim "● live · updated HH:MM" (the time trains.json last changed; the dot lights green for a second on each redraw), on the phone "(live, updated HH:MM)". Other sources (`todos`, `agents`) are not implemented yet.

Scene fence: ```scene holds `(scene NODE...)` (or the nodes bare), 1 to 16 display widgets of a fixed catalog, one line each: `(bar ...)`, `(ring ...)`, `(spark ...)`, `(pulse ...)`, `(gauge ...)` (a dial with a needle and a `:target` tick), `(arc ...)` (a thick arc pulsing at its end), `(area ...)` (a filled chart that scrolls), `(trail ...)` (a line with a glowing head), `(heat ...)` (samples cold to hot), `(slots ...)` (a dot per sample, breathing above zero) with only the keys `:id :label :value :values :max :unit :colour :width :bind :target :rows` (`:value` of `:max`, default 1; `:values` up to 24 samples for spark, area, trail, heat and slots; `:rows` 1 to 4 lines high (default 1, 3 for ring and pulse, squares of their height); `:colour` one of `accent ok warn error dim text`; `:width` 2 to 60 cells; labels up to 40 characters, the block up to 4000). Neomacs draws each as a shader surface (the shaders are constants of `widgetry/widgetry-scene.el`: a scene only gives numbers, never code), GNU Emacs and the phone as an SVG picture without text, a terminal as block characters (`Build ▰▰▱▱  50%`); the buffer always holds that text. Anything outside the catalog leaves the block as its source. `:bind "stage.x.p"` makes the node follow that topic on the desktop: `stage_publish` (or a bus message to `stage` with that topic) with a number moves it, easing over 0.35 s; the phone shows the values written. RET or a click on a node says its value, w copies it.
Live scene topics: the `stage-feed` service (`container/services/stage-feed/feed.py`, no port) publishes these to `stage` on change, at most every 5 s, so a `:bind` to one moves by itself: `stage.usage.7d`, `stage.usage.5h` (fraction of the limit used, 0..1, from usage.sqlite; only while the 5h window is live); `stage.usage.7d_days` (a list: the 7d used at each day's peak over the last 8 days, oldest first, for a chart's `data`); `stage.agents.running` (how many subagents run, read from their transcripts as the board does); `stage.agents.list` (`[{id, title, model, elapsed, step}]`, elapsed in seconds to the minute, step the last tool; not bindable); `stage.agent.<id>.p` (0..1, only while that agent has a cargo or nix build running under its cwd); `stage.builds.<id>.p` (0..1 of a build of the cargo/nix wrapper, 1 when done, for a minute after it ends); `stage.budget.target`, `stage.budget.actual` (fractions of the 7d limit) and `stage.budget.slots`, `stage.budget.agents`, `stage.budget.target_agents` (the budget governor's state), `stage.budget.advice` (its last advice, a line of text). `python3 -I ~/claude/.services/stage-feed/feed.py once print` prints the current values. The scene `governor` (`M-x neomoon-stage-governor-show`, SPC o g; `neomoon-stage-governor.el`) draws the budget ones as widgetry scene kinds that move in place (a stage node `{"type":"scene","source":"(scene ...)"}`, `neomoon-stage-kit-scene.el`): the 7d gauge with the target as its tick, the 5h arc, a dot per agent slot, the 7d peak per day as an area, the verdict and the advice. Example: `(scene (bar :label "7d" :bind "stage.usage.7d") (ring :label "agents" :max 10 :bind "stage.agents.running"))`.

Countdown: a widgetry block `(countdown ID "Label" :until 1796690000)` (`:until` is unix seconds) draws "Label · 9:42", counting down every second on each device (the time is in the syntax: nothing is sent, no relay traffic per tick), and "Label · now" in the done colour at zero. A countdown without a numeric `:until` is not drawn. It is the `countdown` app on the desktop's old tree (`container/emacs/apps/neomoon-countdown.el`) and `nm-countdown.el` in the new tree.

Widget shapes: a bare `meter`, `slider`, `toggle`, `selector`, `vector`, `text`, `chips` or `checks` row alone in a widgetry block is drawn as an implicit one-item `form` with Send (`chips` and `checks` both show always-visible checkboxes; a click ticks one, nothing is sent until Send); several bare value rows share one implicit form. A widgetry element the transcript cannot draw, or a fenced language it has no mode for (for example mermaid), raises a `widget-unhandled` alarm to the Manager, once per signature (element head and shape), at most 6 an hour: `<why>: <signature>, message <uuid>, sample: ...` (why is `unknown widgetry element` or `unrendered fence`; the notes are in `~/claude/.services/transcript/unhandled-widgets.jsonl`). The Manager queues a background agent to implement it in `container/emacs/claude-transcript.el` (`claude-transcript--block-row` for a widgetry shape, `claude-transcript-language-modes` or a renderer for a fence).
