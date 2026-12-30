/-
rules_lean sorry check.

Reads the modules a target has just compiled and fails if any declaration in
them refers to `sorryAx`. It looks at the compiled result, not at compiler
output, so it cannot be silenced from a source file: `set_option warn.sorry
false` hides the warning and leaves the `sorryAx` in the declaration.

It does not see an `example`, which leaves nothing behind once it is checked.
The driver's scan of the warning text covers those.

Run as `lean --run sorry_check.lean <file listing one module name per line>`,
with LEAN_PATH pointing at the compiled modules.
-/
import Lean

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
  let own := ((← IO.FS.readFile ⟨listFile⟩).splitOn "\n").filter (· != "") |>.map String.toName
  -- The toolchain root is two levels above the running `lean`. `findSysroot`
  -- would look for `lean` on PATH, and an action has no such PATH.
  let some sysroot := (← IO.appPath).parent.bind (·.parent)
    | do IO.eprintln "sorry_check: cannot find the toolchain next to lean"; return 2
  initSearchPath sysroot (← addSearchPathFromEnv {})
  let mut covered : List Name := []
  let mut bad : List (Name × Name) := []
  -- Two modules of one target need not be importable together (two tests can
  -- both define `main`), so each is loaded by itself. A module that an earlier
  -- load already brought in is not loaded again.
  for m in own do
    if covered.contains m then continue
    let env ← importModules #[{ module := m }] {}
    let names := env.header.moduleNames
    for i in [0:names.size] do
      let n := names[i]!
      if own.contains n && !covered.contains n then
        covered := n :: covered
        for ci in env.header.moduleData[i]!.constants do
          if refersToSorry ci then bad := (n, ci.name) :: bad
  if bad.isEmpty then return 0
  IO.eprintln "sorry_check: FAILED — these declarations depend on `sorry`:"
  for (m, c) in bad.reverse do
    IO.eprintln s!"  {c}  (in {m})"
  return 1
