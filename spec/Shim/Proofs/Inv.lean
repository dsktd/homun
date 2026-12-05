import Shim.Spec

/-! The invariant of every reachable state, used by (4) and (5). Agent-owned. -/

namespace Shim

/-- `l` numbered from `k + 1`: the shape of the ring. -/
def numbered (k : Nat) : List Delta → List (Nat × Delta)
  | [] => []
  | d :: l => (k + 1, d) :: numbered (k + 1) l

theorem numbered_append (k : Nat) (l : List Delta) (d : Delta) :
    numbered k (l ++ [d]) = numbered k l ++ [(k + l.length + 1, d)] := by
  induction l generalizing k with
  | nil => simp [numbered]
  | cons x l ih => simp [numbered, ih]; omega

theorem numbered_get {k : Nat} {l : List Delta} {p : Nat × Delta} (h : p ∈ numbered k l) :
    ∃ i, p.1 = k + i + 1 ∧ l[i]? = some p.2 := by
  induction l generalizing k with
  | nil => simp [numbered] at h
  | cons x l ih =>
    simp only [numbered, List.mem_cons] at h
    rcases h with rfl | h
    · exact ⟨0, by simp⟩
    · obtain ⟨i, h1, h2⟩ := ih h
      exact ⟨i + 1, by omega, by simpa using h2⟩

theorem numbered_filter_all {n k : Nat} (l : List Delta) (h : n ≤ k) :
    (numbered k l).filter (fun p => n < p.1) = numbered k l := by
  induction l generalizing k with
  | nil => simp [numbered]
  | cons x l ih =>
    have : n < k + 1 := by omega
    simp [numbered, this, ih (k := k + 1) (by omega)]

theorem numbered_filter {n k : Nat} (l : List Delta) (h : k ≤ n) :
    (numbered k l).filter (fun p => n < p.1) = numbered n (l.drop (n - k)) := by
  induction l generalizing k with
  | nil => simp [numbered]
  | cons x l ih =>
    by_cases hk : k = n
    · subst hk
      simpa using numbered_filter_all (x :: l) (Nat.le_refl k)
    · have h1 : ¬ n < k + 1 := by omega
      have h2 : n - k = (n - (k + 1)) + 1 := by omega
      simp [numbered, h1, h2, ih (k := k + 1) (by omega)]

structure HubInv (h : Hub) (base log : Doc) : Prop where
  doc : h.doc = base ++ log
  seq : h.seq = log.length
  ring : ∃ k, k ≤ log.length ∧ h.ring = numbered k (log.drop k)
  seen : ∀ n, n ≤ log.length → (h.epoch, n, base ++ log.take n) ∈ h.seen
  old : ∀ p ∈ h.seen, p.1 ≤ h.epoch

def RepInv (h : Hub) (base log : Doc) (r : Replica) : Prop :=
  match r.epoch with
  | none => r = .fresh
  | some e => (e, r.seq, r.doc) ∈ h.seen ∧
      (e = h.epoch → r.seq ≤ log.length ∧ r.doc = base ++ log.take r.seq)

/-- A line the hub may send in this state. -/
def Valid (h : Hub) (base log : Doc) : Line → Prop
  | .snapshot e n doc => e = h.epoch ∧ n = log.length ∧ doc = base ++ log
  | .delta e n d => e = h.epoch ∧ ∃ m, n = m + 1 ∧ log[m]? = some d
  | _ => True

theorem take_inv {h : Hub} {base log : Doc} {r r' : Replica} {l : Line} (hi : HubInv h base log)
    (hr : RepInv h base log r) (hv : Valid h base log l) (ht : take r l = some r') :
    RepInv h base log r' := by
  cases l with
  | snapshot e n doc =>
    simp only [take, Option.some.injEq] at ht
    subst ht
    obtain ⟨rfl, rfl, rfl⟩ := hv
    have := hi.seen log.length (Nat.le_refl _)
    simp_all [RepInv]
  | delta e n d =>
    obtain ⟨rfl, m, rfl, hm⟩ := hv
    simp only [take] at ht
    split at ht
    · simp at ht
    · rename_i he
      simp only [ne_eq, Decidable.not_not] at he
      split at ht
      · simp_all
      · split at ht
        · simp at ht
        · rename_i hn
          simp only [ne_eq, Decidable.not_not] at hn
          simp only [Option.some.injEq] at ht
          subst ht
          have hm' : m = r.seq := by omega
          subst hm'
          simp only [RepInv, he] at hr
          obtain ⟨_, hd⟩ := hr
          obtain ⟨_, hd⟩ := hd trivial
          have hlt : r.seq < log.length := by
            rcases Nat.lt_or_ge r.seq log.length with h | h
            · exact h
            · simp [List.getElem?_eq_none h] at hm
          have ht : log.take (r.seq + 1) = log.take r.seq ++ [d] := by
            rw [List.take_add_one, hm]; rfl
          have := hi.seen (r.seq + 1) hlt
          simp_all [RepInv]
          omega
  | ack => simp_all [take]
  | turn => simp_all [take]
  | error => simp_all [take]
  | notice k => simp_all [take]

theorem deliver_inv {h : Hub} {base log : Doc} {c : Client} {l : Line} (hi : HubInv h base log)
    (hr : RepInv h base log c.replica) (hv : Valid h base log l) :
    RepInv h base log (deliver shim c l).replica := by
  unfold deliver
  split
  · exact hr
  · rename_i caps out hs
    have hv' : Valid h base log out := by
      rcases send_out (c := c.caps) (l := l) hs with ⟨rfl, _⟩ | ⟨rfl, _⟩
      · exact hv
      · trivial
    split
    · rename_i r' ht
      exact take_inv hi hr hv' ht
    · exact hr
where
  send_out {c c' : Caps} {l out : Line} (h : shim.send c l = (c', some out)) :
      (out = l ∧ True) ∨ (out = .notice l.kind ∧ True) := by
    simp only [shim, send] at h
    split at h
    · simp at h; simp [h]
    · split at h
      · simp at h; simp [h]
      · simp at h

theorem deliverAll_inv {h : Hub} {base log : Doc} (hi : HubInv h base log) (ls : List Line)
    (hv : ∀ l ∈ ls, Valid h base log l) :
    ∀ c : Client, RepInv h base log c.replica →
      RepInv h base log (ls.foldl (deliver shim) c).replica := by
  induction ls with
  | nil => intro c hr; exact hr
  | cons l ls ih =>
    intro c hr
    exact ih (fun l h => hv l (by simp [h])) _ (deliver_inv hi hr (hv l (by simp)))

theorem catchUp_valid {h : Hub} {base log : Doc} (hi : HubInv h base log)
    (since : Option (Nat × Nat)) : ∀ l ∈ catchUp h since, Valid h base log l := by
  have hs : Valid h base log h.snapshot := ⟨rfl, hi.seq, hi.doc⟩
  intro l hl
  unfold catchUp at hl
  split at hl
  · simp at hl; subst hl; exact hs
  · split at hl
    · simp only [List.mem_map, List.mem_filter] at hl
      obtain ⟨p, ⟨hp, _⟩, rfl⟩ := hl
      obtain ⟨k, _, hk⟩ := hi.ring
      rw [hk] at hp
      obtain ⟨i, h1, h2⟩ := numbered_get hp
      exact ⟨rfl, k + i, by omega, by simpa using h2⟩
    · simp at hl; subst hl; exact hs

/-- The invariant: the hub's history is consistent and the replica holds a part of it. -/
def Inv (s : Sys) : Prop :=
  ∃ base log, HubInv s.hub base log ∧ RepInv s.hub base log s.client.replica

theorem push_inv {h : Hub} {base log : Doc} (d : Delta) (hi : HubInv h base log) :
    HubInv (push h d).1 base (log ++ [d]) ∧ Valid (push h d).1 base (log ++ [d]) (push h d).2 ∧
      ∀ r, RepInv h base log r → RepInv (push h d).1 base (log ++ [d]) r := by
  obtain ⟨k, hk, hring⟩ := hi.ring
  refine ⟨⟨?_, ?_, ?_, ?_, ?_⟩, ?_, ?_⟩
  · simp [push, hi.doc]
  · simp [push, hi.seq]
  · have hpush : h.ring ++ [(h.seq + 1, d)] = numbered k ((log ++ [d]).drop k) := by
      rw [hring, List.drop_append_of_le_length hk, numbered_append, hi.seq]
      simp; omega
    simp only [push]
    split
    · rename_i hlen
      refine ⟨k + 1, ?_, ?_⟩
      · have : k < (log ++ [d]).length := by
          rcases Nat.lt_or_ge k (log ++ [d]).length with h | h
          · exact h
          · rw [hpush, List.drop_of_length_le h] at hlen; simp [numbered] at hlen
        simp at this ⊢; omega
      · rw [hpush]
        have : (log ++ [d]).drop (k + 1) = ((log ++ [d]).drop k).tail := by simp
        rw [this]
        cases (log ++ [d]).drop k <;> simp [numbered]
    · exact ⟨k, by simp; omega, hpush⟩
  · intro n hn
    simp only [push, List.mem_cons]
    by_cases hlast : n = log.length + 1
    · left; subst hlast
      have : (log ++ [d]).take (log.length + 1) = log ++ [d] := List.take_of_length_le (by simp)
      simp [hi.seq, hi.doc, this]
    · right
      have hn' : n ≤ log.length := by simp at hn; omega
      rw [List.take_append_of_le_length hn']
      exact hi.seen n hn'
  · intro p hp
    simp only [push, List.mem_cons] at hp
    rcases hp with rfl | hp
    · simp [push]
    · exact hi.old p hp
  · exact ⟨rfl, log.length, by simp [hi.seq], by simp⟩
  · intro r hr
    unfold RepInv at hr ⊢
    split
    · simp_all
    · rename_i e he
      simp only [he] at hr
      refine ⟨by simp [push, hr.1], fun hep => ?_⟩
      obtain ⟨h1, h2⟩ := hr.2 hep
      exact ⟨by simp; omega, by rw [List.take_append_of_le_length h1]; exact h2⟩

theorem restart_inv {h : Hub} {base log : Doc} (ds : List Delta) (hi : HubInv h base log) :
    HubInv (restart h ds) (h.doc ++ ds) [] ∧
      Valid (restart h ds) (h.doc ++ ds) [] (restart h ds).snapshot ∧
      ∀ r, RepInv h base log r → RepInv (restart h ds) (h.doc ++ ds) [] r := by
  refine ⟨⟨by simp [restart], rfl, ⟨0, by simp, rfl⟩, ?_, ?_⟩, ⟨rfl, rfl, by simp [restart]⟩, ?_⟩
  · intro n hn
    have : n = 0 := by simpa using hn
    simp [restart, this]
  · intro p hp
    simp only [restart, List.mem_cons] at hp
    rcases hp with rfl | hp
    · simp [restart]
    · have := hi.old p hp
      simp only [restart]; omega
  · intro r hr
    unfold RepInv at hr ⊢
    split
    · simp_all
    · rename_i e he
      simp only [he] at hr
      refine ⟨by simp [restart, hr.1], fun hep => ?_⟩
      have := hi.old _ hr.1
      simp only [restart] at hep
      omega

theorem step_inv {s : Sys} (st : Step) (hs : Inv s) : Inv (step shim s st) := by
  obtain ⟨base, log, hi, hr⟩ := hs
  cases st with
  | feed d =>
    obtain ⟨h1, h2, h3⟩ := push_inv d hi
    refine ⟨base, log ++ [d], h1, ?_⟩
    simp only [step, shim]
    split
    · exact deliver_inv h1 (h3 _ hr) h2
    · exact h3 _ hr
  | restart ds =>
    obtain ⟨h1, h2, h3⟩ := restart_inv ds hi
    refine ⟨_, _, h1, ?_⟩
    simp only [step]
    split
    · exact deliver_inv h1 (h3 _ hr) h2
    · exact h3 _ hr
  | hello kinds since =>
    exact ⟨base, log, hi, deliverAll_inv hi _ (catchUp_valid hi since) _ hr⟩
  | snapshot =>
    refine ⟨base, log, hi, ?_⟩
    simp only [step]
    split
    · exact deliver_inv hi hr ⟨rfl, hi.seq, hi.doc⟩
    · exact hr

theorem init_inv (ringSize : Nat) : Inv (.init ringSize) :=
  ⟨header, [], ⟨rfl, rfl, ⟨0, by simp, rfl⟩, by intro n hn; simp_all [Hub.init, Sys.init],
    by simp [Hub.init, Sys.init]⟩, rfl⟩

theorem run_inv (ringSize : Nat) (steps : List Step) : Inv (run shim ringSize steps) := by
  unfold run
  generalize hs : Sys.init ringSize = s
  have h : Inv s := hs ▸ init_inv ringSize
  clear hs
  induction steps generalizing s with
  | nil => exact h
  | cons st steps ih => exact ih _ (step_inv st h)

end Shim
