import Shim.Spec

/-! Proofs of (1) and (2). Agent-owned: only `Spec.lean` needs a reader. -/

namespace Shim

/-- What `send` hands on is the line itself or a notice about its kind. -/
theorem send_out {c c' : Caps} {l out : Line} (h : send c l = (c', some out)) :
    (out = l ∧ c' = c ∧ (c.listed l.kind ∨ l.kind.level = .base)) ∨
      (out = .notice l.kind ∧ ¬ c.listed l.kind ∧ l.kind ∉ c.noticed ∧
        c' = { c with noticed := l.kind :: c.noticed }) := by
  unfold send at h
  split at h
  · simp at h; grind
  · split at h
    · simp at h; grind
    · simp at h

theorem sendsOnlyListed : SendsOnlyListed shim := by
  intro c l c' out h
  rcases send_out h with ⟨rfl, _, h⟩ | ⟨rfl, _⟩
  · exact h
  · exact Or.inr rfl

/-- `send` keeps the list of kinds, and what it told the client about stays told. -/
theorem send_caps (c : Caps) (l : Line) :
    (send c l).1.kinds = c.kinds ∧ ∀ k ∈ c.noticed, k ∈ (send c l).1.noticed := by
  unfold send; split
  · simp
  · split <;> simp_all

theorem count_notice (k : Kind) (ls : List Line) (hl : ∀ l ∈ ls, l.kind ≠ .notice) :
    ∀ c : Caps, (sendAll shim c ls).count (.notice k) ≤ 1 ∧
      (k ∈ c.noticed → (sendAll shim c ls).count (.notice k) = 0) := by
  induction ls with
  | nil => intro c; simp [sendAll]
  | cons l ls ih =>
    intro c
    have hk : l.kind ≠ .notice := hl l (by simp)
    have ih' := ih (fun l h => hl l (by simp [h])) (send c l).1
    have hc := send_caps c l
    simp only [sendAll, shim, List.count_append]
    simp only [shim] at ih'
    cases hs : send c l with
    | mk c' out =>
      rw [hs] at ih' hc
      cases out with
      | none => simp; grind
      | some out =>
        rcases send_out hs with ⟨rfl, rfl, _⟩ | ⟨rfl, _, hn, rfl⟩
        · have : out ≠ .notice k := by intro h; subst h; exact hk rfl
          simp [this]; grind
        · by_cases h : l.kind = k
          · subst h
            have := ih'.2 (by simp)
            simp; grind
          · have : Line.notice l.kind ≠ .notice k := by simp [h]
            simp [this]; grind

theorem noticesOnce : NoticesOnce shim := by
  intro kinds ls k hl
  exact (count_notice k ls hl (hello kinds)).1

end Shim
