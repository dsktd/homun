# Neomacs garbage collection pauses

Principles served: 3 (self-healing: a slow collection reaches the loop), 4 (nothing silent), 9 (light at rest).

## What the logs say

`freeze-gaps.log` and `.1` (2026-11-30 to 2026-12-04) hold 67 runs of `gcmh-idle-garbage-collect`
(46 in `.1`, 21 in the current log). 46 took 0.3 s or more, five took over 1 s, the worst 7.04 s
(2026-12-04 00:25:08, a 6.5 s freeze, 7 minutes after the editor restarted).

## Cause

`gcmh` runs an explicit `garbage-collect` after every idle stretch, whatever was allocated. Under
Neomacs that is a whole cycle whose cost follows the live heap (mark) plus the garbage swept, and the
earlier 128 MB / 256 MB thresholds let hundreds of MB pile up between cycles. The old "about 0.1 s"
comment in `claude-gc.el` held for GNU Emacs only. No Lisp variable of Neomacs sets pause length:
its collector knobs (`neovm-value/src/tagged/gc/knobs.rs`) are `NEOVM_GC_*` environment variables;
`gc-cons-threshold` is honoured.

## What Neomoon does now (`claude-gc.el`)

- Under Neomacs (`neomacs-surface-create` bound): gcmh stays off, nothing calls `garbage-collect`
  (idle, away and after-reload paths all go through `claude-gc--collect`, a no-op there), and
  `gc-cons-threshold` is 64 MB, so the concurrent incremental collector (slices under 3 ms) does
  the work. `NOTES.md` shows `gc-elapsed` banks a whole cycle at once, so it is no pause measure
  and no `slow-gc` signal is derived from it there.
- GNU Emacs: threshold 32 MB low / 64 MB gcmh high, gcmh's idle collection only after a quarter of
  the threshold was allocated, and a collection over `claude-gc-slow-seconds` (1 s, from the
  `gc-elapsed` delta, baseline seeded at load) goes to errwatch as `slow-gc`.

Not measured: no batch Neomacs was run, so the 100 ms goal is unverified. Mark time follows the live
heap, so if a collection is long even with little garbage, the threshold cannot fix it. The
`slow-gc` signal and the gaps log will show which.

## Ask of Neomacs

1. A Lisp-visible way to bound a pause (a time budget per slice for the incremental collector, or a
   variable for `NEOVM_GC_MAJOR_GROWTH_PERCENT` / `NEOVM_GC_MAJOR_MAX_MINORS`) instead of env vars.
2. `garbage-collect` from an idle timer should run incrementally (yield to input), not stop the world.
3. Report each cycle's own pause in a hook-visible variable (today `gc-elapsed` banks a whole
   incremental cycle when it ends).
