# Neomoon

Neomoon is a toolbox for building your own workspace with AI, and it repairs itself as you use it. What follows is the default preset it ships with. Why the project exists, and how it should grow, is in [MISSION.md](MISSION.md).

Neomoon is an Emacs interface for Claude Code agents. Once you have more than one agent running, it gets hard to keep track of who's doing what, who's waiting on you, and what actually changed. Neomoon puts all of that in one window, so you can watch and steer every session from your desk or from your phone.

With it, you can:

- Read each agent's transcript as it streams, and send it your next message.
- See every running agent and background task on one board, and stop one that's gone off the rails.
- Allow or deny a permission prompt with a click, without hunting for the right terminal.
- Answer an agent's question by clicking a button, a slider or a checkbox it put in its reply.
- See what changed: diffs, commits and worktrees, per agent.
- Do all of the above from a phone, which runs the same code as the desktop.

## Why Emacs

Neomoon is written in Emacs Lisp. You don't need to know Emacs to use it, but it helps to know why it's there.

Emacs is a programmable text UI. Every view is a buffer of text you can search, copy and move around in, and every action is a command you can put on a key. So Neomoon is keyboard-first without giving up the mouse, an agent can draw into it, and you can change any part of it while it's running.

It runs on Neomacs, a GPU-rendered fork of Emacs, or on plain GNU Emacs 31. The phone runs GNU Emacs for Android.

## Layout

```
+----------------------+---------------------+
| transcript           | stage               |
|  the conversation    |  approvals, scenes, |
|  with one agent      |  pages and widgets  |
|                      +---------------------+
+----------------------+ board               |
| compose              |  running agents     |
|  your next message   |  and tasks          |
+----------------------+---------------------+
```

That's the wide layout. A tall frame stacks the four regions, and a narrow one (a phone) shrinks the stage to a one-line marquee. [Concepts](docs/concepts.md) covers what each region does.

> TODO: a screenshot of a desktop frame.

## Quick start

For now, Neomoon ships inside Homun, which runs the agents in containers. With Homun installed:

```sh
homun emacs          # open a Neomoon frame
homun editor tty     # or a terminal frame, for example over SSH
```

In Neomoon, `C-c c` (hold Control and press `c`, then press `c` again) opens a menu of every command. In any view, `?` lists that view's keys.

To switch engines, run `homun editor use neomacs` or `homun editor use gnu`.

## Docs

- [Concepts](docs/concepts.md): sessions, the transcript, compose, the stage, the board, approvals and widgets.
- [Architecture](docs/architecture.md): how Neomoon talks to a backend, and the phone path.
- [Keys](docs/keys.md): a cheat sheet.
- [Roadmap](docs/roadmap.md): where it's headed.
