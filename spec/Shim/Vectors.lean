import Shim.Spec
import Shim.Controls

/-!
# Test vectors

`lake env lean --run Shim/Vectors.lean` prints `tests/contract/shim-traces.json`: traces of the
model with every line each client is sent and where its replica ends. The daemon's test
`the_traces_of_the_lean_model_replay_through_the_hub` replays them through the real hub, so the
model the theorems are about is checked against the code. `bin/neom-spec` fails when the file is
not what this prints.
-/

namespace Shim.Vectors

/-- The deltas the fold makes of a named event (the Rust test knows its stream lines and checks
this list). They depend on what came before: `turn` starts a turn, the others need one running
(a restart leaves one), `text` and `end` an open block. -/
def events : List (String × List Op) :=
  [("turn", [.add, .set, .add]),
   ("note", [.add]),
   ("open", [.set, .add, .set, .set, .set, .set]),
   ("text", [.append, .set, .set]),
   ("end", [.set, .set, .set, .set, .set, .set, .set, .set])]

inductive Since where
  | none
  /-- The cursor the client's replica stands at. -/
  | cursor
  | at (epoch seq : Nat)

inductive Act where
  | feed (event : String)
  | restart
  | hello (client : Nat) (kinds : Option (List Kind)) (since : Since)
  | snapshot (client : Nat)

structure Trace where
  name : String
  ring : Nat
  clients : Nat
  acts : List Act

def all : List Kind := [.snapshot, .deltaSet, .deltaAppend, .deltaAdd, .deltaRemove, .ack]

def traces : List Trace :=
  [{ name := "two clients follow a turn and a restart", ring := 8, clients := 2,
     acts := [.hello 0 none .none, .feed "turn", .hello 1 (some all) .none, .feed "note", .feed "open",
       .feed "text", .feed "text", .feed "end", .restart, .feed "open", .feed "text"] },
   { name := "a cursor still in the ring is caught up with deltas", ring := 8, clients := 2,
     acts := [.hello 0 (some [.snapshot]) .none, .hello 1 none .none, .feed "turn", .feed "note",
       .hello 0 (some deltaKinds) .cursor, .hello 1 none (.at 0 1), .feed "note"] },
   { name := "the edge of the ring, a cursor past the end and another epoch", ring := 2, clients := 3,
     acts := [.hello 0 (some [.snapshot]) .none, .feed "turn", .feed "note", .feed "note",
       .hello 0 (some all) .cursor, .hello 1 none (.at 0 3), .hello 2 none (.at 0 2),
       .hello 1 none (.at 0 99), .hello 2 none (.at 5 0), .restart, .hello 1 none (.at 0 0),
       .feed "note"] },
   { name := "a kind that is not listed is a notice once, a gap, and a resync", ring := 8, clients := 1,
     acts := [.hello 0 (some [.snapshot, .deltaSet, .deltaAppend, .deltaRemove, .ack]) .none,
       .feed "turn", .feed "note", .snapshot 0, .feed "open", .feed "text",
       .hello 0 (some [.snapshot, .deltaSet, .deltaAppend, .deltaRemove]) .cursor, .feed "note",
       .snapshot 0, .feed "text"] },
   { name := "no snapshot listed: the deltas of a new epoch are refused (tracker 325)", ring := 8,
     clients := 2,
     acts := [.hello 0 none .none, .hello 1 none .none, .hello 0 (some deltaKinds) .cursor, .restart,
       .feed "open", .feed "note"] },
   { name := "a client that lists nothing gets one notice a kind", ring := 8, clients := 1,
     acts := [.hello 0 (some []) .none, .feed "turn", .feed "open", .feed "text", .restart,
       .feed "note"] }]

/-! ## Running a trace -/

/-- The lines the hub sends the client in this step, before its filter. -/
def hubLines (s : Sys) : Step → List Line
  | .feed d => if s.client.joined then [(push s.hub d).2] else []
  | .restart ds => if s.client.joined then [(restart s.hub ds).snapshot] else []
  | .hello _ since => catchUp s.hub since
  | .snapshot => if s.client.joined then [s.hub.snapshot] else []

/-- The step of the model, with what the client is sent. -/
def stepSent (s : Sys) (st : Step) : Sys × List Line :=
  let caps := match st with
    | .hello kinds _ => hello kinds
    | _ => s.client.caps
  (step shim s st, sendAll shim caps (hubLines s st))

structure Run where
  clients : List Sys
  /-- The next unused `val` of a delta. -/
  next : Nat

def stepsOf (r : Run) (i : Nat) (s : Sys) : Act → List Step
  | .feed event =>
    let ops := ((events.find? (·.1 == event)).map (·.2)).getD []
    (ops.zipIdx r.next).map fun (op, val) => .feed ⟨op, val⟩
  | .restart => [.restart [⟨.set, r.next⟩]]
  | .hello client kinds since =>
    if client ≠ i then []
    else [.hello kinds (match since with
      | .none => none
      | .cursor => s.client.replica.cursor
      | .at e n => some (e, n))]
  | .snapshot client => if client = i then [.snapshot] else []

def kindName : Kind → String
  | .snapshot => "snapshot"
  | .deltaSet => "delta.set"
  | .deltaAppend => "delta.append"
  | .deltaAdd => "delta.add"
  | .deltaRemove => "delta.remove"
  | .ack => "ack"
  | .turn => "turn"
  | .error => "error"
  | .notice => "notice"

def opName : Op → String
  | .set => "set"
  | .append => "append"
  | .add => "add"
  | .remove => "remove"

def str (s : String) : String := "\"" ++ s ++ "\""
def arr (xs : List String) : String := "[" ++ ", ".intercalate xs ++ "]"

def lineJson (l : Line) : String :=
  let kind := "\"kind\": " ++ str (kindName l.kind)
  match l with
  | .snapshot e n _ | .delta e n _ => "{" ++ kind ++ s!", \"epoch\": {e}, \"seq\": {n}" ++ "}"
  | .notice about => "{" ++ kind ++ ", \"about\": " ++ str (kindName about) ++ "}"
  | _ => "{" ++ kind ++ "}"

def sinceJson : Option (Nat × Nat) → String
  | none => "null"
  | some (e, n) => s!"[{e}, {n}]"

/-- One act: every client's steps, and the JSON of the act with what each client is sent. -/
def act (r : Run) (a : Act) : Run × String :=
  let ran := r.clients.zipIdx.map fun (s, i) =>
    (stepsOf r i s a).foldl (fun (s, sent) st => let (s', more) := stepSent s st; (s', sent ++ more)) (s, [])
  let sent := ", \"sent\": " ++ arr (ran.map fun (_, sent) => arr (sent.map lineJson)) ++ "}"
  let head := match a with
    | .feed event => "{\"do\": \"feed\", \"event\": " ++ str event
    | .restart => "{\"do\": \"restart\""
    | .hello client kinds _ =>
      let since := match r.clients[client]? with
        | some s => match stepsOf r client s a with
          | [.hello _ since] => since
          | _ => none
        | none => none
      s!"\{\"do\": \"hello\", \"client\": {client}, \"kinds\": " ++
        (match kinds with
          | none => "null"
          | some ks => arr (ks.map (str ∘ kindName))) ++ ", \"since\": " ++ sinceJson since
    | .snapshot client => s!"\{\"do\": \"snapshot\", \"client\": {client}"
  ({ clients := ran.map (·.1), next := r.next + 8 }, head ++ sent)

def endJson (s : Sys) : String :=
  let epoch := match s.client.replica.epoch with
    | none => "null"
    | some e => toString e
  s!"\{\"epoch\": {epoch}, \"seq\": {s.client.replica.seq}, \"gaps\": {s.client.gaps}, " ++
    s!"\"synced\": {decide (Synced s)}}"

def traceJson (t : Trace) : String :=
  let start : Run := ⟨List.replicate t.clients (.init t.ring), 1⟩
  let (r, steps) := t.acts.foldl (fun (r, out) a => let (r', j) := act r a; (r', out ++ [j])) (start, [])
  "    {\"name\": " ++ str t.name ++ s!", \"ring\": {t.ring}, \"clients\": {t.clients},\n" ++
    "      \"steps\": [\n        " ++ ",\n        ".intercalate steps ++ "],\n" ++
    "      \"end\": " ++ arr (r.clients.map endJson) ++ "}"

def json : String :=
  "{\n  \"about\": \"written by spec/Shim/Vectors.lean (bin/neom-spec vectors): do not edit\",\n" ++
    "  \"events\": {" ++
    ", ".intercalate (events.map fun (name, ops) => str name ++ ": " ++ arr (ops.map (str ∘ opName))) ++
    "},\n  \"traces\": [\n" ++ ",\n".intercalate (traces.map traceJson) ++ "]\n}"

end Shim.Vectors

def main : IO Unit := IO.println Shim.Vectors.json
