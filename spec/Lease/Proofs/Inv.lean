import Lease.Spec

/-! The invariant of the lease as it is, and the three promises from it. -/

namespace Lease

/-- The process has the lock. -/
def InCs : Pc → Prop
  | .look _ | .link _ | .replace _ | .remove _ | .unlock => True
  | _ => False

structure Inv (s : Sys) : Prop where
  named : ∀ h, s.believes h = true → s.file = some h
  fresh : s.stale = true → ∀ h, s.believes h = false
  owner : ∀ p, InCs (s.pc p) → s.lock = some p
  held : ∀ p, s.lock = some p → InCs (s.pc p)
  link : ∀ p h, s.pc p = .link h → s.file = none
  replace : ∀ p h, s.pc p = .replace h → ∀ g, s.believes g = true → g = h
  remove : ∀ p h, s.pc p = .remove h → s.file = some h

theorem inv_init : Inv init := by
  constructor <;> simp [init, InCs]

theorem inv_step (s : Sys) (e : Event) (h : Inv s) : Inv (step lease s e) := by
  obtain ⟨named, fresh, owner, held, link, replace, remove⟩ := h
  cases e with
  | start p op =>
    simp only [step, lease]
    split
    · constructor <;> simp only [Sys.at] <;> grind [InCs]
    · exact ⟨named, fresh, owner, held, link, replace, remove⟩
  | expire =>
    simp only [step]
    split
    · exact ⟨named, fresh, owner, held, link, replace, remove⟩
    · constructor <;> simp only [Sys.believe] <;> grind
  | run p =>
    simp only [step, lease, stepLocked]
    split <;> (try split) <;> (try split) <;>
      first
      | exact ⟨named, fresh, owner, held, link, replace, remove⟩
      | (constructor <;> simp only [Sys.at, Sys.believe, Sys.write, Sys.erase] <;> grind [InCs])

theorem inv_run (es : List Event) : Inv (run lease es) := by
  suffices ∀ s, Inv s → Inv (runFrom lease s es) from this init inv_init
  induction es with
  | nil => exact fun _ h => h
  | cons e es ih => exact fun s h => ih _ (inv_step s e h)

theorem holderNamed : HolderNamed lease := fun es => (inv_run es).named

theorem oneHolder : OneHolder lease := fun es a b ha hb => by
  have := (inv_run es).named a ha
  have := (inv_run es).named b hb
  grind

theorem takes : Takes lease := by
  intro es p h idle free
  have inv := inv_run es
  generalize run lease es = s at *
  have nolock : s.lock = none := by
    cases hl : s.lock with
    | none => rfl
    | some q => exact absurd (inv.held q hl) (by simp [idle q, InCs])
  rcases hf : s.file with _ | g
  · simp [whole, runFrom, step, lease, stepLocked, Sys.at, Sys.write, Sys.believe, idle p, nolock, hf]
  · have void : g = h ∨ s.stale = true := by grind
    simp [whole, runFrom, step, lease, stepLocked, Sys.at, Sys.write, Sys.believe, idle p, nolock,
      hf, void]
