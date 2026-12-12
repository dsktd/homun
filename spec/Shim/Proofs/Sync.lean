import Shim.Proofs.Inv

/-! Proofs of (3), (4) and (5). Agent-owned. -/

namespace Shim

theorem delta_listed {c : Caps} (hk : TakesDeltas c) (e n : Nat) (d : Delta) :
    c.listed (Line.delta e n d).kind := by
  apply hk
  cases d with
  | mk op val => cases op <;> simp [Line.kind, Kind.delta, deltaKinds]

/-- A client that takes deltas applies the next one of its epoch. -/
theorem deliver_delta {c : Client} {e : Nat} (d : Delta) (he : c.replica.epoch = some e)
    (hk : TakesDeltas c.caps) :
    deliver shim c (.delta e (c.replica.seq + 1) d) =
      { c with replica := ⟨some e, c.replica.seq + 1, c.replica.doc ++ [d]⟩ } := by
  have hl := delta_listed hk e (c.replica.seq + 1) d
  have hs : ¬ c.replica.seq + 1 ≤ c.replica.seq := by omega
  simp [deliver, shim, send, hl, take, he, hs]

theorem deliver_deltas (e : Nat) (l : List Delta) :
    ∀ (c : Client) (n : Nat), c.replica.epoch = some e → c.replica.seq = n → TakesDeltas c.caps →
      ((numbered n l).map fun p => Line.delta e p.1 p.2).foldl (deliver shim) c =
        { c with replica := ⟨some e, n + l.length, c.replica.doc ++ l⟩ } := by
  induction l with
  | nil =>
    intro c n he hn _
    cases c with
    | mk caps joined r gaps => cases r; simp_all [numbered]
  | cons d l ih =>
    intro c n he hn hk
    subst hn
    simp only [numbered, List.map_cons, List.foldl_cons]
    rw [deliver_delta d he hk]
    have := ih { c with replica := ⟨some e, c.replica.seq + 1, c.replica.doc ++ [d]⟩ }
      (c.replica.seq + 1) rfl rfl hk
    rw [this]
    simp
    omega

theorem feedKeepsSynced : FeedKeepsSynced shim := by
  intro s hj hsnap hk ⟨he, hn, hd⟩
  refine ⟨fun d => ?_, fun ds => ?_⟩
  · have := deliver_delta d he hk
    rw [hn] at this
    have hp : shim.push = push := rfl
    simp [step, hp, push, hj, Synced, this, hd]
  · have : s.client.caps.listed (Line.snapshot (s.hub.epoch + 1) 0 (s.hub.doc ++ ds)).kind := hsnap
    simp [step, hj, Synced, deliver, shim, send, this, take, Hub.snapshot, restart]

theorem catchUpSyncs : CatchUpSyncs shim := by
  intro ringSize steps kinds e n hc he hin hk
  obtain ⟨base, log, hi, hr⟩ := run_inv ringSize steps
  generalize run shim ringSize steps = s at *
  obtain ⟨k, hkl, hring⟩ := hi.ring
  have hre : s.client.replica.epoch = some e ∧ s.client.replica.seq = n := by
    simp only [Replica.cursor] at hc
    cases h : s.client.replica.epoch <;> simp_all
  obtain ⟨hre, hrn⟩ := hre
  simp only [RepInv, hre] at hr
  obtain ⟨hnl, hdoc⟩ := hr.2 he
  rw [hrn] at hnl hdoc
  have hkn : k ≤ n := by
    rcases hin with h | ⟨d, hd⟩
    · have := hi.seq; omega
    · rw [hring] at hd
      obtain ⟨i, h1, _⟩ := numbered_get hd
      simp at h1; omega
  have hcond : e = s.hub.epoch ∧ n ≤ s.hub.seq ∧
      (n = s.hub.seq ∨ s.hub.ring.head?.any fun first => first.1 ≤ n + 1) := by
    refine ⟨he, by rw [hi.seq]; exact hnl, ?_⟩
    rcases Nat.lt_or_ge n log.length with h | h
    · right
      rw [hring]
      have : k < log.length := by omega
      cases hdrop : log.drop k with
      | nil => simp at hdrop; omega
      | cons x t => simp [numbered]; omega
    · left; rw [hi.seq]; omega
  have hlines : catchUp s.hub (some (e, n)) =
      (numbered n (log.drop n)).map fun p => Line.delta e p.1 p.2 := by
    simp only [catchUp, hcond, and_self, ite_true]
    rw [hring, numbered_filter _ hkn, List.drop_drop, ← he]
    congr 3; omega
  have hc : shim.catchUp = catchUp := rfl
  simp only [step, hc, hlines]
  rw [deliver_deltas e (log.drop n) { s.client with caps := hello kinds, joined := true } n hre hrn hk]
  refine ⟨by simp [he], by simp [hi.seq]; omega, ?_⟩
  simp [hdoc, hi.doc]

theorem noSilentDivergence : NoSilentDivergence shim := by
  intro ringSize steps
  obtain ⟨base, log, _, hr⟩ := run_inv ringSize steps
  unfold Faithful
  unfold RepInv at hr
  split <;> simp_all

end Shim
