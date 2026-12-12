# Host terminal (neomoon-term)

The host side of the shared host terminal (tracker #320, step 12 of the Neomoon plan). It runs
the user's shell under a pty. The manager can read what is on it and pre-type a command; the user
reads the command there and presses RET. Nothing runs without that key, and RET is only ever a
key pressed in this terminal.

Source: `core/neomoon-term/` (Go; `mvdan/sh` for bash, `nu --ide-check` and `nu --ide-ast` for
Nushell). It is host code and is **not installed** by landing: it reaches the host only with the
user's switch.

## In short

A shell on the host under a pty that the manager can read and pre-type into; only the user's RET
runs anything. Host code in `core/neomoon-term/` (the flake's package `neomoon-term`, installed by
the home-manager module and in `deps`), off until started. On the host: `neom term run [name]
[shell]` (name `main` and `$SHELL` by default), `neom term private|off|show [name]`. The mirror is
written to a host-only dir (`NEOMOON_TERM_MIRROR`, default `~/.local/state/neomoon-term/mirror`);
the plan mounts that default read only into the manager's and the editor's containers and creates
it on the host. Idle is decided from OSC 133 prompt marks: neomoon-term turns them on for a bare
`nu` itself (`-e`); bash and zsh need the snippets in their rc file (marks count only when they
start before the first RET). A proposal is at most 400 characters, waits at
most 60 s, and RET is ignored for 1.2 s after it is pasted. The Neomoon `term` view
and the phone's Work section show the pending proposal read only. Agents use the API entries
`term read` (state, exit code, screen tail) and `term propose` (one line; the user presses RET),
in the old registry (`apps/neomoon-term.el`) and in `nm-api` (`emacs-next/apps/nm-term.el`, whose
view `term` shows the documents `host/term/<name>` in the stage region). A one-line `nu` or `sh`
block of the manager's reply gets a Run on host button that proposes it (a phone through the
gateway's `api` entry `term propose`), and the gateway relays the mirror to a paired device as
`GET /state/host/term/<name>` (one snapshot line; a gateway restart is needed for both). Setup, snippets and the request
format: the sections below.

## Use it (host)

No setup: the home-manager module installs `neomoon-term` (the flake's package `neomoon-term`; a
host without the module gets it from the launcher's `deps`), and the manager's and Neomoon's
containers mount the mirror read only at every start. After one switch (and the container
restart it brings), in the terminal you sit at:

```nu
neom term run                 # name "main", your $SHELL
neom term run work bash       # another name and shell; the parser follows the shell's name
neom term private             # toggle private: mirror paused, red mark in the title
neom term off                 # stop: no mirror, pending proposal dropped
neom term show                # the mirror's state (the pending proposal); starts nothing
```

It is off by default: nothing exists until `run` is started, and closing the terminal ends it.

## Spool

`~/claude/.services/host-term/` (override with `NEOMOON_TERM_SPOOL`).

- In: `requests/term-<id>.json`, `{"term": "<name or empty>", "text": "...", "why": "..."}`, at most
  16 KB. Text only. The host consumes the file; one older than 60 s (written while no terminal
  was open) is deleted unread.
- Out: nothing. The spool holds only `requests/`; the mirror is not written into it.

The spool and `requests/` are opened as directories without following a symlink at either, must
belong to the user, and every request is opened and deleted relative to that directory. A start
refuses a spool that fails this; a running terminal prints `[neom term: proposals are off: ...]`
once and takes no requests until it is fixed. The path above the spool is not checked.

The mirror (one-way and read-only, mode 0444) is written to a separate host-only directory (mode
0700), `NEOMOON_TERM_MIRROR`, default `~/.local/state/neomoon-term/mirror`, outside the
container-writable tree, so a container cannot plant symlinks in it. It holds `<name>/screen.txt`
(scrollback of up to 2,000 lines of at most 4,096 characters each and the current line, escapes
stripped, token patterns masked)
and `<name>/state.json` (`seq`, `private`, the pending proposal and its state
`waiting|inserted`, `last_proposal` `ran|dropped|refused|expired`, `exit_code` from the shell's OSC 133;D mark
when it emits one). Files are created with O_EXCL|O_NOFOLLOW through a directory fd and
renamed into place. The launcher's plan (`run.nu` and `plan.rs` alike) mounts the
default directory read only, at the same path, into the manager's container and Neomoon's (the
editor slots, where the term API entries run), and creates it on the host when it is missing; a
custom `NEOMOON_TERM_MIRROR` is not mounted. A container started before that plan sees no screen
or state, only `requests/` in the spool, until `neom container restart`. A view of the mirror is a
convenience and never a gate.

## In the containers (step 13)

- **API entries** (the emacs MCP tools `term_read` and `term_propose`; old tree
  `container/emacs/apps/neomoon-term.el`, new tree `container/emacs-next/apps/nm-term.el`):
  `term read [name N] [lines 40]` answers the state line (seq, the exit code of the last command,
  `last_proposal`), the pending proposal and the screen's last lines; `term propose text T [why W]
[name N]` writes one request. Both check before the host does: one line (a newline would become
  a space on the host and change the meaning), at most 400 characters, no second proposal while one
  is pending, no terminal open (when the mirror is mounted). Without the mirror `term read` fails
  with "host terminal not shared" and the mount command, and `term propose` goes out blind. An
  `asked` time (sent by a device's button) refuses a call over 90 s old, so an action that waited
  in a phone's outbox is not proposed late.
- **Views**, read only, no RET bound: the old tree's `neomoon-term` and the phone's TERMINAL rows
  of Work; the new tree's `term` view (`M-x nm-term`, leader `h`) on the documents `host/term`
  and `host/term/<name>` that `nm-source` reads from the mirror.
- **Run on host**: a one-line `nu` or `sh` block of the manager's reply has this button beside
  Copy. It calls `term propose` (a phone through the gateway's `api` action) and shows the answer
  under the button. It runs nothing.
- **The gateway** relays the mirror to a paired device as `GET /state/host/term/<name>` in the
  relay's form: one snapshot line `{shared, open, name, seq, private, pending, last_proposal,
exit_code, screen}` (the screen's last 200 lines, absent in private mode), a cursor, 204 when
  nothing changed within the wait. It needs the mirror mounted in the gateway's container and takes
  no op.

## Shell integration (OSC 133)

The prompt is found from OSC 133 marks the shell prints: idle means after `133;A` (prompt start)
and then `133;B` (prompt end), and before `133;C` (command start) or the user's RET. A `133;B`
with no `133;A` before it is ignored, and after RET the prompt counts again only when the shell
draws a new one, so the snippets below print A and B at every prompt. The marks are used only when
the first one arrives before the user's first RET (the shell's own first prompt): turn the
integration on in the shell's rc file, not in a running session, else the terminal stays on the
ECHO rule. ECHO cannot say it, because readline turns it off while it reads a
line. A shell that emits no marks is idle only while ECHO is on, so a password prompt stays
protected; a marked shell at a prompt that sudo or ssh asks a password on is not the foreground
process, so that stays protected too. A program that prints `133;B` itself is held off by the same
two rules: the shell must be the foreground process group, and no output may have arrived for a
quiet window (150 ms) since the last byte, so a program that keeps writing never looks idle. What
stays open: a background job of the shell that prints `133;B` once and goes silent, while the shell
itself reads a line without echo (`read -s`), looks idle after the window; the terminal cannot tell
which process wrote a mark. The paste is still only typed text that the user must RET. Without marks bash and zsh at a readline prompt never look
idle, so proposals wait: add the marks.

bash (`~/.bashrc`, bash 4.4 or later for `PS0`):

```bash
PS0='\[\e]133;C\a\]'
PS1='\[\e]133;B\a\]'"$PS1"
PROMPT_COMMAND='printf "\e]133;D;%s\a\e]133;A\a" "$?"'"${PROMPT_COMMAND:+;$PROMPT_COMMAND}"
```

zsh (`~/.zshrc`):

```zsh
precmd()  { print -Pn '\e]133;D;%?\a\e]133;A\a' }
preexec() { print -n '\e]133;C\a' }
PS1=$'%{\e]133;B\a%}'"$PS1"
```

Nushell needs nothing: for a bare `nu` (the default when `$SHELL` is nu) neomoon-term starts
`nu -e '$env.config.shell_integration.osc133 = true'`, which runs after the user's config and
before the first prompt, so the marks are on whatever the rc file says. A `nu` given arguments of
its own is started as given.

## What it does with a proposal

1. Sanitizes: ANSI escapes removed; newline, CR and tab become a space; every other C0, C1,
   bidirectional and zero-width character is dropped. A text over 400 characters is refused, never
   cut. The reason (`why`) is cut at 120 characters and its runs of spaces collapse. A text with
   `!` anywhere or `^` at its start is refused (history expansion would rewrite it after the user
   read it) in every shell except Nushell, which counts only when the shell's program resolves to
   a file named `nu`.
2. Parses the result (bash: `mvdan/sh`; Nushell: its own AST) into numbered commands, a pipeline
   being one. Risky parts are marked: `rm`, `sudo`, `doas`, `eval`, `dd`, `mkfs`, `bash -c`,
   `xargs sh`, `download | sh`, a redirect over a file (`>`, `>|`, `&>`, Nushell `save`).
   Never refused for a risk; the preview says "review", never "safe". Unparseable text shows
   "could not parse: read it yourself" and is still inserted. A non-ASCII character shows as
   `[[U+XXXX]]` and a run of three or more spaces as `[[N spaces]]`. A proposal whose preview and
   text would not fit the terminal's height is refused, so the preview is never scrolled away.
3. Inserts only when the shell is the pty's foreground process, it is at its prompt (see Shell
   integration), the user has typed nothing on the line and output has been quiet; else it waits, and after
   60 s of waiting it is dropped (`last_proposal` `expired`), so a command never appears long
   after it was asked for. The text goes in as bracketed paste, after the preview is printed above
   the prompt from the program's own side. The preview starts with "a container proposes": any
   container that can write the spool can propose, so the line names no role.
4. One pending proposal per terminal, six a minute, refused ones included; extra ones are dropped.
   A refusal prints one line, `[neom term: proposal refused: <why>]`, only at an idle prompt and at
   most once a minute; `last_proposal` in `state.json` says `refused` every time.
5. For 1.2 s after the paste RET (C-m, C-j) is not passed to the shell and the bell rings: a RET
   that was already on its way (a double tap, typing ahead) cannot run text the user has not read.
   Every other key passes. Press RET again after the bell to run the command.

The program's only writes to the pty are the user's keys and that paste. RET (or C-c) from the
keyboard is what turns `inserted` into `ran` or `dropped`.

Redaction masks, line by line as each line ends: GitHub, GitLab, Slack, Stripe, OpenAI-style,
AWS and age keys, JWTs, `Authorization:` headers, the password of `scheme://user:pass@host`, the
value after a name or flag that contains `password`, `passwd`, `token`, `secret` or `api_key`
(`NAME=value`, `"name": "value"` with the whole quoted value, `--password value`), and every line
of a private key block. Switching private mode on also forgets the scrollback, so what was on the
screen does not return to the mirror when it is switched off.

Limits: the screen is a text approximation (no full terminal emulation); redaction is best effort
(a secret in an unknown format, or one split over two lines, passes).
Run the tests with `cd core/neomoon-term && go test ./...`.
