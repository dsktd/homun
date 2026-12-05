import Lease.Spec

/-!
# Test vectors

`lake env lean --run Lease/Vectors.lean` prints `tests/contract/lease-traces.json`: operations
done one after another (each alone, from start to return), with what each answers and whom the
file names after it. The daemon's test `test_traces_of_the_lean_model_replay` replays them through
the real lease, so the model the theorems are about is checked against the code. `bin/neom-spec`
fails when the file is not what this prints. What the vectors cannot hold is two operations at
once: that is what the theorems are for.
-/

namespace Lease.Vectors

inductive Act where
  | take (h : Holder)
  | release (h : Holder)
  /-- The lease in the file goes void (the test makes it old; no holder of a trace has a
  heartbeat). -/
  | expire

structure Trace where
  name : String
  acts : List Act

def traces : List Trace :=
  [{ name := "a held lease refuses another holder's take and release",
     acts := [.take 0, .take 1, .release 1, .release 0, .release 0, .take 1, .take 0, .release 1] },
   { name := "the holder takes again",
     acts := [.take 0, .take 0, .release 0, .take 0] },
   { name := "a void lease is taken over, and its old holder cannot release the new one",
     acts := [.take 0, .expire, .take 1, .release 0, .take 0, .expire, .expire, .take 0, .take 1,
       .release 1, .release 0] },
   { name := "a void lease is its holder's to take again or release",
     acts := [.expire, .take 0, .expire, .take 0, .take 1, .expire, .release 0, .take 1] }]

def fileJson (s : Sys) : String :=
  match s.file with
  | none => "null"
  | some h => toString h

/-- One act, and its JSON: what it answered and whom the file names after it. -/
def act (s : Sys) : Act → Sys × String
  | .take h =>
    let s' := runFrom lease s (whole 0 (.take h))
    (s', s!"\{\"do\": \"take\", \"holder\": {h}, \"ok\": {s'.believes h}, \"file\": {fileJson s'}}")
  | .release h =>
    let s' := runFrom lease s (whole 0 (.release h))
    -- refused is the one answer that leaves a lease
    (s', s!"\{\"do\": \"release\", \"holder\": {h}, \"ok\": {s'.file.isNone}, \"file\": {fileJson s'}}")
  | .expire =>
    let s' := step lease s .expire
    (s', s!"\{\"do\": \"expire\", \"file\": {fileJson s'}}")

def traceJson (t : Trace) : String :=
  let (_, steps) := t.acts.foldl (fun (s, out) a => let (s', j) := act s a; (s', out ++ [j])) (init, [])
  "    {\"name\": \"" ++ t.name ++ "\",\n      \"steps\": [\n        " ++
    ",\n        ".intercalate steps ++ "]}"

def json : String :=
  "{\n  \"about\": \"written by spec/Lease/Vectors.lean (bin/neom-spec vectors): do not edit\",\n" ++
    "  \"traces\": [\n" ++ ",\n".intercalate (traces.map traceJson) ++ "]\n}"

end Lease.Vectors

def main : IO Unit := IO.println Lease.Vectors.json
