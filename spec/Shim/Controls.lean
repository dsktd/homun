import Shim.Spec

/-!
# Controls

Each statement of `Spec.lean` is refuted here of a shim with one part broken, so a statement that
would hold of anything shows up. (5) has no invented variant: its control is the shim as it was
before delta lines carried their epoch.
-/

namespace Shim.Control

instance (s : Sys) : Decidable (Synced s) := by unfold Synced; infer_instance
instance (c : Caps) : Decidable (TakesDeltas c) := by unfold TakesDeltas; infer_instance
instance (s : Sys) : Decidable (Faithful s) := by unfold Faithful; split <;> infer_instance

/-- Sends every line, listed or not. -/
def sendAnything (c : Caps) (l : Line) : Caps × Option Line := (c, some l)

theorem sendsOnlyListed : ¬ SendsOnlyListed { shim with send := sendAnything } :=
  fun h => absurd (h (hello (some [])) .ack _ _ rfl) (by decide)

/-- Forgets that it told the client. -/
def sendForgetful (c : Caps) (l : Line) : Caps × Option Line := (c, (send c l).2)

theorem noticesOnce : ¬ NoticesOnce { shim with send := sendForgetful } :=
  fun h => absurd (h (some []) [.ack, .ack] .ack (by decide)) (by decide)

/-- Numbers the line with the `seq` before the delta. -/
def pushStale (h : Hub) (d : Delta) : Hub × Line := ((push h d).1, .delta h.epoch h.seq d)

theorem feedKeepsSynced : ¬ FeedKeepsSynced { shim with push := pushStale } :=
  fun h => absurd
    ((h (run shim 4 [.hello none none]) (by decide) (by decide) (by decide) (by decide)).1 ⟨.set, 1⟩)
    (by decide)

/-- Leaves out the first delta after the cursor. -/
def catchUpSkips (h : Hub) : Option (Nat × Nat) → List Line
  | some (e, n) =>
    (catchUp h (some (e, n))).filter fun l => match l with
      | .delta _ m _ => n + 1 < m
      | _ => true
  | none => catchUp h none

/-- A client that took the snapshot but not the next delta, then lists the deltas and asks from its cursor. -/
theorem catchUpSyncs : ¬ CatchUpSyncs { shim with catchUp := catchUpSkips } :=
  fun h => absurd
    (h 4 [.hello (some [.snapshot]) none, .feed ⟨.set, 1⟩] (some deltaKinds) 0 0
      (by decide) (by decide) (Or.inr ⟨⟨.set, 1⟩, by decide⟩) (by decide))
    (by decide)

/-- The trace of tracker item 325: a client in sync says `hello` again without `snapshot`, the
session restarts (it gets a notice, no snapshot), and the first delta of the new epoch has the
`seq` it expects, so it is applied to the old document without an error. -/
def divergence : List Step :=
  [.hello none none, .hello (some deltaKinds) (some (0, 0)), .restart [⟨.set, 1⟩], .feed ⟨.add, 2⟩]

theorem noSilentDivergence : ¬ NoSilentDivergence shimNoEpoch :=
  fun h => absurd (h 4 divergence) (by decide)

/-- The same trace is caught now: the delta is refused, which is the client's signal to resync. -/
theorem divergence_caught :
    (run shim 4 divergence).client.gaps = 1 ∧ Faithful (run shim 4 divergence) := by decide

end Shim.Control
