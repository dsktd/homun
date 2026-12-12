# Concepts

This page covers the handful of things you'll see in Neomoon and what each one is for.

## Sessions

A session is one Claude Code conversation that keeps running. Under Neomoon, each session has a role (the manager is the one that's always on) and lives in its own container. A session can start agents of its own for smaller jobs, and those show up on the board.

You look at one session at a time in the transcript, and switch between them with `gt` and `gT`.

## Transcript

The transcript is the conversation with one session, drawn as it streams in. Tool calls, diffs and code blocks fold, so a long turn stays readable. Since it's an ordinary buffer, you can search it, copy from it and jump between your own turns.

From the transcript you can also rewind to an earlier point, search past sessions, or open the raw source of an entry.

## Compose

Compose is where you write your next message. `C-c C-c` sends it. When a send fails, it stays in the compose queue with Retry and Drop next to it, so nothing you wrote quietly disappears.

## Stage

The stage is Neomoon's shared surface. Agents draw scenes on it (cards, progress steppers, lists and widgets) through typed tools, and Neomoon uses it for its own pages too. Each scene gets a tab at the top. A few of them:

- **Approvals:** the pending permission prompts (below).
- **Work:** all work in flight, by group: progress bars, milestones, the agents running right now, the queue and the newest commits.
- **Doctor:** the health of each role's session, with a Restart button.

A scene is just data, so it renders as text on a terminal or a narrow phone, and as graphics on a desktop.

## Board

The board lists every running agent and background task, with its age and token usage. Pick a row to open its detail: the goal, the model, the current tool, the last output, its worktrees and commits, and the result once it's done. From there you can stop an agent or send it a message, both behind a Yes/No confirm. The activity view (`a`) follows one agent's tool calls live, with a preview of the file it's working on.

## Approvals

When an agent wants to run something that needs permission, the request shows up as a card on the stage's approvals scene. The card shows the agent, the command, a risk dot and Allow and Deny buttons. Expand it to see where it would run, why, and the diff or code.

A few things keep you from approving something by accident:

- No key decides anything. Every decision is a button.
- A new card shows dim text in place of its buttons for a moment, and ignores presses until then.
- Allow on a destructive request, one outside the worktree, or one that couldn't be classified asks you to hold the button instead of just clicking it.

There's an optional quiet mode that lets read-only requests through on their own. It's off by default.

## Widgets and questions

An agent can put widgets right in its reply: buttons, sliders, meters, toggles, selectors and checkboxes. Clicking one sends your choice back to the agent as a message, so you can answer "which of these three?" with one click instead of typing it out.

For a longer set of questions, an agent can open a questions buffer instead. It's an Org file with one heading per question and checkboxes for the choices, plus a write-in for anything else. Tick your answers and submit.

## Desk and phone

The phone runs the same code as the desktop, just laid out for a narrow screen: the transcript over compose, the stage as a one-line marquee, and Talk, Board, Activity and Status as tabs. Approvals and widgets work the same way there.
