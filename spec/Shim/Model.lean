/-!
# The session shim, as a model

An executable model of what the daemon's `session/caps.rs` (the filter of a client's kinds) and
`session/shim.rs` (the hub's cursor, ring and restart; `Replica::take`) do. Names follow the Rust.

What is left out, on purpose: the document's content (a document is the list of the deltas applied
to it), pruning and `blocks_base`, input ops and their acks, a full queue (the hub closes that
client, which then reconnects), and the wire text. An epoch is a counter here and a fresh UUID there.
One client is modelled: the hub never reads a client, so several clients are several runs.
-/

namespace Shim

/-! ## caps.rs -/

inductive Kind where
  | snapshot | deltaSet | deltaAppend | deltaAdd | deltaRemove | ack | turn | error | notice
  deriving DecidableEq, Repr

inductive Level where
  | base | essential | optional
  deriving DecidableEq, Repr

def Kind.level : Kind → Level
  | .error | .notice => .base
  | .turn => .optional
  | _ => .essential

inductive Op where
  | set | append | add | remove
  deriving DecidableEq, Repr

/-- One change to the document. `val` stands for its path and value. -/
structure Delta where
  op : Op
  val : Nat
  deriving DecidableEq, Repr

def Kind.delta : Op → Kind
  | .set => .deltaSet
  | .append => .deltaAppend
  | .add => .deltaAdd
  | .remove => .deltaRemove

/-- A document: the deltas applied to it, oldest first. -/
abbrev Doc := List Delta

/-- A line on the wire. A delta carries the epoch its `seq` counts in. -/
inductive Line where
  | snapshot (epoch seq : Nat) (doc : Doc)
  | delta (epoch seq : Nat) (d : Delta)
  | ack
  | turn
  | error
  | notice (about : Kind)
  deriving DecidableEq, Repr

def Line.kind : Line → Kind
  | .snapshot .. => .snapshot
  | .delta _ _ d => .delta d.op
  | .ack => .ack
  | .turn => .turn
  | .error => .error
  | .notice _ => .notice

/-- `Caps`: the kinds of the client's last `hello` (`none`: it named none) and the kinds it was
told about. -/
structure Caps where
  kinds : Option (List Kind)
  noticed : List Kind
  deriving DecidableEq, Repr

/-- `Out::hello`. -/
def hello (kinds : Option (List Kind)) : Caps := ⟨kinds, []⟩

def Caps.listed (c : Caps) (k : Kind) : Prop :=
  match c.kinds with
  | none => True
  | some ks => k ∈ ks

instance (c : Caps) (k : Kind) : Decidable (c.listed k) := by
  unfold Caps.listed; split <;> infer_instance

/-- `Out::send`: the line, the notice (once for an essential kind), or nothing. -/
def send (c : Caps) (l : Line) : Caps × Option Line :=
  if c.listed l.kind ∨ l.kind.level = .base then (c, some l)
  else if l.kind.level = .essential ∧ l.kind ∉ c.noticed then
    ({ c with noticed := l.kind :: c.noticed }, some (.notice l.kind))
  else (c, none)

/-! ## shim.rs: the hub -/

structure Hub where
  epoch : Nat
  seq : Nat
  doc : Doc
  /-- The last deltas, each with its `seq`. -/
  ring : List (Nat × Delta)
  ringSize : Nat
  /-- Not in the Rust: every (epoch, seq, document) the hub has stood at, for `Faithful`. -/
  seen : List (Nat × Nat × Doc)
  deriving DecidableEq, Repr

/-- `State::new` writes a header (role, epoch, start) that a replica's `State::default` lacks. -/
def header : Doc := [⟨.set, 0⟩]

def Hub.init (ringSize : Nat) : Hub :=
  { epoch := 0, seq := 0, doc := header, ring := [], ringSize, seen := [(0, 0, header)] }

/-- `Inner::snapshot`. -/
def Hub.snapshot (h : Hub) : Line := .snapshot h.epoch h.seq h.doc

/-- The loop body of `Hub::feed`: one delta gets the next `seq`, enters the ring and is sent. -/
def push (h : Hub) (d : Delta) : Hub × Line :=
  let seq := h.seq + 1
  let ring := h.ring ++ [(seq, d)]
  let ring := if ring.length > h.ringSize then ring.tail else ring
  let doc := h.doc ++ [d]
  ({ h with seq, doc, ring, seen := (h.epoch, seq, doc) :: h.seen }, .delta h.epoch seq d)

/-- `Hub::feed` of a `shim_restart`: the fold changes the document (`ds`, sent to nobody), the
epoch is new, `seq` is 0, the ring is empty, and every client is sent a snapshot. -/
def restart (h : Hub) (ds : List Delta) : Hub :=
  let doc := h.doc ++ ds
  { h with epoch := h.epoch + 1, seq := 0, doc, ring := [], seen := (h.epoch + 1, 0, doc) :: h.seen }

/-- `Inner::catch_up`: the deltas after the cursor `since` when the ring still holds them, else a
snapshot. -/
def catchUp (h : Hub) : Option (Nat × Nat) → List Line
  | none => [h.snapshot]
  | some (e, n) =>
    if e = h.epoch ∧ n ≤ h.seq ∧ (n = h.seq ∨ h.ring.head?.any fun first => first.1 ≤ n + 1)
    then (h.ring.filter fun p => n < p.1).map fun p => .delta h.epoch p.1 p.2
    else [h.snapshot]

/-! ## shim.rs: the replica -/

structure Replica where
  /-- `none`: it has taken no snapshot yet. -/
  epoch : Option Nat
  seq : Nat
  doc : Doc
  deriving DecidableEq, Repr

/-- `Replica::default`. -/
def Replica.fresh : Replica := ⟨none, 0, []⟩

def Replica.cursor (r : Replica) : Option (Nat × Nat) := r.epoch.map fun e => (e, r.seq)

/-- `Replica::take`. `none` is its `Err`: the client must resync. -/
def take (r : Replica) : Line → Option Replica
  | .snapshot e n doc => some ⟨some e, n, doc⟩
  | .delta e n d =>
    if r.epoch ≠ some e then none
    else if n ≤ r.seq then some r
    else if n ≠ r.seq + 1 then none
    else some { r with seq := n, doc := r.doc ++ [d] }
  | _ => some r

/-- `Replica::take` before delta lines carried their epoch: the epoch is not looked at. -/
def takeNoEpoch (r : Replica) : Line → Option Replica
  | .delta _ n d =>
    if n ≤ r.seq then some r
    else if n ≠ r.seq + 1 then none
    else some { r with seq := n, doc := r.doc ++ [d] }
  | l => take r l

/-! ## The whole: a hub and one client -/

structure Client where
  caps : Caps
  /-- It said `hello`: the hub broadcasts to it. -/
  joined : Bool
  replica : Replica
  /-- How often `take` answered `Err`. -/
  gaps : Nat
  deriving DecidableEq, Repr

structure Sys where
  hub : Hub
  client : Client
  deriving DecidableEq, Repr

def Sys.init (ringSize : Nat) : Sys := ⟨.init ringSize, ⟨hello none, false, .fresh, 0⟩⟩

/-- The parts a variant of the shim may swap (`Controls.lean` swaps each for a broken one). -/
structure Impl where
  send : Caps → Line → Caps × Option Line
  push : Hub → Delta → Hub × Line
  catchUp : Hub → Option (Nat × Nat) → List Line
  take : Replica → Line → Option Replica

/-- The shim as it is. -/
def shim : Impl := ⟨send, push, catchUp, take⟩

/-- The shim before delta lines carried their epoch. -/
def shimNoEpoch : Impl := { shim with take := takeNoEpoch }

/-- One line from the hub to the client: through its filter, then into its replica. -/
def deliver (I : Impl) (c : Client) (l : Line) : Client :=
  match I.send c.caps l with
  | (caps, none) => { c with caps }
  | (caps, some out) =>
    match I.take c.replica out with
    | some replica => { c with caps, replica }
    | none => { c with caps, gaps := c.gaps + 1 }

inductive Step where
  /-- The fold made one delta. An event of the stream is one such step per delta. -/
  | feed (d : Delta)
  | restart (ds : List Delta)
  /-- `{"op":"hello","kinds","since"}`. -/
  | hello (kinds : Option (List Kind)) (since : Option (Nat × Nat))
  /-- `{"op":"snapshot"}`. -/
  | snapshot
  deriving DecidableEq, Repr

def step (I : Impl) (s : Sys) : Step → Sys
  | .feed d =>
    let (hub, line) := I.push s.hub d
    ⟨hub, if s.client.joined then deliver I s.client line else s.client⟩
  | .restart ds =>
    let hub := restart s.hub ds
    ⟨hub, if s.client.joined then deliver I s.client hub.snapshot else s.client⟩
  | .hello kinds since =>
    let c := { s.client with caps := hello kinds, joined := true }
    ⟨s.hub, (I.catchUp s.hub since).foldl (deliver I) c⟩
  | .snapshot =>
    ⟨s.hub, if s.client.joined then deliver I s.client s.hub.snapshot else s.client⟩

def run (I : Impl) (ringSize : Nat) (steps : List Step) : Sys :=
  steps.foldl (step I) (.init ringSize)

end Shim
