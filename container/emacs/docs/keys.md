# Keys

You only need to remember two keys to use Neomoon:

- `C-c c` opens a menu of every Neomoon command.
- `?` in any view lists that view's keys.

Everything else is on a button too, so you can click your way around and pick up the keys as you go.

## Reading the notation

Emacs writes keys a little differently:

| Written | Means                                                           |
| ------- | --------------------------------------------------------------- |
| `C-c`   | hold Control, press `c`                                         |
| `M-p`   | hold Alt (Emacs calls it Meta), press `p`                       |
| `C-c c` | `C-c`, let go, then `c`                                         |
| `RET`   | Enter                                                           |
| `TAB`   | Tab                                                             |
| `SPC`   | Space                                                           |
| `gt`    | `g`, then `t` (vim-style keys, in the transcript's normal mode) |

## Everywhere

| Key         | Does                                                       |
| ----------- | ---------------------------------------------------------- |
| `C-c c`     | the Neomoon menu                                           |
| `?`         | this view's keys                                           |
| `gt` / `gT` | next / previous session                                    |
| `q`         | close the view                                             |
| `g`         | refresh                                                    |
| `SPC`       | the leader menu (plain configuration, vim-style keys only) |

## Transcript

| Key         | Does                          |
| ----------- | ----------------------------- |
| `RET`       | open what's at point          |
| `TAB`       | fold or unfold at point       |
| `]]` / `[[` | next / previous turn of yours |
| `y`         | copy the entry or block       |
| `s`         | search                        |
| `/`         | search past sessions          |
| `f`         | toggle follow                 |
| `R`         | rewind to here                |
| `gS`        | view the raw source           |

## Compose

| Key           | Does                     |
| ------------- | ------------------------ |
| `C-c C-c`     | send                     |
| `C-c C-k`     | close, keeping the draft |
| `M-p` / `M-n` | previous / next message  |
| `C-c C-r`     | retry a failed send      |
| `C-c C-d`     | drop a failed send       |

## Board

| Key   | Does           |
| ----- | -------------- |
| `RET` | open           |
| `i`   | detail         |
| `a`   | live activity  |
| `x`   | stop the agent |
| `w`   | the Work page  |

## Stage

| Key       | Does                               |
| --------- | ---------------------------------- |
| `k`       | close the scene                    |
| `p`       | pin or unpin it                    |
| `[` / `]` | back / forward through its history |
| `RET`     | open the item's detail             |
| `d`       | mark the item done                 |

Approvals have no keys at all, on purpose. Allow and Deny are buttons only, so a stray keypress can't approve anything.

## The Neomoon menu

`C-c c` groups its commands. A few worth knowing:

| Key | Does                                   |
| --- | -------------------------------------- |
| `c` | compose to the current session         |
| `z` | focus: just the transcript and compose |
| `i` | activity: what the agent is looking at |
| `n` | the newest question                    |
| `D` | doctor                                 |
| `P` | pair a phone                           |
| `I` | sign in                                |
