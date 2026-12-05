# Neomoon: mission

Read this before you change Neomoon. It is short on purpose: it says what the project is for, and every change is judged against it.

## What Neomoon is

Neomoon is a toolbox for building your own workspace with AI. It gives you parts (regions, views, widgets, commands and backends) and a live environment where you, or an agent working for you, can put them together into workflows and visuals while you work.

The default preset that ships with it is one example of what you can build: an opinionated default, not the product.

## Principles

1. **Framework first.** Every feature is a reusable part before it is a feature. Presets compose parts. Nothing is hard-wired to one workflow, one agent or one backend.
2. **Built on the fly.** A new view, widget or workflow can be made while you work, tried live, and kept or thrown away. Code an agent writes runs live; the user promotes what is worth keeping.
3. **Self-healing.** Every failure is noticed, recorded and turned into work without anyone having to ask. That includes an error, a crash, a widget or block that did not render, a slow path and a button that does nothing. The user can watch each one go through the loop below.
4. **Nothing silent.** What cannot be handled says so where the user will see it. A log line that nobody reads does not count as handling.
5. **Tests are the truth.** A fix lands with a test that failed before it. A test that never failed proves nothing.
6. **Yours.** Nothing personal goes into the product. Everything personal goes into your own configuration.
7. **Agents are present, not listed.** Every agent has a body in the workspace (a wisp) with a mood and a voice that show what it is doing. You talk to an agent by reaching for it: right-click the agent itself.
8. **GPU first.** Visuals and motion are Neomacs shader effects on the GPU clock. Text properties and overlays are the fallback for plain GNU Emacs only.
9. **Light at rest.** An idle Neomoon costs almost nothing: redraw on change, never on a poll, and no animation through Lisp timers. Speed is a feature, so startup, idle CPU and shutdown each have a budget that is measured.
10. **Small core, apps around it.** The core stays at about 45k lines. Features are apps that can be switched off; core offers hook points, not features.
11. **The mouse is first-class.** Anything you can do with keys you can do with the pointer. A click acts only on what looks like a button or widget; elsewhere it only moves point.
12. **Calm by default.** The workspace is ambient and playful, never noisy. An interruption has to earn its place.

## The self-healing loop

```
detect → route → triage → fix → verify → land → reload → confirm
   ↑                                                        │
   └──────────────── the same failure comes back ───────────┘
```

- **Detect:** the error watch, the unhandled-widget log, the gate, the doctor.
- **Route:** each failure becomes one deduplicated signal to whoever fixes it: an agent, the mechanic or the user.
- **Triage:** recognize a repeat, find a fix that already exists, set a priority.
- **Fix:** an agent writes a failing test first, then the fix.
- **Verify and land:** the gate (byte-compile with zero warnings, the tests), then the merge queue.
- **Reload:** the new code goes live without a restart where it can.
- **Confirm:** the failure's signature stops recurring. If it doesn't, the loop starts again, with the failed attempt attached.

A failure source that does not feed this loop is a bug.

## Scope

- **Who it's for:** one user first; others later. Build what that user needs, but keep the parts general.
- **Agents:** any agent or LLM, through backends. Neomoon's own container sessions are the first backend; a plain `claude` CLI is the second.
- **Runtime:** Neomacs. GNU Emacs stays only for the phone client (Android Emacs) until a Neomacs app exists for Android, and then it goes. Keep the phone client isolated from the desktop so that swap touches only the client.

## When you work on it

- Start from this file, then [the README](README.md) and [the docs](docs/).
- Prefer adding a part over adding a special case.
- If you find a failure that the loop missed, fix the gap in the loop as well as the failure.
