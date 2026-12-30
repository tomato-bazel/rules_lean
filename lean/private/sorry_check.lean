/-
rules_lean sorry check.

Reads the modules a target has just compiled and fails if any declaration in
them refers to `sorryAx`. It looks at the compiled result, not at compiler
output, so it cannot be silenced from a source file: `set_option warn.sorry
false` hides the warning and leaves the `sorryAx` in the declaration.

Each `.olean` is read by itself, without the modules it imports. That keeps the
cost in step with the target's own size: a library that imports Mathlib is
checked without loading Mathlib. A `module` keeps the bodies of its theorems in
`X.olean.private`, so that file and `X.olean.server` are read too when they
exist.

It does not see an `example`, which leaves nothing behind once it is checked.
The driver's scan of the warning text covers those.

The rules compile this once (lean/private/tools.bzl) and run the compiled
copy. By hand: `lean --run sorry_check.lean <list>`. Each line of the list is a module
name, a tab, and the path of its `.olean`.

Exit code 0: nothing found. 1: declarations found, listed on stderr. 2: the
check itself could not run.
-/
import Lean.Environment
import Lean.Util.Sorry

open Lean

private def refersToSorry (ci : ConstantInfo) : Bool :=
  ci.type.hasSorry ||
    match ci with
    | .defnInfo v => v.value.hasSorry
    | .thmInfo v => v.value.hasSorry
    | .opaqueInfo v => v.value.hasSorry
    | _ => false

unsafe def main (args : List String) : IO UInt32 := do
  let some listFile := args.head?
    | do IO.eprintln "sorry_check: usage: sorry_check <module list>"; return 2
  let mut bad : List (String × String) := []
  for line in (← IO.FS.readFile ⟨listFile⟩).splitOn "\n" do
    let [name, olean] := line.splitOn "\t" | continue
    let mut parts : Array System.FilePath := #[⟨olean⟩]
    for ext in [".server", ".private"] do
      if ← (⟨olean ++ ext⟩ : System.FilePath).pathExists then
        parts := parts.push ⟨olean ++ ext⟩
    let read ← readModuleDataParts parts
    let mut seen : List String := []
    for (data, _) in read do
      for ci in data.constants do
        -- The files stay mapped until the process ends: names found in them
        -- are still in use when the report is printed.
        let n := ci.name.toString
        if refersToSorry ci && !seen.contains n then
          seen := n :: seen
          bad := (name, n) :: bad
  if bad.isEmpty then return 0
  IO.eprintln "sorry_check: FAILED — these declarations depend on `sorry`:"
  for (m, c) in bad.reverse do
    IO.eprintln s!"  {c}  (in {m})"
  return 1
