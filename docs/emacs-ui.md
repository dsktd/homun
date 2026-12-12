# Emacs UI guidelines

Rules for every Emacs view Neomoon ships (`container/emacs/`) and for new ones. A reviewer can run
the check under each rule; a view that fails one is a bug.

1. **Still a buffer.** Text you can search, copy and navigate with normal motion; point means
   something. Widgets sit on top of text and do not replace it (the Magit model).
   Example: the transcript is a buffer of keyed nodes (`neomoon-view`); widgets are overlays on Markdown text.
   Check: `C-s` finds a word inside a widget's label, `M-w` copies it, and `M-x describe-mode` names a real mode.
2. **Keyboard first, mouse and touch as equals.** Every action has a key, the common ones a single
   key (g refresh, q quit, RET act at point, ? menu). Buttons call the same commands.
   Example: the board's stop is `x` and the Stop button runs `claude-board-stop`.
   Check: `C-h k` on each button's action text shows a key; mouse-click and key give the same result.
3. **Discoverable.** A `?` menu lists the keys and `describe-mode` is accurate. The views themselves show no key hints: header lines, mode lines, buttons and buffer text stay clear of key names. `neomoon-key-hints` (default nil) turns them on, and every hint goes through `neomoon-key-hint` (`claude.el`); tooltips (`help-echo`) may name keys.
   Example: `neomoon-menu-transcript`, `-board`, `-compose` (`container/emacs/neomoon-menu.el`).
   Check: press `?` in the view; every key of the mode map is listed, and its docstring matches; with the default, no header or mode line names a key (`tests/el/neomoon-key-hints-test.el`).
4. **Stable layout.** No window jumping, no focus stealing, point kept on refresh; append rather than re-render.
   Example: `claude-board--draw` restores point to the same task row.
   Check: put point on a row, refresh (`g`), point stays; run a refresh from another window and focus does not move.
5. **Fast and incremental.** No redraw over 16 ms, updates batched, never blocking on the network; a spinner while busy.
   Example: transcript streaming appends deltas (`claude-transcript-stream.el`), and a long transcript draws only the nodes within a screen of its windows, blank lines of the right height elsewhere (`claude-transcript-viewport.el`; isearch and copy first make every node real, so they still see all text).
   Check: `neom-emacs profile start` / `report` while the view updates: no redraw above 16 ms; `C-g` stays responsive during a fetch.
6. **Honest state.** Show live, stale and failed. No silent drops; errors appear where they happen, not only in `*Messages*`.
   Example: a failed send stays in the compose queue with retry and drop beside it.
   Check: cut the network or the daemon; the view says stale or failed in place within one refresh.
7. **Emacs furniture.** Header, mode and tab lines, faces, `:box`, display properties; SVG only where it pays. Inherit the theme; no hard-coded colours.
   Example: `claude-header` fills the mode line's state; faces inherit `shadow`, `highlight`, `success`.
   Check: `git grep -nE '"#[0-9a-fA-F]{6}"' container/emacs` shows only a documented fallback; load a light and a dark theme and read both.
8. **Composes.** Plain interactive commands, normal major and minor modes, friendly to evil, imenu, outline, embark and consult.
   Example: `claude-compose-mode` is a minor mode with evil bindings added under `with-eval-after-load 'evil`.
   Check: every action is a `commandp`; `M-x imenu` and `consult-outline` list sections; evil normal state works.
9. **Degrades gracefully.** Works in a tty, a narrow phone frame and 4K, with a text fallback for every graphic.
   Example: the board checks `display-graphic-p` before drawing graphics.
   Check: `neom editor tty` shows everything readable; resize to 40 columns and to 4K; no unreadable box drawing or missing image. `tests/tty/run-pages.sh` opens the board, transcript, compose, For you and Updates with fixture data in a 50x30 terminal frame, checks them for errors, GUI-only calls, face or font messages and rows that do not fit, and taps a button on each (a live run, not in the gate).
10. **One label per window, on its mode line.** In every region (transcript, board, compose, stage; the wide layout's transcript has none, the compose line below it carries the shared segments) and for every view shown in one, the line below the window names it and gives its state: the buffer name, then the buffer's `neomoon-label-state` (redraw time, stale badge, status, counts), then the shared `mode-line-misc-info` on the selected window only (`neomoon-layout-lock-mode-line`). A view writes its state there, through `claude-header` (which returns nil) or by setting `neomoon-label-state`. A header line is a row of controls that must stay in view and nothing else: no title, no state, no key hint; a view without such controls has no header line. The stage's views are the dock: a row of widgetry buttons (`*neomoon: dock*`) in a one-line window of its own above the stage (region `dock`, no mode line, portrait) or, in the wide layout, in the stage's tab line; where there is no room for it (the narrow marquee, the phone) the stage's mode line names the view and `g s` asks for another; a window never shows two rows. With `neomoon-view-picker` (default on, desktop) there are no tab lines: each region window but compose starts its header line with a view icon (`neomoon-picker.el`), its one control; a click on it or `SPC w e` lists every view and turns that window into the one picked (every layout window splits both ways, as a Blender area does: the split-off window is an area, with the same icon, any view, closed with `delete-window`, saved with the layout), then comes the view's own header line, if any, as plain text. The phone has no room for labels: its main window's mode line is the tab row, its other windows have none, and its header lines are rows of pills (the strip, the compose actions, Close) under the same rule, with one exception: a view whose state is nowhere in its body (the activity feed's agent and status) shows it on its header line there.
    Example: the compose box's header line is the recipient (the phone adds a Send pill); a failed send and the bus counts are on its mode line.
    Check: `tests/el/neomoon-labels-test.el` puts each view in its region and asserts it; by hand, `neom-emacs window get` shows a header line on the compose window only, and every mode line reads `name · state`.

## Busy gate and viewport

Nothing runs under the user's hands: every timer goes through `neomoon-sched`, which skips or holds
a job while `neomoon-sched-user-busy-p` is true (a command, scroll, click or touch within
`neomoon-sched-busy-ms`, 250 ms). Check: `bin/neomoon-timer-check` passes. A long view renders only
the nodes in or near its windows (`claude-transcript-viewport`, `neomoon-view-visible-range`) and
leaves blank placeholders elsewhere; never render a whole transcript to show one screen.

## Faces inherit standard faces

Every face inherits what themes already style (`shadow`, `success`, `warning`, `error`, `font-lock-*`, `link`, `highlight`, `region`, `secondary-selection`, `header-line`, `fringe`, ...), so it follows any theme. A distinct colour (role accents, fills, SVG) is computed at draw time from those faces and the default colours, and recomputed through `enable-theme-functions`; widgetry does it in `widgetry-theme-apply`.
Check: `git grep -nE '"#[0-9a-fA-F]{6}"' container/emacs` lists only bare-frame fallbacks; load `modus-vivendi`, `modus-operandi` and a Doom theme and every face reads; `neom-emacs face get` shows no fixed colour on a `claude-*` or `widgetry-*` face.

## Appendix: audit

The current findings, with fix sizes, are in `design/emacs-ui-audit.md`.
