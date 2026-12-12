# Architecture

Neomoon is the front end. Whatever actually runs the sessions is a backend. Today that's the Neomoon launcher (the containers and the bus), but the front end doesn't talk to it directly: it goes through a small protocol, so another backend can be plugged in later.

## Neomoon, the backend and the launcher

```mermaid
flowchart LR
  subgraph Neomoon["Neomoon (Emacs daemon)"]
    views["Views<br/>transcript, compose, stage, board"]
    proto["neomoon-backend.el<br/>the protocol"]
    views --> proto
  end
  proto --> nmbackend["neomoon-bus-backend.el<br/>launcher backend"]
  proto -.-> other["another backend<br/>(a test fixture today)"]
  nmbackend --> bus["bus and homund"]
  bus --> roles["role containers<br/>Claude Code sessions"]
  roles -- "transcript files" --> views
```

The protocol (`neomoon-backend.el`) is short. A view asks the backend for:

- the sessions, and each session's transcript file;
- the board's running tasks;
- send a message, answer an approval, stop or message an agent;
- subscribe to a topic;
- whether it has a capability.

`neomoon-bus-backend.el` answers each of those with the calls Neomoon already made before the protocol existed: the bus, the board's role directories, the approval spool and the host's capability table. When no backend is set, the launcher's is the default.

Features that depend on the host (Neomacs graphics, a paired phone, push notifications) are behind a capability check, so a host without them falls back to plain text or hides the button.

## The flow of an approval

```mermaid
sequenceDiagram
  participant A as Agent (Claude Code)
  participant H as Permission hook
  participant C as Neomoon
  participant U as You
  A->>H: wants to run a tool
  H->>C: writes a request file, then waits
  C->>U: a card on the stage (Allow / Deny)
  U->>C: clicks Allow (or holds it, if risky)
  C->>H: writes the answer file, and a journal line
  H->>A: allow or deny
```

The approvals scene is just a function of the pending requests. A card exists exactly while its request is pending, so if it's answered somewhere else (the terminal, the phone) or times out, it's gone on the next redraw.

## The phone path

```mermaid
flowchart LR
  phone["Android Emacs<br/>same Elisp"] -- "key on every request" --> gw["neomoon-gateway"]
  gw --> daemon["Neomoon's model<br/>and the bus"]
  gw -- "Elisp and packages<br/>at every start" --> phone
```

The phone runs the same Elisp as the desktop. At every start it fetches that Elisp, and the packages it needs, from the gateway, so it never drifts from the desktop. To pair it, pick Pair phone in the Neomoon menu, which shows a one-time QR code. The gateway checks the device's key on every request, and a paired phone reports its own errors back so they show up on the desk.

How the phone reaches the gateway (a VPN, a LAN) is up to you. Neomoon doesn't set that part up for you.

## Where the code is

Everything lives in `container/emacs/`. It's about 44,000 lines of Elisp, and the files are named by area:

| Area                 | Files                                    |
| -------------------- | ---------------------------------------- |
| Protocol and backend | `neomoon-backend.el`, `neomoon-bus-backend.el` |
| Transcript           | `claude-transcript*.el`                  |
| Compose              | `claude-compose.el`                      |
| Stage and scenes     | `neomoon-stage*.el`                      |
| Board and Work page  | `claude-board.el`, `neomoon-work*.el`    |
| Approvals            | `claude-approve.el`                      |
| Questions            | `claude-questions.el`                    |
| Window layout        | `neomoon-layout.el`                      |
| Phone                | `claude-phone.el`, `claude-remote*.el`   |

The rules every view follows (still a buffer, keyboard first, stable layout, honest state, and so on) are in [`docs/emacs-ui.md`](../../../docs/emacs-ui.md) at the root of the repository.
