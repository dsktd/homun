import Shim.Proofs.Send
import Shim.Proofs.Sync
import Shim.Controls

/-! The two facts the gate asks the axioms of (`bin/neom-spec`). -/

namespace Shim

/-- The shim keeps every promise of `Spec.lean`. -/
theorem verified :
    SendsOnlyListed shim ∧ NoticesOnce shim ∧ FeedKeepsSynced shim ∧ CatchUpSyncs shim ∧
      NoSilentDivergence shim :=
  ⟨sendsOnlyListed, noticesOnce, feedKeepsSynced, catchUpSyncs, noSilentDivergence⟩

/-- Every promise fails of its broken variant. -/
theorem controls :
    ¬ SendsOnlyListed { shim with send := Control.sendAnything } ∧
      ¬ NoticesOnce { shim with send := Control.sendForgetful } ∧
      ¬ FeedKeepsSynced { shim with push := Control.pushStale } ∧
      ¬ CatchUpSyncs { shim with catchUp := Control.catchUpSkips } ∧
      ¬ NoSilentDivergence shimNoEpoch :=
  ⟨Control.sendsOnlyListed, Control.noticesOnce, Control.feedKeepsSynced, Control.catchUpSyncs,
    Control.noSilentDivergence⟩

end Shim
