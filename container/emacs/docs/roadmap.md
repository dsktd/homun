# Roadmap

Neomoon started out as the launcher's front end, and it's on its way to being a product of its own. Right now it's a subflake inside the launcher repository. The plan is to move it into its own repository once M1 is done.

The milestones come from moving Neomoon onto Neomacs. Each step ships on its own, and GNU Emacs stays one command away the whole time.

| Milestone             | State       | What it means                                                                                                                                                     |
| --------------------- | ----------- | ----------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| M0 Try Neomacs        | done        | Neomacs runs Neomoon.                                                                                                                                             |
| M1 One render core    | in progress | Views become plain functions of a model. The board, settings, approvals, doctor and transcript are ported (the old sections engine is gone, S8); compose is next. |
| M2 Bus into homund    | in progress | Neomoon requests go over the bus, and events nobody handles get counted instead of dropped.                                                                       |
| M3 Side by side       | done        | GNU Emacs and Neomacs run side by side.                                                                                                                           |
| M4 Switch the desktop | in progress | Neomacs is the default. Clicks, drag-resize and blur are still open.                                                                                              |
| M5 Delete             | in progress | Zellij and the legacy fallbacks are gone. A little legacy and test-only code is left.                                                                             |

## Planned

These are planned, not built:

- **Its own repository**, after M1.
- **Backends other than the launcher's.** The protocol is there, but the launcher is the only real backend so far.
- **Neomacs on the phone.** Neomacs for Android is planned upstream with no date, so the phone stays on GNU Emacs until then.
