/-!
# The repair lease, as a model

The lease is one file that names its holder (`lease.rs` of the daemon's source). Any number of
processes take and release it at once, so the model is an interleaving: every process stands at a
`Pc`, and an `Event` moves one process by one step on the file system (a read, a link, a rename,
a remove, the lock). Nothing else is atomic.

Two programs are modelled: the lease as it is (`lease`: every change under a lock) and as it was
(`leaseOld`: hard link, read again, remove).

Left out: the lease's `since` and `scope` (a lease is its holder's name, so two leases of one
holder are equal: more is equal here than in the code), the clock and the heartbeats (`expire`
makes the lease in the file void at any moment, and it stays void until the file is written), a
failing file system, and writers that take no lock.
-/

namespace Lease

abbrev Holder := Nat
abbrev Pid := Nat

inductive Op where
  | take (h : Holder)
  | release (h : Holder)
deriving DecidableEq, Repr

/-- Where a process stands in its operation. -/
inductive Pc where
  | idle
  /-- `lock`: wants the lock. -/
  | wait (op : Op)
  /-- Has the lock, reads and judges the lease. -/
  | look (op : Op)
  /-- `try_take` saw no lease: `hard_link`. -/
  | link (h : Holder)
  /-- `try_take` saw its own lease or a void one: `rename` over it. -/
  | replace (h : Holder)
  /-- `release` saw its own lease: `remove_file`. -/
  | remove (h : Holder)
  /-- Gives the lock back and returns. -/
  | unlock
  /-- As it was, `link`: `hard_link`, with `n` rounds left (none: the last `read`). -/
  | oLink (h : Holder) (n : Nat)
  /-- As it was, `link`: the link failed, `read` and judge. -/
  | oRead (h : Holder) (n : Nat)
  /-- As it was, `link`: saw its own lease, `rename` over it. -/
  | oRename (h : Holder)
  /-- As it was, `drop_if`: `read` again and compare with the lease `seen`. -/
  | oDropRead (h : Holder) (n : Nat) (seen : Holder)
  /-- As it was, `drop_if`: `remove_file`. -/
  | oDropRemove (h : Holder) (n : Nat)
  /-- As it was, `release`: `read`. -/
  | oRelRead (h : Holder)
  /-- As it was, `release`, `drop_if`: `read` again. -/
  | oRelDropRead (h : Holder)
  /-- As it was, `release`, `drop_if`: `remove_file`. -/
  | oRelRemove (h : Holder)
deriving DecidableEq

structure Sys where
  /-- The lease file: the holder it names. -/
  file : Option Holder
  /-- The lease in the file is void (too old, and its holder's heartbeat is stale). -/
  stale : Bool
  /-- The lock file: who has it. -/
  lock : Option Pid
  /-- Not in the code: the holders that were told they have the lease (`try_take` answered
  None) and have not released it since, nor let it go void. -/
  believes : Holder → Bool
  pc : Pid → Pc

def init : Sys := ⟨none, false, none, fun _ => false, fun _ => .idle⟩

def Sys.at (s : Sys) (p : Pid) (c : Pc) : Sys :=
  { s with pc := fun q => if q = p then c else s.pc q }

def Sys.believe (s : Sys) (h : Holder) (b : Bool) : Sys :=
  { s with believes := fun g => if g = h then b else s.believes g }

/-- The file now names `h`, with a new `since`: `h` has the lease. -/
def Sys.write (s : Sys) (h : Holder) : Sys :=
  { s with file := some h, stale := false }.believe h true

/-- The file is gone. -/
def Sys.erase (s : Sys) : Sys := { s with file := none, stale := false }

/-- One step of process `p` of the lease as it is. With `guard` off the lock is given to
whoever asks (the control). -/
def stepLocked (guard : Bool) (s : Sys) (p : Pid) : Sys :=
  match s.pc p with
  | .wait op => if guard && s.lock.isSome then s else { s with lock := some p }.at p (.look op)
  | .look (.take h) =>
    match s.file with
    | none => s.at p (.link h)
    | some g => if g = h ∨ s.stale = true then s.at p (.replace h) else s.at p .unlock
  | .look (.release h) =>
    match s.file with
    | none => (s.believe h false).at p .unlock
    | some g => if g = h then s.at p (.remove h) else s.at p .unlock
  | .link h =>
    match s.file with
    | none => (s.write h).at p .unlock
    | some _ => s.at p .unlock
  | .replace h => (s.write h).at p .unlock
  | .remove h => (s.erase.believe h false).at p .unlock
  | .unlock => { s with lock := none }.at p .idle
  | _ => s

/-- One step of process `p` of the lease as it was. -/
def stepOld (s : Sys) (p : Pid) : Sys :=
  match s.pc p with
  | .oLink h 0 =>
    -- the answer is the last `read`: no lease there reads as "taken"
    match s.file with
    | none => (s.believe h true).at p .idle
    | some _ => s.at p .idle
  | .oLink h (n + 1) =>
    match s.file with
    | none => (s.write h).at p .idle
    | some _ => s.at p (.oRead h n)
  | .oRead h n =>
    match s.file with
    | none => s.at p (.oLink h n)
    | some g =>
      if g = h then s.at p (.oRename h)
      else if s.stale = true then s.at p (.oDropRead h n g)
      else s.at p .idle
  | .oRename h => (s.write h).at p .idle
  | .oDropRead h n seen =>
    if s.file = some seen then s.at p (.oDropRemove h n) else s.at p (.oLink h n)
  | .oDropRemove h n => s.erase.at p (.oLink h n)
  | .oRelRead h =>
    match s.file with
    | none => (s.believe h false).at p .idle
    | some g => if g = h then s.at p (.oRelDropRead h) else s.at p .idle
  | .oRelDropRead h =>
    if s.file = some h then s.at p (.oRelRemove h) else (s.believe h false).at p .idle
  | .oRelRemove h => (s.erase.believe h false).at p .idle
  | _ => s

/-- A lease program: where an operation starts, and one step of a process. -/
structure Impl where
  start : Op → Pc
  step : Sys → Pid → Sys

/-- The lease as it is. -/
def lease : Impl := ⟨.wait, stepLocked true⟩

/-- The lease as it was. -/
def leaseOld : Impl :=
  ⟨fun
    | .take h => .oLink h 3
    | .release h => .oRelRead h,
   stepOld⟩

inductive Event where
  /-- An idle process starts an operation. -/
  | start (p : Pid) (op : Op)
  /-- A process takes its next step. -/
  | run (p : Pid)
  /-- The lease in the file goes void: its holder is taken for dead and has it no more. -/
  | expire
deriving DecidableEq, Repr

def step (I : Impl) (s : Sys) : Event → Sys
  | .start p op => if s.pc p = .idle then s.at p (I.start op) else s
  | .run p => I.step s p
  | .expire =>
    match s.file with
    | none => s
    | some h => { s with stale := true }.believe h false

def runFrom (I : Impl) (s : Sys) (es : List Event) : Sys := es.foldl (step I) s

/-- Any schedule of any number of processes, from no lease. -/
def run (I : Impl) (es : List Event) : Sys := runFrom I init es

/-- Process `p` does `op` alone, from start to return. -/
def whole (p : Pid) (op : Op) : List Event := [.start p op, .run p, .run p, .run p, .run p]

end Lease
