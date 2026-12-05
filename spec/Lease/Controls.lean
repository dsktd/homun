import Lease.Spec

/-!
# Controls

Each statement of `Spec.lean` is refuted here of a broken lease. (1) and (2) are refuted of the
lease as it was, by the schedules that broke it, and (1) again of the lease as it is without its
lock.
-/

namespace Lease.Control

/-- The lease as it is, but the lock is given to whoever asks. -/
def leaseNoLock : Impl := ⟨.wait, stepLocked false⟩

/-- Starts no operation. -/
def leaseStuck : Impl := { lease with start := fun _ => .idle }

/-- Holder 0 takes the lease and it goes void. -/
def voided : List Event := [.start 0 (.take 0), .run 0, .expire]

/-- Two takers of one void lease, as the lease was. Both find it void and both read it again in
`drop_if` before either removes it. 1 removes it and links its own; 2 then removes that one and
links its own: both were told they have the lease. -/
def twoTakers : List Event :=
  voided ++ [.start 1 (.take 1), .start 2 (.take 2),
    .run 1, .run 2,  -- the link fails
    .run 1, .run 2,  -- read: void
    .run 1, .run 2,  -- drop_if reads: still that lease
    .run 1, .run 1,  -- 1 removes it and links its own
    .run 2, .run 2]  -- 2 removes the lease of 1 and links its own

theorem oneHolder : ¬ OneHolder leaseOld :=
  fun h => absurd (h twoTakers 1 2 (by decide) (by decide)) (by decide)

/-- A refresh, as the lease was. Process 1 takes as holder 0, which has the lease, and stands
before its `rename`; process 0 releases as holder 0; holder 1 takes the free lease; the `rename`
of process 1 then writes over it: holders 0 and 1 were both told they have the lease. -/
def refresh : List Event :=
  [.start 0 (.take 0), .run 0, .start 1 (.take 0), .run 1, .run 1,
    .start 0 (.release 0), .run 0, .run 0, .run 0, .start 2 (.take 1), .run 2, .run 1]

theorem oneHolder_refresh : ¬ OneHolder leaseOld :=
  fun h => absurd (h refresh 0 1 (by decide) (by decide)) (by decide)

/-- No lease at all, as the lease was. Three times the link of process 1 fails on the lease of
holder 0 and its read finds that lease released; its last read finds no lease, which it answered
as "taken": holder 1 was told it has a lease that is not there. -/
def noLease : List Event :=
  let round : List Event :=
    [.start 0 (.take 0), .run 0, .run 1, .start 0 (.release 0), .run 0, .run 0, .run 0, .run 1]
  [.start 1 (.take 1)] ++ round ++ round ++ round ++ [.run 1]

theorem holderNamed : ¬ HolderNamed leaseOld :=
  fun h => absurd (h noLease 1 (by decide)) (by decide)

/-- Without the lock the lease as it is has the same fault: 1 and 2 both judge the void lease,
then both write. -/
def twoTakersNoLock : List Event :=
  whole 0 (.take 0) ++ [.expire, .start 1 (.take 1), .start 2 (.take 2),
    .run 1, .run 2, .run 1, .run 2, .run 1, .run 2]

theorem oneHolder_noLock : ¬ OneHolder leaseNoLock :=
  fun h => absurd (h twoTakersNoLock 1 2 (by decide) (by decide)) (by decide)

theorem takes : ¬ Takes leaseStuck :=
  fun h => absurd (h [] 0 0 (fun _ => rfl) (Or.inl rfl)) (by decide)

end Lease.Control
