<!-- Generated with Stardoc: http://skydoc.bazel.build -->

Bazel rules for Lean 4.

User-facing rules:
  lean_toolchain         — registers a Lean compiler binary + runtime tree.
                           Normally produced by `lake_workspace` (see lake.bzl);
                           can also be declared by hand against a hermetic
                           lean tarball.
  lean_prebuilt_library  — exposes a tree of prebuilt .olean files as a
                           LeanInfo provider consumable via the `deps` attr.
                           The `path_marker` file's parent directory becomes
                           the LEAN_PATH entry.
  lean_library           — compile a set of .lean sources to a persistent
                           .olean import-root tree (build outputs) and expose
                           it as LeanInfo. Lets one module be a *compiled*
                           dep of another (no source re-sharing). Transitive:
                           its LeanInfo carries its deps' closure too.
  lean_olean_archive     — bundle a lean_library's own .olean tree into a
                           tarball — the deployable cross-repo release artifact.
  lean_imported_library  — expose an unpacked .olean tarball (e.g. from an
                           `http_archive` of a release asset) as LeanInfo,
                           with NO recompile. The cross-repo consume side.
  lean_test              — stages a set of .lean sources into a module-path
                           layout and invokes the compiler on an entry point.
                           Returns 0 if all type-check, nonzero otherwise.
                           Accepts `deps = [LeanInfo]` and prepends each
                           dep's import root to LEAN_PATH.
  lean_emit              — like lean_test, but the entry file defines
                           `main : IO Unit`; runs it and captures stdout to
                           a declared output file. The Lean kernel becomes
                           the source of truth for emitted artifacts (SQL,
                           TTL, Markdown). Same `deps` plumbing as lean_test.
  lean_axiom_test        — assert that each named theorem's TRANSITIVE axiom
                           dependencies are inside an allowlist, and fail the
                           build otherwise. The check a proof repository
                           actually wants: `#print axioms` prints, it does not
                           gate.

Two things every rule here now does, which none of them did before 0.7.0:

  * compiler diagnostics are forwarded even on a SUCCESSFUL compile. `lean`
    exits 0 on a `sorry` (it is a warning) and on `#print axioms`, and the
    driver only echoed output when the exit code was non-zero — so both
    vanished. A `sorry` was a green, silent build.
  * `forbid_sorry` (default True) makes an admitted goal a build failure.

`lean_library`/`lean_olean_archive`/`lean_imported_library` (added 0.4.0) are
the cross-repo compiled-artifact seam: split a monolithic Lean library into
modules, publish each module's `.olean` tree as a per-`(lean-version, os, arch)`
release tarball, and have downstreams consume the prebuilt oleans without
recompiling. `.olean` is neither Lean-version- nor architecture-portable (it is
a compacted heap image), so a consumer must pin the SAME `lean-toolchain` and
`select()` the matching-platform artifact; Lean itself rejects a mismatched
olean loudly at use.

<a id="lean_axiom_test"></a>

## lean_axiom_test

<pre>
load("@rules_lean//lean:lean.bzl", "lean_axiom_test")

lean_axiom_test(<a href="#lean_axiom_test-name">name</a>, <a href="#lean_axiom_test-deps">deps</a>, <a href="#lean_axiom_test-srcs">srcs</a>, <a href="#lean_axiom_test-allowed_axioms">allowed_axioms</a>, <a href="#lean_axiom_test-forbid_sorry">forbid_sorry</a>, <a href="#lean_axiom_test-imports">imports</a>, <a href="#lean_axiom_test-modules">modules</a>, <a href="#lean_axiom_test-theorems">theorems</a>)
</pre>

Fail the build unless the transitive axiom dependencies of every named theorem, and of every declaration in the named modules, are inside `allowed_axioms`.

**ATTRIBUTES**


| Name  | Description | Type | Mandatory | Default |
| :------------- | :------------- | :------------- | :------------- | :------------- |
| <a id="lean_axiom_test-name"></a>name |  A unique name for this target.   | <a href="https://bazel.build/concepts/labels#target-names">Name</a> | required |  |
| <a id="lean_axiom_test-deps"></a>deps |  Compiled Lean libraries holding the theorems (e.g. a `lean_library`). Name the modules to import via `imports`.   | <a href="https://bazel.build/concepts/labels">List of labels</a> | optional |  `[]`  |
| <a id="lean_axiom_test-srcs"></a>srcs |  Lean sources to compile before auditing. Compiled in import-topological order, so list order is irrelevant (a `glob()` is fine). May be empty when the theorems come from `deps`.   | <a href="https://bazel.build/concepts/labels">List of labels</a> | optional |  `[]`  |
| <a id="lean_axiom_test-allowed_axioms"></a>allowed_axioms |  The allowlist. A theorem depending on anything outside it fails the build, naming the theorem and the offending axioms.<br><br>Defaults to Lean's three standard axioms — `propext`, `Classical.choice`, `Quot.sound` — which is classical logic with quotient types. What that default EXCLUDES is the point: `sorryAx` (an admitted goal) and `Lean.ofReduceBool` (a `native_decide`, which trusts the compiler rather than the kernel).<br><br>Tighten it when a theorem is meant to be constructive: a proof that needs only `[propext, Quot.sound]` today and silently acquires `Classical.choice` tomorrow is a real change, and this is what reports it. An empty list allows NOTHING.   | List of strings | optional |  `["propext", "Classical.choice", "Quot.sound"]`  |
| <a id="lean_axiom_test-forbid_sorry"></a>forbid_sorry |  If True (the default), an admitted goal — `sorry`, or any tactic that elaborates to `sorryAx` — fails the build.<br><br>Lean reports `sorry` as a WARNING and exits 0, so before 0.7.0 an admitted theorem type-checked, the driver discarded the warning along with the rest of the compiler's output, and the target went green. A proof that is not a proof is the one thing a Lean ruleset must not report as passing.<br><br>Set False for a development tree that is deliberately mid-proof. It does not suppress the warning — that is now always printed — only the failure.   | Boolean | optional |  `True`  |
| <a id="lean_axiom_test-imports"></a>imports |  Lean modules the generated audit imports (e.g. `["Soma"]`). Defaults to every module in `srcs`, which is what a single-library audit wants; required when the theorems come only from `deps`.   | List of strings | optional |  `[]`  |
| <a id="lean_axiom_test-modules"></a>modules |  Modules to audit whole (e.g. `["Soma.Network"]`): every declaration in them, so a theorem added later is covered without being named here. A module that is not found, or that declares nothing, fails the test. A failure names the declarations at fault.   | List of strings | optional |  `[]`  |
| <a id="lean_axiom_test-theorems"></a>theorems |  Fully-qualified theorem names to audit (e.g. `["Soma.network_confluence"]`). Each is resolved as a real constant, so a typo fails rather than passing vacuously. Leaving both this and `modules` empty is an error for the same reason.   | List of strings | optional |  `[]`  |


<a id="lean_binary"></a>

## lean_binary

<pre>
load("@rules_lean//lean:lean.bzl", "lean_binary")

lean_binary(<a href="#lean_binary-name">name</a>, <a href="#lean_binary-deps">deps</a>, <a href="#lean_binary-srcs">srcs</a>, <a href="#lean_binary-entry">entry</a>, <a href="#lean_binary-forbid_sorry">forbid_sorry</a>, <a href="#lean_binary-module_system">module_system</a>, <a href="#lean_binary-native">native</a>)
</pre>

A runnable Lean executable: compiles srcs to an olean root and `lean --run`s the entry with runtime argv. With `native = True` it is compiled to machine code.

**ATTRIBUTES**


| Name  | Description | Type | Mandatory | Default |
| :------------- | :------------- | :------------- | :------------- | :------------- |
| <a id="lean_binary-name"></a>name |  A unique name for this target.   | <a href="https://bazel.build/concepts/labels#target-names">Name</a> | required |  |
| <a id="lean_binary-deps"></a>deps |  -   | <a href="https://bazel.build/concepts/labels">List of labels</a> | optional |  `[]`  |
| <a id="lean_binary-srcs"></a>srcs |  -   | <a href="https://bazel.build/concepts/labels">List of labels</a> | required |  |
| <a id="lean_binary-entry"></a>entry |  Module-path of the src whose `main` is the entry point.   | String | required |  |
| <a id="lean_binary-forbid_sorry"></a>forbid_sorry |  If True (the default), an admitted goal — `sorry`, or any tactic that elaborates to `sorryAx` — fails the build.<br><br>Lean reports `sorry` as a WARNING and exits 0, so before 0.7.0 an admitted theorem type-checked, the driver discarded the warning along with the rest of the compiler's output, and the target went green. A proof that is not a proof is the one thing a Lean ruleset must not report as passing.<br><br>Set False for a development tree that is deliberately mid-proof. It does not suppress the warning — that is now always printed — only the failure.   | Boolean | optional |  `True`  |
| <a id="lean_binary-module_system"></a>module_system |  Set True when the sources use Lean's module system, that is, each begins with `module`. Lean then writes `X.olean.server`, `X.olean.private`, `X.ir` and `X.ir.sig` beside `X.olean`, importers need all of them, and the rule can only keep files it declares ahead of time. Every source of the target must be of the same kind: the build fails, naming the file and this attribute, when one is not.   | Boolean | optional |  `False`  |
| <a id="lean_binary-native"></a>native |  If True, build a real executable: the C code Lean generates for the sources and for every library they import, compiled and linked with the `leanc` of the toolchain. It starts at once and needs no Lean at run time. Every `lean_library` in `deps` needs `native = True` too. If False (the default), the target runs its entry with `lean --run`.   | Boolean | optional |  `False`  |


<a id="lean_emit"></a>

## lean_emit

<pre>
load("@rules_lean//lean:lean.bzl", "lean_emit")

lean_emit(<a href="#lean_emit-name">name</a>, <a href="#lean_emit-deps">deps</a>, <a href="#lean_emit-srcs">srcs</a>, <a href="#lean_emit-data">data</a>, <a href="#lean_emit-out">out</a>, <a href="#lean_emit-entry">entry</a>, <a href="#lean_emit-forbid_sorry">forbid_sorry</a>)
</pre>



**ATTRIBUTES**


| Name  | Description | Type | Mandatory | Default |
| :------------- | :------------- | :------------- | :------------- | :------------- |
| <a id="lean_emit-name"></a>name |  A unique name for this target.   | <a href="https://bazel.build/concepts/labels#target-names">Name</a> | required |  |
| <a id="lean_emit-deps"></a>deps |  -   | <a href="https://bazel.build/concepts/labels">List of labels</a> | optional |  `[]`  |
| <a id="lean_emit-srcs"></a>srcs |  -   | <a href="https://bazel.build/concepts/labels">List of labels</a> | required |  |
| <a id="lean_emit-data"></a>data |  Non-Lean files staged alongside `srcs` in the action's work directory (NOT compiled). The Lean entry runs from that directory, so it can `IO.FS.readFile` them by their package-relative path. Typical use: fixture `.dat` / `.txt` / `.json` inputs the entry processes.   | <a href="https://bazel.build/concepts/labels">List of labels</a> | optional |  `[]`  |
| <a id="lean_emit-out"></a>out |  The emitted artifact (one file). Filename should reflect the artifact kind.   | <a href="https://bazel.build/concepts/labels">Label</a> | required |  |
| <a id="lean_emit-entry"></a>entry |  Path of the entry-point .lean file (relative to the package) defining `main : IO Unit`. Stdout is captured to `out`.   | String | required |  |
| <a id="lean_emit-forbid_sorry"></a>forbid_sorry |  If True (the default), an admitted goal — `sorry`, or any tactic that elaborates to `sorryAx` — fails the build.<br><br>Lean reports `sorry` as a WARNING and exits 0, so before 0.7.0 an admitted theorem type-checked, the driver discarded the warning along with the rest of the compiler's output, and the target went green. A proof that is not a proof is the one thing a Lean ruleset must not report as passing.<br><br>Set False for a development tree that is deliberately mid-proof. It does not suppress the warning — that is now always printed — only the failure.   | Boolean | optional |  `True`  |


<a id="lean_imported_library"></a>

## lean_imported_library

<pre>
load("@rules_lean//lean:lean.bzl", "lean_imported_library")

lean_imported_library(<a href="#lean_imported_library-name">name</a>, <a href="#lean_imported_library-srcs">srcs</a>, <a href="#lean_imported_library-path_marker">path_marker</a>)
</pre>

Expose an unpacked .olean release tarball as LeanInfo (no recompile).

**ATTRIBUTES**


| Name  | Description | Type | Mandatory | Default |
| :------------- | :------------- | :------------- | :------------- | :------------- |
| <a id="lean_imported_library-name"></a>name |  A unique name for this target.   | <a href="https://bazel.build/concepts/labels#target-names">Name</a> | required |  |
| <a id="lean_imported_library-srcs"></a>srcs |  All files of the unpacked .olean tree (typically `@<archive_repo>//:all` or a `glob`).   | <a href="https://bazel.build/concepts/labels">List of labels</a> | required |  |
| <a id="lean_imported_library-path_marker"></a>path_marker |  Anchor file inside the unpacked import root (the archive's `.lean_root`). Its parent dir becomes the LEAN_PATH entry.   | <a href="https://bazel.build/concepts/labels">Label</a> | required |  |


<a id="lean_library"></a>

## lean_library

<pre>
load("@rules_lean//lean:lean.bzl", "lean_library")

lean_library(<a href="#lean_library-name">name</a>, <a href="#lean_library-deps">deps</a>, <a href="#lean_library-srcs">srcs</a>, <a href="#lean_library-forbid_sorry">forbid_sorry</a>, <a href="#lean_library-lean_options">lean_options</a>, <a href="#lean_library-module_imports">module_imports</a>, <a href="#lean_library-module_system">module_system</a>, <a href="#lean_library-native">native</a>)
</pre>

Compile .lean sources to a persistent .olean import-root tree and expose it as LeanInfo.

**ATTRIBUTES**


| Name  | Description | Type | Mandatory | Default |
| :------------- | :------------- | :------------- | :------------- | :------------- |
| <a id="lean_library-name"></a>name |  A unique name for this target.   | <a href="https://bazel.build/concepts/labels#target-names">Name</a> | required |  |
| <a id="lean_library-deps"></a>deps |  Compiled Lean libraries this one imports. Same-top-namespace deps are staged into the compile root; disjoint ones are on LEAN_PATH. All propagate transitively in this library's LeanInfo.   | <a href="https://bazel.build/concepts/labels">List of labels</a> | optional |  `[]`  |
| <a id="lean_library-srcs"></a>srcs |  All .lean files in this library. Module path is derived from the file's path relative to its own package. Compiled in import-topological order, so list order is irrelevant (a `glob()` is fine).   | <a href="https://bazel.build/concepts/labels">List of labels</a> | required |  |
| <a id="lean_library-forbid_sorry"></a>forbid_sorry |  If True (the default), an admitted goal — `sorry`, or any tactic that elaborates to `sorryAx` — fails the build.<br><br>Lean reports `sorry` as a WARNING and exits 0, so before 0.7.0 an admitted theorem type-checked, the driver discarded the warning along with the rest of the compiler's output, and the target went green. A proof that is not a proof is the one thing a Lean ruleset must not report as passing.<br><br>Set False for a development tree that is deliberately mid-proof. It does not suppress the warning — that is now always printed — only the failure.   | Boolean | optional |  `True`  |
| <a id="lean_library-lean_options"></a>lean_options |  Options for every source of this library, as `name=value`: `["autoImplicit=false", "linter.missingDocs=true"]`. Each is passed to `lean` as `-Dname=value`, which is what a Lake package's `leanOptions` does.   | List of strings | optional |  `[]`  |
| <a id="lean_library-module_imports"></a>module_imports |  Which sources of this target each source imports, as paths relative to the package: `{"Lib/A.lean": ["Lib/B.lean"], "Lib/B.lean": []}`. When given, every source compiles in its own action, so a change rebuilds only the files that import it, directly or not, and the rest come from the cache. Without it the whole target is one action that recompiles every source on any change. Bazel has to know the imports before it reads the sources, which is why they are stated here. The `lean_imports` extension in `@rules_lean//lean:imports.bzl` writes the table from the sources. A table that lags behind the sources fails the build with a message naming the file and the import.   | <a href="https://bazel.build/rules/lib/dict">Dictionary: String -> List of strings</a> | optional |  `{}`  |
| <a id="lean_library-module_system"></a>module_system |  Set True when the sources use Lean's module system, that is, each begins with `module`. Lean then writes `X.olean.server`, `X.olean.private`, `X.ir` and `X.ir.sig` beside `X.olean`, importers need all of them, and the rule can only keep files it declares ahead of time. Every source of the target must be of the same kind: the build fails, naming the file and this attribute, when one is not.   | Boolean | optional |  `False`  |
| <a id="lean_library-native"></a>native |  If True, also keep the C code Lean generates for each source and compile it, so that a `lean_binary` with `native = True` can link this library. Every library such a binary depends on needs it.   | Boolean | optional |  `False`  |


<a id="lean_main_test"></a>

## lean_main_test

<pre>
load("@rules_lean//lean:lean.bzl", "lean_main_test")

lean_main_test(<a href="#lean_main_test-name">name</a>, <a href="#lean_main_test-deps">deps</a>, <a href="#lean_main_test-srcs">srcs</a>, <a href="#lean_main_test-data">data</a>, <a href="#lean_main_test-entry">entry</a>, <a href="#lean_main_test-forbid_sorry">forbid_sorry</a>)
</pre>



**ATTRIBUTES**


| Name  | Description | Type | Mandatory | Default |
| :------------- | :------------- | :------------- | :------------- | :------------- |
| <a id="lean_main_test-name"></a>name |  A unique name for this target.   | <a href="https://bazel.build/concepts/labels#target-names">Name</a> | required |  |
| <a id="lean_main_test-deps"></a>deps |  -   | <a href="https://bazel.build/concepts/labels">List of labels</a> | optional |  `[]`  |
| <a id="lean_main_test-srcs"></a>srcs |  All .lean files needed to compile the entry. Compiled in import-topological order, so list order is irrelevant (a `glob()` is fine).   | <a href="https://bazel.build/concepts/labels">List of labels</a> | required |  |
| <a id="lean_main_test-data"></a>data |  Non-Lean files staged at their workspace-relative path in the action's work directory. The Lean entry runs from that directory, so it can `IO.FS.readFile` them.   | <a href="https://bazel.build/concepts/labels">List of labels</a> | optional |  `[]`  |
| <a id="lean_main_test-entry"></a>entry |  Path of the entry-point .lean file (relative to the package) defining `main : IO UInt32` (test result = exit code).   | String | required |  |
| <a id="lean_main_test-forbid_sorry"></a>forbid_sorry |  If True (the default), an admitted goal — `sorry`, or any tactic that elaborates to `sorryAx` — fails the build.<br><br>Lean reports `sorry` as a WARNING and exits 0, so before 0.7.0 an admitted theorem type-checked, the driver discarded the warning along with the rest of the compiler's output, and the target went green. A proof that is not a proof is the one thing a Lean ruleset must not report as passing.<br><br>Set False for a development tree that is deliberately mid-proof. It does not suppress the warning — that is now always printed — only the failure.   | Boolean | optional |  `True`  |


<a id="lean_olean_archive"></a>

## lean_olean_archive

<pre>
load("@rules_lean//lean:lean.bzl", "lean_olean_archive")

lean_olean_archive(<a href="#lean_olean_archive-name">name</a>, <a href="#lean_olean_archive-out">out</a>, <a href="#lean_olean_archive-library">library</a>)
</pre>

Bundle a lean_library's .olean import-root tree into a deployable tarball.

**ATTRIBUTES**


| Name  | Description | Type | Mandatory | Default |
| :------------- | :------------- | :------------- | :------------- | :------------- |
| <a id="lean_olean_archive-name"></a>name |  A unique name for this target.   | <a href="https://bazel.build/concepts/labels#target-names">Name</a> | required |  |
| <a id="lean_olean_archive-out"></a>out |  Output tarball name (default `<name>.tar.gz`).   | String | optional |  `""`  |
| <a id="lean_olean_archive-library"></a>library |  The `lean_library` whose own .olean tree is archived.   | <a href="https://bazel.build/concepts/labels">Label</a> | required |  |


<a id="lean_prebuilt_library"></a>

## lean_prebuilt_library

<pre>
load("@rules_lean//lean:lean.bzl", "lean_prebuilt_library")

lean_prebuilt_library(<a href="#lean_prebuilt_library-name">name</a>, <a href="#lean_prebuilt_library-srcs">srcs</a>, <a href="#lean_prebuilt_library-path_marker">path_marker</a>)
</pre>



**ATTRIBUTES**


| Name  | Description | Type | Mandatory | Default |
| :------------- | :------------- | :------------- | :------------- | :------------- |
| <a id="lean_prebuilt_library-name"></a>name |  A unique name for this target.   | <a href="https://bazel.build/concepts/labels#target-names">Name</a> | required |  |
| <a id="lean_prebuilt_library-srcs"></a>srcs |  All files in the prebuilt-olean tree (typically `glob(["lib/**"])`).   | <a href="https://bazel.build/concepts/labels">List of labels</a> | required |  |
| <a id="lean_prebuilt_library-path_marker"></a>path_marker |  Anchor file inside the import-root directory. The marker's parent is the LEAN_PATH entry.   | <a href="https://bazel.build/concepts/labels">Label</a> | required |  |


<a id="lean_reject_test"></a>

## lean_reject_test

<pre>
load("@rules_lean//lean:lean.bzl", "lean_reject_test")

lean_reject_test(<a href="#lean_reject_test-name">name</a>, <a href="#lean_reject_test-deps">deps</a>, <a href="#lean_reject_test-src">src</a>, <a href="#lean_reject_test-expected_errors">expected_errors</a>, <a href="#lean_reject_test-lean_options">lean_options</a>)
</pre>

Pass only if Lean refuses `src` with the expected message. The test fails if the file compiles, if Lean prints other errors but not the expected ones, if an import cannot be loaded, or if Lean crashes. Use it to show that a model rules out what it should: each wrong variant is its own cached action.

**ATTRIBUTES**


| Name  | Description | Type | Mandatory | Default |
| :------------- | :------------- | :------------- | :------------- | :------------- |
| <a id="lean_reject_test-name"></a>name |  A unique name for this target.   | <a href="https://bazel.build/concepts/labels#target-names">Name</a> | required |  |
| <a id="lean_reject_test-deps"></a>deps |  Compiled Lean libraries the source imports. They are built once and shared, so many small variants of one large model each cost only their own lines.   | <a href="https://bazel.build/concepts/labels">List of labels</a> | optional |  `[]`  |
| <a id="lean_reject_test-src"></a>src |  The Lean source that must be refused.   | <a href="https://bazel.build/concepts/labels">Label</a> | required |  |
| <a id="lean_reject_test-expected_errors"></a>expected_errors |  Text that Lean's output must contain, every entry of it (e.g. `["type mismatch"]`). It is what tells the refusal you meant from any other: a file that fails for another reason does not pass. An empty list is an error.   | List of strings | required |  |
| <a id="lean_reject_test-lean_options"></a>lean_options |  Options as `name=value`, passed to `lean` as `-Dname=value`.   | List of strings | optional |  `[]`  |


<a id="lean_test"></a>

## lean_test

<pre>
load("@rules_lean//lean:lean.bzl", "lean_test")

lean_test(<a href="#lean_test-name">name</a>, <a href="#lean_test-deps">deps</a>, <a href="#lean_test-srcs">srcs</a>, <a href="#lean_test-entry">entry</a>, <a href="#lean_test-forbid_sorry">forbid_sorry</a>)
</pre>



**ATTRIBUTES**


| Name  | Description | Type | Mandatory | Default |
| :------------- | :------------- | :------------- | :------------- | :------------- |
| <a id="lean_test-name"></a>name |  A unique name for this target.   | <a href="https://bazel.build/concepts/labels#target-names">Name</a> | required |  |
| <a id="lean_test-deps"></a>deps |  Prebuilt Lean libraries. Same-top-namespace deps are staged into the compile root; disjoint ones are on LEAN_PATH.   | <a href="https://bazel.build/concepts/labels">List of labels</a> | optional |  `[]`  |
| <a id="lean_test-srcs"></a>srcs |  All .lean files in the proof tree. Module path is derived from the file's path relative to this BUILD.bazel's package. Compiled in import-topological order, so list order is irrelevant — `glob(["**/*.lean"])` is fine.   | <a href="https://bazel.build/concepts/labels">List of labels</a> | required |  |
| <a id="lean_test-entry"></a>entry |  Path of the entry-point .lean file relative to the package.   | String | required |  |
| <a id="lean_test-forbid_sorry"></a>forbid_sorry |  If True (the default), an admitted goal — `sorry`, or any tactic that elaborates to `sorryAx` — fails the build.<br><br>Lean reports `sorry` as a WARNING and exits 0, so before 0.7.0 an admitted theorem type-checked, the driver discarded the warning along with the rest of the compiler's output, and the target went green. A proof that is not a proof is the one thing a Lean ruleset must not report as passing.<br><br>Set False for a development tree that is deliberately mid-proof. It does not suppress the warning — that is now always printed — only the failure.   | Boolean | optional |  `True`  |


<a id="lean_toolchain"></a>

## lean_toolchain

<pre>
load("@rules_lean//lean:lean.bzl", "lean_toolchain")

lean_toolchain(<a href="#lean_toolchain-name">name</a>, <a href="#lean_toolchain-lean">lean</a>, <a href="#lean_toolchain-leanc">leanc</a>, <a href="#lean_toolchain-linker_files">linker_files</a>, <a href="#lean_toolchain-runtime">runtime</a>)
</pre>



**ATTRIBUTES**


| Name  | Description | Type | Mandatory | Default |
| :------------- | :------------- | :------------- | :------------- | :------------- |
| <a id="lean_toolchain-name"></a>name |  A unique name for this target.   | <a href="https://bazel.build/concepts/labels#target-names">Name</a> | required |  |
| <a id="lean_toolchain-lean"></a>lean |  -   | <a href="https://bazel.build/concepts/labels">Label</a> | required |  |
| <a id="lean_toolchain-leanc"></a>leanc |  The `leanc` of the distribution. Only native executables need it.   | <a href="https://bazel.build/concepts/labels">Label</a> | optional |  `None`  |
| <a id="lean_toolchain-linker_files"></a>linker_files |  What `leanc` reads: the bundled clang and linker, the headers and the static libraries. Only native executables need it.   | <a href="https://bazel.build/concepts/labels">Label</a> | optional |  `None`  |
| <a id="lean_toolchain-runtime"></a>runtime |  -   | <a href="https://bazel.build/concepts/labels">Label</a> | required |  |


<a id="LeanInfo"></a>

## LeanInfo

<pre>
load("@rules_lean//lean:lean.bzl", "LeanInfo")

LeanInfo(<a href="#LeanInfo-markers">markers</a>, <a href="#LeanInfo-files">files</a>, <a href="#LeanInfo-native">native</a>, <a href="#LeanInfo-objects">objects</a>)
</pre>

A Lean library: a directory of importable .olean files, exposed via a marker file whose parent directory is the LEAN_PATH entry.

**FIELDS**

| Name  | Description |
| :------------- | :------------- |
| <a id="LeanInfo-markers"></a>markers |  depset[File]: each marker's parent directory IS a LEAN_PATH entry.    |
| <a id="LeanInfo-files"></a>files |  depset[File]: all .olean files (and the marker) needed when this lib is consumed.    |
| <a id="LeanInfo-native"></a>native |  bool: whether `objects` holds this library's code and that of all its deps. Absent means False.    |
| <a id="LeanInfo-objects"></a>objects |  depset[File]: object files to link into a native executable. Absent means none.    |


<a id="LeanToolchainInfo"></a>

## LeanToolchainInfo

<pre>
load("@rules_lean//lean:lean.bzl", "LeanToolchainInfo")

LeanToolchainInfo(<a href="#LeanToolchainInfo-lean">lean</a>, <a href="#LeanToolchainInfo-runtime">runtime</a>, <a href="#LeanToolchainInfo-leanc">leanc</a>, <a href="#LeanToolchainInfo-linker_files">linker_files</a>)
</pre>

Lean 4 compiler binary + runtime tree.

**FIELDS**

| Name  | Description |
| :------------- | :------------- |
| <a id="LeanToolchainInfo-lean"></a>lean |  File: the lean compiler binary (executable).    |
| <a id="LeanToolchainInfo-runtime"></a>runtime |  depset[File]: stdlib oleans, shared libs, etc.    |
| <a id="LeanToolchainInfo-leanc"></a>leanc |  File or None: the C compiler driver that ships with Lean, for native executables.    |
| <a id="LeanToolchainInfo-linker_files"></a>linker_files |  depset[File] or None: what `leanc` reads: the bundled clang, linker, headers and static libraries.    |


<a id="lean_regen_test"></a>

## lean_regen_test

<pre>
load("@rules_lean//lean:lean.bzl", "lean_regen_test")

lean_regen_test(<a href="#lean_regen_test-name">name</a>, <a href="#lean_regen_test-srcs">srcs</a>, <a href="#lean_regen_test-entry">entry</a>, <a href="#lean_regen_test-expected">expected</a>, <a href="#lean_regen_test-out">out</a>, <a href="#lean_regen_test-deps">deps</a>, <a href="#lean_regen_test-data">data</a>, <a href="#lean_regen_test-tags">tags</a>)
</pre>

Assert a committed file matches the current `lean_emit` output.

**PARAMETERS**


| Name  | Description | Default Value |
| :------------- | :------------- | :------------- |
| <a id="lean_regen_test-name"></a>name |  target name for the generated diff_test (e.g. `regen_int_arith`). The helper `lean_emit` is named `<name>_emit`.   |  none |
| <a id="lean_regen_test-srcs"></a>srcs |  list of `.lean` source labels needed to compile the entry. Compiled in import-topological order, so list order is irrelevant (a `glob()` is fine). Must include the entry.   |  none |
| <a id="lean_regen_test-entry"></a>entry |  path of the entry-point `.lean` file (relative to the rule's package) defining `main : IO Unit`. Stdout is captured.   |  none |
| <a id="lean_regen_test-expected"></a>expected |  Bazel label of the committed file the lean_emit output is diffed against.   |  none |
| <a id="lean_regen_test-out"></a>out |  optional filename for the emitted artifact (defaults to `<name>_emit.out`).   |  `None` |
| <a id="lean_regen_test-deps"></a>deps |  optional list of `LeanInfo`-providing deps for prebuilt olean closures (passed through to `lean_emit`).   |  `None` |
| <a id="lean_regen_test-data"></a>data |  optional runtime files the entry point reads while it executes (passed through to `lean_emit`). Paths resolve relative to the emit action's working directory.   |  `None` |
| <a id="lean_regen_test-tags"></a>tags |  optional tags propagated to the generated `diff_test` target only.   |  `None` |


