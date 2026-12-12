import Shim.Model

/-!
# What the shim promises

The only file a person has to review. Each statement takes the shim as a parameter, so
`Proofs/` proves it of `shim` and `Controls.lean` refutes it of a broken variant.
A change here needs a commit whose message has a line `Spec-change: <why>`.
-/

namespace Shim

/-- The replica is at the hub's cursor with the hub's document. -/
def Synced (s : Sys) : Prop :=
  s.client.replica.epoch = some s.hub.epoch ∧ s.client.replica.seq = s.hub.seq ∧
    s.client.replica.doc = s.hub.doc

/-- The replica holds a document the hub stood at, under that cursor; or it holds nothing yet. -/
def Faithful (s : Sys) : Prop :=
  match s.client.replica.epoch with
  | none => s.client.replica = .fresh
  | some e => (e, s.client.replica.seq, s.client.replica.doc) ∈ s.hub.seen

def deltaKinds : List Kind := [.deltaSet, .deltaAppend, .deltaAdd, .deltaRemove]

/-- The client listed the four delta kinds (or no kinds at all). -/
def TakesDeltas (c : Caps) : Prop := ∀ k ∈ deltaKinds, c.listed k

/-- The delta after `n` is still in the ring, or there is none. -/
def InRing (h : Hub) (n : Nat) : Prop := n = h.seq ∨ ∃ d, (n + 1, d) ∈ h.ring

/-- (1) A client is sent only kinds it listed, or base kinds. -/
def SendsOnlyListed (I : Impl) : Prop :=
  ∀ c l c' out, I.send c l = (c', some out) → c.listed out.kind ∨ out.kind.level = .base

/-- What the client is sent of `ls`, in order. -/
def sendAll (I : Impl) (c : Caps) : List Line → List Line
  | [] => []
  | l :: ls => (I.send c l).2.toList ++ sendAll I (I.send c l).1 ls

/-- (2) After a `hello`, a client is sent at most one notice about a kind, whatever the hub sends
(the hub's own lines are never notices: only `send` makes one). -/
def NoticesOnce (I : Impl) : Prop :=
  ∀ kinds ls k, (∀ l ∈ ls, l.kind ≠ .notice) →
    (sendAll I (hello kinds) ls).count (.notice k) ≤ 1

/-- (3) A joined client that is in sync and takes snapshots and deltas is in sync after any event. -/
def FeedKeepsSynced (I : Impl) : Prop :=
  ∀ s, s.client.joined = true → s.client.caps.listed .snapshot → TakesDeltas s.client.caps →
    Synced s →
    (∀ d, Synced (step I s (.feed d))) ∧ (∀ ds, Synced (step I s (.restart ds)))

/-- (4) In any state the shim can reach, a client whose cursor is in the hub's epoch and still in
the ring is in sync after a `hello` with that cursor, from deltas alone. -/
def CatchUpSyncs (I : Impl) : Prop :=
  ∀ ringSize steps kinds e n,
    (run I ringSize steps).client.replica.cursor = some (e, n) →
    e = (run I ringSize steps).hub.epoch → InRing (run I ringSize steps).hub n →
    TakesDeltas (hello kinds) →
    Synced (step I (run I ringSize steps) (.hello kinds (some (e, n))))

/-- (5) No silent divergence: in any state the shim can reach, whatever the client listed or
asked, its replica is faithful. -/
def NoSilentDivergence (I : Impl) : Prop :=
  ∀ ringSize steps, Faithful (run I ringSize steps)

end Shim
