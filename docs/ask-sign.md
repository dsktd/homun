# The host signer (`neom sign`)

The desktop's way to allow a permission request. It is step 4 of the allow verifier
(`design/ask/ALLOW-PLAN-2026-12-05.md`): askd (the session daemon's `ask serve`) makes an ask for each
permission request and is the only verifier; `neom sign` shows that ask on the host and writes
the answer.

Source: `core/neomoon-sign/` (Rust: `smithay-client-toolkit` for the layer-shell surface,
`fontdue` for the text, and the session daemon's crate for the ask store). It is host code and is **not
installed** by landing: it reaches the host only with the user's switch. The image does not
carry it. What runs it and askd, and how the hook reaches askd, is "Running it" below.

## In short

`neom sign` (the binary `neomoon-sign`) runs on the host, as the user. `neom sign` or `neom sign
watch` shows each open ask of askd in a popup, one at a time, oldest first; `neom sign <ask-id>`
shows one. The popup is a layer-shell surface on the overlay layer (niri, sway and other
compositors with `zwlr_layer_shell_v1`), answered with the pointer only:

- **Hold to allow**: press the left button on it and keep it there for 1.5 s. Letting go or
  leaving the button starts over.
- **Deny**: one click. The agent is told the user denied it.
- **Later**: closes the popup with no verdict, so the terminal prompt stays; this run of `neom
sign` does not show that ask again.

Nothing counts in the first 1.2 s after the popup appears. It closes by itself when the ask
expires (10 minutes) or is answered elsewhere. An allow is the verdict
`~/.local/state/neomoon/ask/verdicts/<id>.json` with device `desktop`, written through
`ask::Store::answer`; the permission hook takes an allow only from there.

There is no way to answer from the command line, the environment or a file, and there is not
meant to be one: do not add it.

## What is shown

Every string of an ask is written by the agent that asks, so the popup shows it as data:

- The tool, then the display askd made: the command, path or url, and under the line `-- other
input --` every other field of the tool's input. The verdict pins the hash of the whole input,
  so all of it is on screen.
- Line numbers at the left; a row that continues a long line is marked `+`.
- Only a newline, a space and printable ASCII are drawn as they are. Control characters and
  every character outside ASCII are spelled out as `<U+XXXX>`: among them are the invisible and
  bidirectional ones, combining marks, odd whitespace and letters that look like ASCII letters.
  A run of 16 spaces or more is shown as `<N spaces>`. A line above the text says how many
  spots were spelled out.
- "asked by, in its own words": the origin the request claimed. It is not checked.

An ask that is not shown whole has no Allow button: the display was cut by askd (above 4000
bytes), it has more rows than the popup (26 rows of 92 characters), or the tool name is not a
short plain name. Such an ask can be denied, or left to the terminal prompt with Later.

## Threat model

The rule: a container must never be able to produce an allow. What each part does for it, and
the test that holds it (`cargo test` in `core/neomoon-sign`, the tests named `threat_*`, and the
ask tests of the session daemon's crate):

| Attack from a container                                       | Defence                                                                                        |
| ------------------------------------------------------------- | ---------------------------------------------------------------------------------------------- |
| Ask askd's socket to answer                                   | The socket has no answer verb (`askd::test_the_socket_cannot_write_a_verdict`)                 |
| Write a verdict                                               | The state is a read-only mount; the hook takes an allow only from that mount, at its own path  |
| Run the signer in the container                               | It refuses in a container, and an unwritable state gives no verdict                            |
| Get a host shell to run it with an answer (the host terminal) | No argument carries a choice (`threat_no_command_line_answers`)                                |
| Hide the harm: invisible or reordering characters, padding    | Spelled out (`text`, `threat_hidden_text_in_an_ask_is_spelled_out`)                            |
| Hide the harm in a field that is not shown, or below the fold | The whole input is shown; an ask not shown whole cannot be allowed                             |
| Change the ask after it is shown                              | The answer carries the hash of what was shown; the store refuses another                       |
| Replay an answer, or answer late                              | Single-use nonce, expiry (`ask::test_a_replayed_nonce_is_refused`, `threat_a_stale_popup_...`) |
| A click that was already on its way lands on Allow            | 1.2 s arming delay, a 1.5 s hold on the signer's own clock, Allow apart from the other buttons |
| Hold Allow with a virtual pointer, as a Wayland client        | The containers' socket is filtered; the signer refuses when it is not (`guard`, see below)     |

### Input made by a client of the compositor

The popup cannot tell a real pointer from one made by another client of the same compositor.
A program that holds the compositor's own Wayland socket may use the virtual pointer or virtual
keyboard protocols (`zwlr_virtual_pointer_v1`, `zwp_virtual_keyboard_v1`) to move a pointer onto
Allow and hold it, and a screen copy protocol to read the popup (done on a headless sway while
this was written: a 40-line virtual pointer client got an allow). The editor's container draws
on the desktop, and any agent can drive that Emacs.

This is closed by the containers' filtered Wayland socket
([`docs/operating.md`](operating.md), "The containers' Wayland socket"): they connect through a
security context (`wp_security_context_v1`), and the compositor hides those protocols from them.
The signer does not take that on trust. At its start, before every popup and once more before it
writes an allow, it checks (`guard` in the crate) and refuses to answer when:

- `wayland_unfiltered` is set in the host config (`NEOMOON_CONFIG`, else
  `~/.config/claude/config.json`), or that file cannot be read as a JSON object;
- the containers' socket (`$XDG_RUNTIME_DIR/claude-wayland.d/wayland-0`) is the compositor's own
  socket (the same file), or offers one of the globals the doctor row `neomoon.wayland` fails on
  (virtual pointer, virtual keyboard, the two screen copy managers, input method, the security
  context manager, the layer shell and the session lock manager: with the last two a client
  draws over the popup), or answers with something that cannot be checked.

No socket there, or one nobody listens on, is fine: the containers then have no display. A
refusal at the start is exit code 4 with the reason on stderr; `watch` that meets one later shows
nothing and checks again every 5 s. The terminal prompt stays in either case.

What the check does not see:

- A client that connected before the socket was filtered keeps what it had: recreate the
  containers after the filter comes up (as the upgrade steps say).
- A compositor socket handed to a container some other way (a mount the user added).
- Programs on the host itself. As in the plan, a compromised host or user account is out of
  scope.

The Ed25519 device signature that comes with the phone does not replace this for the desktop:
whatever confirms on the desktop is confirmed by input on that compositor.

## Running it: the units and the mounts

Two user units on the host, both from the package of the signer (`neomoon-sign`, which also has
`neomoon-askd`: askd under a name of its own, the same code as the session daemon's `ask serve`):

| Unit                   | Runs                                                 | When                                 |
| ---------------------- | ---------------------------------------------------- | ------------------------------------ |
| `neomoon-ask.service`  | `neomoon-askd $XDG_RUNTIME_DIR/neomoon-ask/ask.sock` | always (`default.target`), restarted |
| `neomoon-sign.service` | `neomoon-sign watch`                                 | in the graphical session             |

It is off by default. `programs.neomoon.allow = true` in the home-manager module installs both
(with `units`) and sets the host config key `allow`; on a host without the module `neom host
systemd add allow` writes them from `systemd/` (`del allow`, `show allow`), and `"allow": true`
goes into the host config by hand. Both set `NEOMOON_ASK_STATE` to `~/.local/state/neomoon/ask`. The signer
is started again after a crash but not after exit 2, 3 or 4: a signer that refused because a
container could make input on the desktop stays down (`systemctl --user status neomoon-sign`
says why; `systemctl --user restart neomoon-sign` once the Wayland socket is filtered).

The launcher gives the container whose permission hook asks, the primary role's (the
manager's), two read-only mounts (`ask-mounts` in `run.nu`, the same in the daemon's plan):

| In the container   | On the host                    | What                                        |
| ------------------ | ------------------------------ | ------------------------------------------- |
| `/run/neomoon`     | `$XDG_RUNTIME_DIR/neomoon-ask` | the directory of askd's socket, `ask.sock`  |
| `/run/neomoon/ask` | `~/.local/state/neomoon/ask`   | askd's state: asks, verdicts, the audit log |

- The socket's directory is mounted, not the socket: askd makes a new socket file at each
  start, and a mounted file would keep pointing at the old one. Nothing else may be put in that
  directory on the host.
- Both are read-only. A socket takes connections through a read-only mount, so the hook can
  ask; it cannot replace the socket or write a verdict. The hook takes an allow only from
  `/run/neomoon/ask` itself, asked for at `/run/neomoon/ask.sock`, and only while that directory
  is a read-only mount in the hook's own mount table (`/proc/self/mountinfo`), reached through
  no symlink, and a write there fails (`access(2)`). That a write fails is not enough alone: a
  process in a container can make a directory of its own fail it and link to it. A path moved
  by `NEOMOON_ASK_SOCK` or `NEOMOON_ASK_DIR` (for tests) gives a deny at most. So a mount that
  makes `/run/neomoon/ask` writable turns every allow off, silently: that is what the doctor row
  fails on.
- The launcher makes both host directories, so the mounts are there before askd ever ran, and
  a later start of askd needs no recreate.
- Other containers (the editor's, a side role's) get neither.

Everything fails closed, to the terminal prompt: no askd (the hook gets no ask and waits as
before, for a deny from Emacs), no signer (the ask expires unanswered), a container made
before the mounts, a stale mount.

The doctor row `neomoon.allow` ("Allow verifier") asks from where the hook runs
(`container/neomoon-ask-probe`, in the manager's container; it requests an ask that does not
exist, so nothing pops up) and makes the hook's own checks of the verdict directory: `ok` when
askd answers and the hook takes its verdicts, `fail` when the verdicts can be written from the
container or their directory is not the launcher's read-only mount at its own path (a symlink,
a directory that only refuses writes), `warn` when askd does not answer or the
container predates the mounts (`neom container restart`). Without the host config key `allow`
those two are no fault: the row reads `off`, as `unknown`. A role other than the primary has no
row.

## Configuration

- `NEOMOON_ASK_STATE`, else `$XDG_STATE_HOME/neomoon/ask`, else `~/.local/state/neomoon/ask`:
  askd's state, the same as askd reads.
- `NEOMOON_SIGN_FONT`: a monospace TrueType or OpenType font file. Default: the DejaVu Sans Mono
  the flake's package was built with; a build outside Nix asks fontconfig (`fc-match monospace`).

Exit codes: 2 for a bad command line, 3 in a container, 4 when a container could make input on
the desktop (above), 1 for anything else (no font, no
compositor for `neom sign <ask-id>`). `watch` keeps running without a compositor and tries
again every 5 s; the terminal prompt stays meanwhile.

## Limits

- At most 8 asks are open at once, for all askers together (they reach askd as one user through
  one socket, so it cannot tell them apart). askd refuses one more, and that request waits at
  the terminal prompt like any request without an ask.
- askd keeps an ask, its verdict and its burned nonce for 70 minutes after the ask was made
  (the longest life of an ask, 10 minutes, and an hour), then removes them at the next request.
  `audit.jsonl` is rotated at 4 MiB to `audit.jsonl.1`; the one before that is dropped.
- Pointer only: no key allows or denies.
- The Emacs cards say where an allow can happen, by the request's role: "allow in the terminal"
  for a terminal role; for a headless one, whose broker turns every allow into a deny, "allowing
  needs the terminal: neom role mode <role> terminal"; and "allow in the host popup (neom sign)"
  for a request that carries an `ask` id.
- One popup at a time, on the output the compositor picks for a layer surface without one.
- The hook waits `APPROVE_TIMEOUT` (60 s by default) for a verdict and tells askd so (`ttl` of
  `create`): its ask expires at that moment, the popup closes with it and askd refuses an answer
  that comes later. So there is a minute to read and hold, not ten; an ask made by something
  else that names no `ttl` lives 10 minutes. After that the terminal prompt is the one that
  counts.
