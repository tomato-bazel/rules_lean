/-
rules_lean topo-compile driver.

Compiles a set of staged `.lean` modules to `.olean` in import-topological
order, optionally publishes each olean to a declared output, and optionally
`--run`s an entry module (capturing stdout for `lean_emit`, or propagating the
exit code for `lean_main_test`). Replaces the `run_shell` `tsort` pipeline so
every rule drives the compiler through `ctx.actions.run` — no shell. The only
subprocess spawned is the `lean` compiler itself; all staging/copying uses
native `IO.FS`.

Self-contained (Lean core only — no imports) so it can be invoked as
`lean --run topo_compile.lean <manifest>` with just the toolchain present.
String handling uses `toList`/`ofList` rather than the Slice-returning
`trim`/`drop`/`dropRight`, for stability across the 4.30 String API.

Manifest: one tab-separated directive per line. Relative paths are resolved
against the process cwd (the exec root), so they work whether the action runs
at the exec root or the run step `cwd`s into the work dir.
  lean      <lean compiler binary>
  work      <writable scratch root to create>
  leanpath  <dir>                 (0+; disjoint-namespace dep roots)
  stage     <file>\t<rel>         (0+; copied to <work>/<rel>, not compiled)
  module    <rel>                 (1+; a staged .lean to compile, topo-ordered)
  output    <rel>\t<dest .olean>  (0+; publish a compiled module's olean)
  marker    <dest>                (0/1; sentinel file to write)
  entry     <rel>                 (0/1; after compiling, `--run` this module)
  stdout    <dest>                (0/1; with `entry`, capture its stdout here)
  forbid_sorry <0|1>              (0/1; treat a `sorry` warning as an error)
  jobs      <n>                   (0/1; how many modules to compile at once)
  lean_arg  <argument>            (0+; passed to `lean` for every module, such
                                  as -Dlinter.missingDocs=true)
  declared_imports <rel>\t<rels>  (0+; this action compiles one file of a
                                  target that states its imports up front)
  module_system <0|1>             (0/1; the outputs are `module` sources)
  sorry_check <file>              (0/1; with forbid_sorry, the program that reads
                                   the compiled modules for `sorryAx`)
  c_output  <rel>\t<dest .c>      (0+; also emit this module's C code, for a
                                   native executable)
  expect_failure <rel>            (0/1; this module must be REFUSED by `lean`)
  expect_error <text>             (0+; with expect_failure, text that the
                                   compiler's output must contain)

With `expect_failure` the action succeeds only if `lean` exits with 1, its
code for a source it refuses, and prints every `expect_error` text. It fails
if the module compiles, if `lean` ends any other way (a crash), or if what
stopped it was a missing import and not the source itself.

The work directory is removed first. Without a sandbox it survives between
builds, and an `.olean` left by a module that has since been deleted would
still satisfy an `import`.

Next to `X.olean` Lean writes `X.olean.server`, `X.olean.private`, `X.ir` and
`X.ir.sig` when the source starts with `module`. An importer needs all of them.
The rule has to declare its outputs before anyone has read a source, so it says
which kind the target is (`module_system <0|1>`), and with 1 each `output`
publishes the four files too. A target whose sources don't match what it said
fails here with the attribute to change, instead of publishing a library that
cannot be imported. Empty stand-ins are not an option: Lean 4.29.1 opens an
`X.olean.server` whenever one exists.

Compiler diagnostics are ALWAYS forwarded to this driver's stderr, including
on a successful compile. They used to be forwarded only when `lean` exited
non-zero — and `lean` exits 0 on a `sorry`, which is a warning. So an admitted
goal produced a green build AND printed nothing: the single most important
thing a proof-checking ruleset must not lose. `#print axioms` output went the
same way, which is why an `Audit.lean` full of them looked like it had run and
found nothing.
-/

private def fp (s : String) : System.FilePath := ⟨s⟩

private def isWs (c : Char) : Bool := c == ' ' || c == '\t' || c == '\r'

private def trimStr (s : String) : String :=
  String.ofList (((s.toList.dropWhile isWs).reverse.dropWhile isWs).reverse)

/-- Native file copy (no `cp`): create the parent dir, then byte-copy. -/
private def copyFile (src dst : String) : IO Unit := do
  match (fp dst).parent with
  | some p => IO.FS.createDirAll p
  | none => pure ()
  IO.FS.writeBinFile (fp dst) (← IO.FS.readBinFile (fp src))

private def stripDotLean (s : String) : String :=
  if s.endsWith ".lean" then String.ofList (s.toList.take (s.toList.length - 5)) else s

private def stripOlean (s : String) : String :=
  if s.endsWith ".olean" then String.ofList (s.toList.take (s.toList.length - 6)) else s

private def modName (rel : String) : String := (stripDotLean rel).replace "/" "."

private def oleanRel (rel : String) : String := stripDotLean rel ++ ".olean"

/-- Drop whitespace and comments (`-- …` and nested `/- … -/`) from the front. -/
private partial def skipTrivia : List Char → List Char
  | '-' :: '-' :: rest => skipTrivia (rest.dropWhile (· != '\n'))
  | '/' :: '-' :: rest => skipTrivia (skipBlock 1 rest)
  | c :: rest => if c == ' ' || c == '\t' || c == '\r' || c == '\n' then skipTrivia rest else c :: rest
  | [] => []
where
  skipBlock : Nat → List Char → List Char
    | 0, cs => cs
    | n + 1, '-' :: '/' :: rest => skipBlock n rest
    | n, '/' :: '-' :: rest => skipBlock (n + 1) rest
    | n, _ :: rest => skipBlock n rest
    | _, [] => []

/-- The next word of a header and what follows it. -/
private def nextWord (cs : List Char) : String × List Char :=
  let cs := skipTrivia cs
  let isEnd := fun (c : Char) => c == ' ' || c == '\t' || c == '\r' || c == '\n'
  (String.ofList (cs.takeWhile (!isEnd ·)), cs.dropWhile (!isEnd ·))

/--
Module names imported by a source.

Reads the header the way Lean does: an optional `module`, an optional
`prelude`, then imports, each of which may carry `public`, `private`, `meta`
and `all`. It stops at the first word that is none of these, so the word
`import` at the start of a line inside a doc comment further down is not taken
for an import, and comments in the header are skipped.
-/
private partial def parseImports (src : String) : List String :=
  go src.toList []
where
  go (cs : List Char) (acc : List String) : List String :=
    let (w, rest) := nextWord cs
    if w == "module" || w == "prelude" || w == "public" || w == "private" || w == "meta" then
      go rest acc
    else if w == "import" then
      let (m, rest) := nextWord rest
      let (m, rest) := if m == "all" then nextWord rest else (m, rest)
      if m.isEmpty then acc else go rest (acc ++ [m])
    else acc

/-- Kahn topological sort: emit nodes whose in-set imports are already emitted.
    Edges to modules outside `mods` are ignored (those deps come via LEAN_PATH). -/
private partial def topoLoop (mods : List String) (impsOf : String → List String)
    (remaining done acc : List String) : Except String (List String) :=
  if remaining.isEmpty then .ok acc
  else
    let ready := remaining.filter fun m =>
      (impsOf m).all fun d => done.contains d || !mods.contains d
    if ready.isEmpty then .error "import cycle among lean srcs"
    else
      topoLoop mods impsOf
        (remaining.filter fun m => !ready.contains m) (done ++ ready) (acc ++ ready)

/--
Lean's admitted-goal warning, as emitted by `Lean.addDecl`:

    <file>:<line>:<col>: warning: declaration uses `sorry`

The message is built as ``m!"declaration uses `{s}`"`` (tagged `hasSorry`) in
`Lean/AddDecl.lean`, where `s` is the sorry's label — so the constant part is
the prefix, not the whole line, and matching the prefix also catches labelled
sorries. Byte-identical in Lean 4.29.1 and 4.32.2 (both checked in-tree).

The match includes `warning: `, which Lean puts right before the message, so
other warnings that merely quote the words (a deprecation note, say) do not
count.

A source can switch this warning off (`set_option warn.sorry false`), so the
text is not the only check: `sorry_check.lean` reads the compiled modules for
`sorryAx`, which no option hides. This scan stays for `example`s, which leave
no declaration behind to read.

This is a substring match on compiler output, which is exactly as brittle as
it sounds — so `//examples/axiom_audit:sorry_is_rejected` is a NEGATIVE test in
CI. If upstream ever rewords the warning, that test goes green and the job
fails on it, rather than this check silently degrading to a no-op.
-/
private def sorryWarning : String := "warning: declaration uses "

private def containsSorryWarning (s : String) : Bool :=
  (s.splitOn "\n").any fun line => (line.splitOn sorryWarning).length > 1

structure Job where
  leanBin : String := ""
  work : String := ""
  marker : String := ""
  entry : Option String := none
  stdout : Option String := none
  forbidSorry : Bool := false
  sorryCheck : String := ""
  moduleSystem : Bool := false
  jobs : Nat := 1
  perModule : Bool := false                -- one action per source (`module_imports`)
  leanArgs : List String := []             -- extra arguments for every compile
  expectFailure : Option String := none    -- rel of the module that must be refused
  expectErrors : List String := []         -- text its diagnostics must contain
  leanPaths : List String := []
  stages : List (String × String) := []   -- (src, rel)
  modules : List String := []              -- rels to compile
  outputs : List (String × String) := []   -- (rel, dest olean)
  cOutputs : List (String × String) := []  -- (rel, dest .c)

private def parseManifest (content : String) : Job := Id.run do
  let mut j : Job := {}
  for line in content.splitOn "\n" do
    match line.splitOn "\t" with
    | ["lean", v] => j := { j with leanBin := v }
    | ["work", v] => j := { j with work := v }
    | ["marker", v] => j := { j with marker := v }
    | ["entry", v] => j := { j with entry := some v }
    | ["stdout", v] => j := { j with stdout := some v }
    | ["forbid_sorry", v] => j := { j with forbidSorry := v == "1" }
    | ["jobs", v] => j := { j with jobs := v.toNat?.getD 1 }
    | ["module_system", v] => j := { j with moduleSystem := v == "1" }
    | ["sorry_check", v] => j := { j with sorryCheck := v }
    | ["declared_imports", _, _] => j := { j with perModule := true }
    | ["lean_arg", v] => j := { j with leanArgs := j.leanArgs ++ [v] }
    | ["expect_failure", v] => j := { j with expectFailure := some v }
    | ["expect_error", v] => j := { j with expectErrors := j.expectErrors ++ [v] }
    | ["leanpath", v] => j := { j with leanPaths := j.leanPaths ++ [v] }
    | ["stage", src, rel] => j := { j with stages := j.stages ++ [(src, rel)] }
    | ["module", rel] => j := { j with modules := j.modules ++ [rel] }
    | ["output", rel, dst] => j := { j with outputs := j.outputs ++ [(rel, dst)] }
    | ["c_output", rel, dst] => j := { j with cOutputs := j.cOutputs ++ [(rel, dst)] }
    | _ => pure ()
  return j

/-- What the compile workers share. -/
structure Sched where
  pending : List String                                   -- module names not started
  running : Nat := 0
  done : List String := []
  failed : Bool := false
  results : List (String × String × IO.Process.Output) := []  -- (module, rel, output)

/--
One compile worker. It takes any pending module whose imports from this target
are all done, compiles it and repeats. It stops when nothing is pending, or
when a compile has failed: modules already running finish, no new one starts.
-/
private partial def worker (state : IO.Ref Sched) (mods : List String)
    (impsOf : String → List String) (nameToRel : List (String × String))
    (compileOne : String → IO IO.Process.Output) : IO Unit := do
  let pick ← state.modifyGet fun st =>
    if st.failed then (some none, st)
    else
      match st.pending.find? fun m => (impsOf m).all fun d => st.done.contains d || !mods.contains d with
      | some m => (some (some m), { st with pending := st.pending.filter (· != m), running := st.running + 1 })
      | none => if st.pending.isEmpty then (some none, st) else (none, st)
  match pick with
  | some none => return
  | none =>
    -- Something is pending but waits for a module another worker is compiling.
    IO.sleep 5
    worker state mods impsOf nameToRel compileOne
  | some (some m) =>
    let rel := (nameToRel.find? (·.1 == m)).map (·.2) |>.getD m
    let r ← try compileOne rel catch e =>
      pure { exitCode := 1, stdout := "", stderr := s!"topo_compile: cannot run lean: {e}\n" }
    state.modify fun st => { st with
      running := st.running - 1
      done := m :: st.done
      failed := st.failed || r.exitCode != 0
      results := (m, rel, r) :: st.results }
    worker state mods impsOf nameToRel compileOne

def main (args : List String) : IO UInt32 := do
  let some manifest := args.head?
    | do IO.eprintln "topo_compile: usage: topo_compile <manifest>"; return 1
  let j := parseManifest (← IO.FS.readFile (fp manifest))

  -- Resolve relative paths against the exec root, so the `--run` step (which
  -- cds into the work dir) still finds the toolchain + dep roots.
  let root := (← IO.currentDir).toString
  let abs := fun (p : String) => if p.startsWith "/" then p else root ++ "/" ++ p
  let work := abs j.work
  let leanBin := abs j.leanBin
  let leanPath := String.intercalate ":" (work :: j.leanPaths.map abs)

  -- 1. Stage srcs + same-namespace dep oleans + data into the work root.
  if ← (fp work).pathExists then IO.FS.removeDirAll (fp work)
  IO.FS.createDirAll (fp work)
  for (src, rel) in j.stages do
    copyFile (abs src) (work ++ "/" ++ rel)

  -- 2. Read each module's imports, then topo-sort.
  let mut impMap : List (String × List String) := []
  for rel in j.modules do
    impMap := impMap ++ [(modName rel, parseImports (← IO.FS.readFile (fp (work ++ "/" ++ rel))))]
  let impsOf := fun m => (impMap.find? (·.1 == m)).map (·.2) |>.getD []
  let mods := j.modules.map modName

  match topoLoop mods impsOf mods [] [] with
  | .error e => do IO.eprintln s!"topo_compile: {e}"; return 1
  | .ok order =>
    let nameToRel := j.modules.map fun rel => (modName rel, rel)
    -- 3. Compile. A module starts as soon as everything it imports from this
    --    target is done, and up to `jobs` of them run at once. Diagnostics are
    --    kept and printed afterwards in dependency order, so the output of a
    --    build does not depend on which module happened to finish first.
    let compileOne := fun (rel : String) => IO.Process.output {
      cmd := leanBin
      args := #["--root=" ++ work] ++ j.leanArgs.toArray ++
        (if j.cOutputs.any (·.1 == rel) then #["-c", work ++ "/" ++ rel ++ ".c"] else #[]) ++
        #["-o", work ++ "/" ++ oleanRel rel, work ++ "/" ++ rel]
      env := #[("LEAN_PATH", some leanPath)]
    }
    let state ← IO.mkRef ({ pending := order } : Sched)
    let workers ← (List.range (max 1 (min j.jobs order.length))).mapM fun _ =>
      IO.asTask (prio := .dedicated) (worker state mods impsOf nameToRel compileOne)
    for w in workers do
      match ← IO.wait w with
      | .ok () => pure ()
      | .error e => do IO.eprintln s!"topo_compile: {e}"; return 1
    let st ← state.get
    let mut sorries : List String := []
    let mut failed : List String := []
    let mut refused := false
    for m in order do
      if let some (_, rel, r) := st.results.find? (·.1 == m) then
        -- ALWAYS forward diagnostics, not just on failure. `lean` exits 0 on a
        -- `sorry` and on `#print axioms`, so discarding output on success threw
        -- away the two things a proof build most needs to say. stderr, never
        -- stdout: `lean_emit` captures the driver's stdout as the artifact.
        if !r.stdout.isEmpty then IO.eprint r.stdout
        if !r.stderr.isEmpty then IO.eprint r.stderr
        if j.expectFailure == some rel then
          -- This module is meant to be refused. Anything else is a failure.
          let out := r.stdout ++ r.stderr
          let has := fun (t : String) => (out.splitOn t).length > 1
          if r.exitCode == 0 then
            IO.eprintln s!"topo_compile: FAILED: {rel} compiled, but it is expected to be refused."
            return 1
          if r.exitCode != 1 then
            IO.eprintln s!"topo_compile: FAILED: lean ended with exit code {r.exitCode} on {rel}. That is not a refusal of the source (which is exit code 1), so nothing was shown."
            return 1
          for t in ["unknown module prefix", "unknown package", "object file '", "failed to read file"] do
            if has t then
              IO.eprintln s!"topo_compile: FAILED: {rel} was stopped by an import that could not be loaded, not by its own contents. Check deps."
              return 1
          let missing := j.expectErrors.filter fun t => !has t
          if !missing.isEmpty then
            IO.eprintln s!"topo_compile: FAILED: {rel} was refused, but not with the expected message. Missing from the output above:"
            for t in missing do
              IO.eprintln s!"  {t}"
            return 1
          refused := true
          continue
        if r.exitCode != 0 then failed := failed ++ [rel]
        if containsSorryWarning r.stdout || containsSorryWarning r.stderr then
          sorries := sorries ++ [rel]
    if !failed.isEmpty then
      for rel in failed do
        IO.eprintln s!"topo_compile: lean failed on {rel}"
      if j.perModule then
        IO.eprintln ("topo_compile: this target compiles each file by itself, from the table in " ++
          "`module_imports`. If the error above is an unknown module or a missing object file " ++
          "for another file of this target, the table lags behind the sources: generate it again.")
      return 1

    if let some rel := j.expectFailure then
      if !refused then
        IO.eprintln s!"topo_compile: FAILED: {rel} was never compiled, so it was not shown to be refused."
        return 1
      -- Refused as expected. There is no compiled module to check or run.
      if !j.marker.isEmpty then
        IO.FS.writeFile (fp (abs j.marker)) "ok\n"
      return 0

    -- Reported after the whole tree compiles, so one run names every offending
    -- module rather than only the first.
    if j.forbidSorry && !sorries.isEmpty then
      IO.eprintln "topo_compile: FAILED — admitted goals (`sorry`) in:"
      for rel in sorries do
        IO.eprintln s!"  {rel}"
      IO.eprintln ("topo_compile: a `sorry` is an unproved theorem that type-checks. " ++
        "Set forbid_sorry = False on the target to allow it.")
      return 1

    -- The compiled modules themselves, read for `sorryAx`.
    if j.forbidSorry && !j.sorryCheck.isEmpty then
      let list := work ++ "/.rules_lean_sorry_check"
      let entries := order.filterMap fun m =>
        (nameToRel.find? (·.1 == m)).map fun (_, rel) => m ++ "\t" ++ work ++ "/" ++ oleanRel rel
      IO.FS.writeFile (fp list) (String.intercalate "\n" entries ++ "\n")
      let r ← IO.Process.output {
        cmd := leanBin
        args := #["--run", abs j.sorryCheck, list]
        -- The check is a one-line file that imports its compiled module from
        -- the directory it is in. It reads the target's files by path, so it
        -- needs nothing else on LEAN_PATH.
        env := #[("LEAN_PATH", (fp (abs j.sorryCheck)).parent.map (·.toString))]
      }
      if !r.stdout.isEmpty then IO.eprint r.stdout
      if !r.stderr.isEmpty then IO.eprint r.stderr
      if r.exitCode == 1 then
        IO.eprintln ("topo_compile: a `sorry` is an unproved theorem that type-checks. " ++
          "Set forbid_sorry = False on the target to allow it.")
        return 1
      if r.exitCode != 0 then
        -- Not a finding: the check did not finish (killed for memory, say).
        -- Fail all the same, because an unchecked target must not pass.
        IO.eprintln s!"topo_compile: the sorry check did not finish (exit code {r.exitCode}). Nothing was found; the build fails because the target could not be checked."
        return 1

    -- 4. Publish declared oleans, and for a `module` the files Lean writes
    --    beside them.
    for (rel, dst) in j.outputs do
      copyFile (work ++ "/" ++ oleanRel rel) (abs dst)
      let srcBase := work ++ "/" ++ stripDotLean rel
      let dstBase := stripOlean (abs dst)
      let isModule ← (fp (srcBase ++ ".olean.server")).pathExists
      if isModule && !j.moduleSystem then
        IO.eprintln s!"topo_compile: {rel} begins with `module`. Set module_system = True on the target, so that the files its importers need are kept."
        return 1
      if !isModule && j.moduleSystem then
        IO.eprintln s!"topo_compile: {rel} does not begin with `module`, but the target has module_system = True. Put it in a target of its own, or make it a module."
        return 1
      if j.moduleSystem then
        for ext in [".olean.server", ".olean.private", ".ir"] do
          copyFile (srcBase ++ ext) (dstBase ++ ext)
        -- Lean before 4.30 writes no `X.ir.sig`. The rule declared one, so
        -- leave an empty file: those versions never open it.
        if ← (fp (srcBase ++ ".ir.sig")).pathExists then
          copyFile (srcBase ++ ".ir.sig") (dstBase ++ ".ir.sig")
        else
          IO.FS.writeFile (fp (dstBase ++ ".ir.sig")) ""

    for (rel, dst) in j.cOutputs do
      copyFile (work ++ "/" ++ rel ++ ".c") (abs dst)

    -- 5. Optionally `--run` the entry (cwd = work, so its relative file opens
    --    resolve to staged data). Capture stdout to a file, or pass it through.
    match j.entry with
    | none => pure ()
    | some entry =>
      let r ← IO.Process.output {
        cmd := leanBin
        args := #["--root=" ++ work, "--run", entry]
        cwd := work
        env := #[("LEAN_PATH", some leanPath)]
      }
      -- The entry's stderr is diagnostics, not artifact; forward it either way.
      -- Its stdout IS the artifact for `lean_emit`, so that is only echoed on
      -- failure (where nothing will consume it).
      if !r.stderr.isEmpty then IO.eprint r.stderr
      if r.exitCode != 0 then
        IO.eprint r.stdout
        IO.eprintln s!"topo_compile: entry {entry} failed"
        return r.exitCode
      match j.stdout with
      | some dst => IO.FS.writeFile (fp (abs dst)) r.stdout
      | none => IO.print r.stdout

    -- 6. Marker written LAST: a full-success sentinel (compile [+ run] all OK).
    if !j.marker.isEmpty then
      IO.FS.writeFile (fp (abs j.marker)) "rules_lean ok\n"
    return 0
