# budget-governor

Advises how many agent slots to add so the 7-day limit reaches at least `end_pct` by a deadline.
The weekly advice is never negative: ahead of the curve (or projecting over) it says "steady", 0.
Only the `max_agents` cap and holds (gaming, low disk) ever lower the count. The plan has no
5-hour window, so only the 7-day window is judged; the 5h samples are still recorded, and one
`usage-limit` alarm goes to the manager when the newest reset is in the future (the window is
live again). It only advises (an alarm `budget` to the manager and `state.json`); the job queue acts on it. No port.

Every 10 minutes (`BUDGET_INTERVAL`) `governor.py`:

1. **Setpoint**: target 7d used % from the first pass's value to `end_pct` at `deadline`
   (`target.json`, written with a default if missing: `{"deadline", "end_pct", "shape": "front"}`;
   `front` is `x**0.85`, anything else linear). Optional `fable_left_pct` sets the model mix.
2. **Feedforward**: 7d % per hour per running agent, measured from the samples themselves: the rise
   over the last `window_min` (90) minutes divided by the time-weighted mean agent count the
   governor recorded in `state.json` `history`, minus the base load (burn seen with no agents),
   EWMA-smoothed (`alpha`) and clamped. Until it has an hour of history the rate is `rate_default`
   (0.12 %/h). agents = (remaining % / hours left - base load) / rate: the count that lands on
   `end_pct` exactly.
   `projected` is the end-of-window % at the agents running now (`used + (rate * agents + base) *
hours left`), `projected_advised` the same at the advised count. While `projected` is under
   `end_pct`, the trim cannot push the target below the feedforward. The alarm text gives the curve
   error and both ("behind curve X%; ends at Y% by <deadline> as is, Z% with the advice").
3. **PI trim** on actual minus target (no D term, integral capped). A behind-the-curve trim never
   lifts the advice above the feedforward (more would overshoot `end_pct`) and then the integral is
   held, so it cannot wind up. Gains in `gains.json`
   (`kp`, `ki`, `i_cap`, `rate_min`, `rate_max`, `rate_default`, `max_agents`,
   `min_disk_gb`, `queue_min`).
4. **Hold** (no new slots) when `locks/gaming` exists or `status.json` says a game
   runs, or disk free < 100 GB. At most 12 agents.
5. **state.json**: target, actual, error, slots, per-container agent counts, model mix, reason.
6. **Alarm** only when the advice changes and asks for an action: free slots with a startable
   `tracker next` entry, or fewer slots (too many agents); never "steady", a hold, or slots with
   nothing to start (those stay in `state.json`); "queue low" when slots > 0 and `tracker list` has
   fewer than 5 open items tagged `burn` or `next`.

7. **Queued agents**: the NEXT entries of the tracker are prepared agents (`tracker next`: AGENT,
   BRIEF, MODEL, GO). A slot alarm (slots > 0) ends its first line with `next: #ID title` and its
   second line is that entry as JSON, brief included, so the manager launches it in one step. An
   entry marked go-now (S on the board, `tracker go ID`) alarms within `BUDGET_GO_INTERVAL` (20 s),
   slots or not, once (`go.json`).
8. **queue-empty**: when the manager's running agents (`tasks/links.jsonl`) drop from some to
   none, the user has not written for `BUDGET_QUEUE_QUIET_MIN` (10) minutes and `tracker next` has
   a startable entry, one `queue-empty` alarm `no agents running; next: #ID title` with the entry
   as JSON on its second line; the next running agent re-arms it (`idle.json`).

Agents are counted per container: the manager's from `tasks/links.jsonl` (as errwatch does), other
roles' from live subagent transcripts. Slot advice names the container (the least or most loaded).
State lives on disk, so a restart or recreate resumes (`claude-services start-all`).
`python3 governor.py once` runs one pass.
