import Lease.Model

/-!
# What the lease promises

The file to review. Each statement takes the lease program as a parameter, so `Proofs/` proves it
of `lease` and `Controls.lean` refutes it of a broken one.
A change here needs a commit whose message has a line `Spec-change: <why>`.
-/

namespace Lease

/-- (1) Whatever the processes do and in whatever order, at most one holder believes it has the
lease. -/
def OneHolder (I : Impl) : Prop :=
  ∀ es a b, (run I es).believes a = true → (run I es).believes b = true → a = b

/-- (2) A holder that believes it has the lease is the one the file names. -/
def HolderNamed (I : Impl) : Prop :=
  ∀ es h, (run I es).believes h = true → (run I es).file = some h

/-- (3) Where nobody is in the middle of an operation and the lease is free, void or `h`'s own,
a take by `h` gets it. -/
def Takes (I : Impl) : Prop :=
  ∀ es p h, (∀ q, (run I es).pc q = .idle) →
    ((run I es).file = none ∨ (run I es).file = some h ∨ (run I es).stale = true) →
    (runFrom I (run I es) (whole p (.take h))).believes h = true

end Lease
