# The Lean models (`spec/`)

A pilot of one method: an executable model of a small, critical piece of the daemon in Lean 4,
theorems proved of the model, and test vectors printed by the model that the real code replays.
There are two: the session shim, described first, and the repair lease (below).
The first piece is the session shim: the filter of a client's kinds (`session/caps.rs` of the daemon's
source) and the hub's cursor, ring, restart and replica (`session/shim.rs`).

## The files

| File                                   | What                                                                                          | Who reads it                                                   |
| -------------------------------------- | --------------------------------------------------------------------------------------------- | -------------------------------------------------------------- |
| `spec/Shim/Model.lean`                 | the model: `send`, `push`, `restart`, `catchUp`, `take`, and `step` over a hub and one client | whoever changes the Rust it mirrors                            |
| `spec/Shim/Spec.lean`                  | the five promises, each a statement about any variant of the shim                             | a person: this is the file to review                           |
| `spec/Shim/Verified.lean`              | `verified` (the shim keeps all five) and `controls` (each fails of a broken variant)          | a person, once                                                 |
| `spec/Shim/Proofs/*.lean`              | the proofs                                                                                    | nobody: they are an agent's, and may be thrown away and redone |
| `spec/Shim/Controls.lean`              | one broken variant per promise, and its refutation                                            | nobody                                                         |
| `spec/Shim/Vectors.lean`               | traces of the model, printed as `tests/contract/shim-traces.json`                             | whoever adds a trace                                           |
| `session/shim/traces.rs` of the daemon | its test that replays those traces through `Hub`, `Out` and `Replica`                         |                                                                |

Lean checks the proofs, so a person only has to agree that `Spec.lean` says the right thing and
that `Model.lean` is the Rust. The second is what the vectors are for: every line each client is
sent and where its replica ends must be the same in the model and in the daemon.

## The promises

1. `SendsOnlyListed`: a client is sent only kinds it listed, or base kinds.
2. `NoticesOnce`: after a `hello`, at most one notice about a kind.
3. `FeedKeepsSynced`: a joined client in sync, which takes snapshots and deltas, is in sync after
   any event (a delta or a restart).
4. `CatchUpSyncs`: a `hello` with a cursor of the hub's epoch that is still in the ring puts the
   client in sync, from deltas alone.
5. `NoSilentDivergence`: whatever a client lists or asks, its replica holds a document the hub
   stood at under that cursor, or nothing yet. It never applies a delta to another document
   without `take` answering `Err`.

(5) did not hold before delta lines carried their epoch: `Control.divergence` is the trace, and
`shimNoEpoch` (the shim as it was) is the control of (5).

## What the model leaves out

The document's content (a document is the list of deltas applied to it, so `apply` cannot fail),
pruning and `blocks_base`, input ops and acks, `get turn`, a full queue (the hub closes that
client), the wire text, and threads (the hub does everything under one lock). An epoch is a
counter in the model and a fresh UUID in the daemon. `docs.rs` serves its documents in the same
form with its own code: the model is not about it.

## The repair lease (`spec/Lease/`)

The second model, with the same files (`Model`, `Spec`, `Verified`, `Proofs/Inv`, `Controls`,
`Vectors`, and the test `test_traces_of_the_lean_model_replay` of the daemon's `lease.rs`). The
lease is taken and released by several processes at once, so its model is an interleaving: each
process stands at a point of its operation, and an event moves one process by one file system
call (a read, a link, a rename, a remove, the lock), or makes the lease in the file void.
`believes` is the one thing in it that is not in the code: the holders that were told they have
the lease and have not released it, nor let it go void.

1. `OneHolder`: whatever the processes do and in whatever order, at most one holder believes it
   has the lease.
2. `HolderNamed`: a holder that believes it has the lease is the one the file names.
3. `Takes`: where nobody is in the middle of an operation, a take of a free, void or own lease
   gets it.

(1) and (2) did not hold of the lease as it was (a hard link, then `drop_if`: read again,
remove). `leaseOld` is that program, and `Control.twoTakers` (two takers of one void lease: the
second removes the first's new lease), `Control.refresh` (a `rename` over a lease taken in
between) and `Control.noLease` (the last read finds no lease and answers "taken") are the
schedules. The lease as it is makes every change under a lock file, and the proof is that the
steps under the lock are then one step to everybody else; `Control.leaseNoLock`, the same program
with the lock given to whoever asks, fails (1).

Left out: `since` and `scope` (a lease is its holder's name), the clock and the heartbeats (a
lease goes void at any moment and stays void until the file is written; a heartbeat that comes
back between the judging and the write is not modelled), a failing file system, and a writer that
takes no lock (an old daemon, a hand). The vectors run operations one after another; two at once
are what the theorems are for, and `test_takers_of_a_void_lease_have_one_winner` runs
`twoTakers` with threads.

## Working on it

```sh
cd spec && nix shell --inputs-from .. nixpkgs#lean4 -c lake build    # about 6 s from nothing
bin/neom-spec check                                 # the gate's check, about 4 s warm
bin/neom-spec vectors                               # write tests/contract/{shim,lease}-traces.json
```

`bin/neom-gate` runs `bin/neom-spec check` when a tree changes `spec/`, the daemon's `src/session/`,
its `src/lease.rs` or the vectors. It fails on: a build error or warning; `sorry`, `admit`, an `axiom`, `native_decide`
and the like in `spec/`; an axiom under `verified` or `controls` other than `propext`,
`Classical.choice` and `Quot.sound`; vectors that are not what the model prints; a daemon that does
not replay them; and a change of `Spec.lean`, `Verified.lean` or `Model.lean` without a line
`Spec-change: <why>` in the message of a commit that touches them.

It uses no Mathlib. It runs the Lean of this repository's flake lock, and `lean-toolchain` must name
that version: the check fails when they differ (bump both together).

When the Rust changes: change `Model.lean` to match, run `bin/neom-spec vectors`, repair the
proofs (they are disposable: `grind`, `omega`, `simp` and `decide` do most of it), and leave
`Spec.lean` alone unless the promise itself changes. A new kind of line, a new field of the cursor
or a new way to resync is a reason to add a trace to `Vectors.lean`.
