import Lease.Proofs.Inv
import Lease.Controls

/-! The two facts the gate asks the axioms of (`bin/neom-spec`). -/

namespace Lease

/-- The lease keeps every promise of `Spec.lean`. -/
theorem verified : OneHolder lease ∧ HolderNamed lease ∧ Takes lease :=
  ⟨oneHolder, holderNamed, takes⟩

/-- Every promise fails of a broken lease: (1) and (2) of the lease as it was. -/
theorem controls :
    ¬ OneHolder leaseOld ∧ ¬ OneHolder Control.leaseNoLock ∧ ¬ HolderNamed leaseOld ∧
      ¬ Takes Control.leaseStuck :=
  ⟨Control.oneHolder, Control.oneHolder_noLock, Control.holderNamed, Control.takes⟩

end Lease
