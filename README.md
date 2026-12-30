<!-- Generated from //docs:README.md.tmpl. Edit that file, then: bazel run //docs:module_readme.write -->
# rules_lean

Bazel rules for [Lean 4](https://lean-lang.org/), with native [Lake](https://github.com/leanprover/lean4/tree/master/src/lake)
integration that reuses Mathlib's upstream Reservoir cache instead of forcing
each consumer to self-host a multi-gigabyte olean tarball.

- **rules**: `lean_test`, `lean_axiom_test`, `lean_reject_test`, `lean_emit`, `lean_library`, `lean_binary`, `lean_prebuilt_library`, `lean_toolchain` — see [docs/lean.md](docs/lean.md).
- **proof gates** (0.7.0): a `sorry` fails the build (`forbid_sorry`, default `True`), and `lean_axiom_test` fails it when a theorem's transitive axiom dependencies leave an allowlist. See [Gating a proof](#gating-a-proof).
- **lake integration**: `lake_workspace` repository rule + `lake` module extension — see [docs/lake.md](docs/lake.md).
- **proofs about Rust**: scripts and a GitHub action that read Rust into Lean with Charon and Aeneas — see [rust_proofs](rust_proofs/README.md).
- **RulesLean Lean library** (`lean/lib/`): structured introspection of `.olean` files (`RulesLean.Olean`) and Lake workspaces (`RulesLean.Workspace`). Internal helpers under `RulesLean.Internal.*` are unstable; treat them as opt-in and expect API churn between releases. See [lean/lib/RulesLean.lean](lean/lib/RulesLean.lean) for the entry-point doc.
- **lake_imports_manifest** target (opt-in): set `emit_imports_manifest = True` on your `lake.workspace` and `lake_workspace` builds the RulesLean library + `oleanImports` CLI and runs it over every olean in the workspace. Result lands at `@<your-lake-deps>//:lake_imports_manifest` — a TSV of `<path>\t<imported-module>` edges (~5MB / 42k edges for full mathlib), for import-graph analysis, tree-shaking, dead-code detection. **Off by default since 0.6.0**: compiling the CLI leaves a ~149MB `.lake/build/` behind (measured, darwin/arm64) in every `lake_workspace`, whether or not anything reads the manifest. The target still exists when off — it is just empty.

## Install

Add the registry to `.bazelrc`. Bazel asks registries in order, so keep it first:

```
common --registry=https://registry.tbzl.dev/
common --registry=https://bcr.bazel.build/
```

Then in `MODULE.bazel`:

```starlark
bazel_dep(name = "rules_lean", version = "0.10.0")

lake = use_extension("@rules_lean//lean:lake.bzl", "lake")
lake.workspace(
    name = "lake_deps",
    lean_toolchain  = "//:lean-toolchain",
    lakefile        = "//:lakefile.lean",
    lake_manifest   = "//:lake-manifest.json",
)
use_repo(lake, "lake_deps")
register_toolchains("@lake_deps//:lean_toolchain_def")
```

If actions run on another kind of machine than Bazel does (a Mac with Linux
remote workers, say), register `@lake_deps//toolchains:all` instead. It holds
one Lean per platform, and Bazel picks by the machine each action runs on.

If your project uses no Lake packages, you need no lakefile and no manifest.
`lake.toolchain` gives you Lean alone:

```starlark
lake = use_extension("@rules_lean//lean:lake.bzl", "lake")
lake.toolchain(
    name = "lean",
    version = "4.37.0",  # or lean_toolchain = "//:lean-toolchain"
)
use_repo(lake, "lean")
register_toolchains("@lean//:lean_toolchain_def")
```

## Quick start

Your repo root needs three Lake-convention files:

**`lean-toolchain`** — pins the Lean version (Lake and Bazel both honor it):

```
leanprover/lean4:v4.29.1
```

**`lakefile.lean`** — a deps-only lakefile listing Lake packages you want:

```lean
import Lake
open Lake DSL

package «my-project» where

require mathlib from git
  "https://github.com/leanprover-community/mathlib4.git" @ "v4.29.1"
```

**`lake-manifest.json`** — generate once with `elan`-installed `lake`, then commit:

```sh
lake update     # produces lake-manifest.json with all transitive revs pinned
```

Now any `BUILD.bazel` can typecheck Lean code against the resolved packages:

```python
load("@rules_lean//lean:lean.bzl", "lean_test")

lean_test(
    name  = "smoke",
    srcs  = ["Smoke.lean"],
    entry = "Smoke.lean",
    deps  = [
        "@lake_deps//:mathlib",
        "@lake_deps//:batteries",
    ],
)
```

```lean
-- Smoke.lean
import Mathlib.Data.Finset.Basic
example : (∅ : Finset Nat).card = 0 := Finset.card_empty
```

`bazel test //:smoke` will, on first run: download the Lean toolchain, run
`lake update`, run `lake exe cache get` (Reservoir-cached mathlib oleans),
and typecheck `Smoke.lean`.

## One action per file

By default a `lean_library` is one action: change any source and all of them
compile again. Give the library the table of which file imports which, and each
file gets its own action. A change then rebuilds only the files that import it,
and Bazel runs independent files in parallel, on remote workers too.

```starlark
# MODULE.bazel
lean_imports = use_extension("@rules_lean//lean:imports.bzl", "lean_imports")
lean_imports.table(
    name = "lean_imports",
    packages = ["//proofs:BUILD.bazel"],
)
use_repo(lean_imports, "lean_imports")

# proofs/BUILD.bazel
load("@lean_imports//:imports.bzl", "MODULE_IMPORTS")

lean_library(
    name = "proofs",
    srcs = glob(["**/*.lean"]),
    module_imports = MODULE_IMPORTS[package_name()],
)
```

The extension reads the import lines at the top of each source and reads them
again when a source changes. Measured on 12 files with four cores: a build
from nothing takes about as long either way (6 to 7 s against 6 s), and a
change to one file that nothing imports took 2 s against 5.5 s. The gain grows
with the size of the library, and with a remote cache or remote workers.

## Gating a proof

A green `lean_test` means the code type-checks. It does **not** mean anything
was proved: `sorry` is a warning, `lean` exits 0 on it, and until 0.7.0 that
warning was discarded. Two rules close the gap, and neither needs Mathlib.

```python
load("@rules_lean//lean:lean.bzl", "lean_axiom_test", "lean_test")

# `forbid_sorry` defaults True — an admitted goal anywhere in `srcs` is red.
lean_test(
    name = "proofs_test",
    srcs = glob(["**/*.lean"]),
    entry = "Root.lean",
)

# Every named theorem's TRANSITIVE axiom dependencies must be in the allowlist.
lean_axiom_test(
    name = "axioms_test",
    srcs = glob(["**/*.lean"]),
    theorems = [
        "MyProject.main_theorem",
        "MyProject.confluence",
    ],
    # allowed_axioms defaults to [propext, Classical.choice, Quot.sound].
)
```

`lean_axiom_test` generates a Lean module and checks at elaboration time with
`Lean.collectAxioms` — the same API behind `#print axioms`, so it agrees with a
hand audit by construction. The default allowlist is Lean's three standard
axioms; what it **excludes** is the point:

| Axiom | What its presence means |
| --- | --- |
| `sorryAx` | An admitted goal. The theorem is not proved. |
| `Lean.ofReduceBool` | A `native_decide` — the claim rests on the compiler and runtime, not the kernel. |

Tightening the allowlist is the interesting direction. A theorem that needs
only `[propext, Quot.sound]` today and quietly picks up `Classical.choice`
tomorrow has changed, and `allowed_axioms = ["propext", "Quot.sound"]` is what
reports it.

Auditing a compiled dep instead of sources — name the modules to import:

```python
lean_axiom_test(
    name = "axioms_test",
    deps = [":my_library"],
    imports = ["MyProject"],
    theorems = ["MyProject.main_theorem"],
)
```

Auditing whole modules, so that a theorem added later is covered without
being named:

```python
lean_axiom_test(
    name = "all_axioms_test",
    deps = [":my_library"],
    modules = ["MyProject.Core", "MyProject.Main"],
)
```

Every declaration of those modules is checked, and a failure names the ones at
fault.

See [`examples/axiom_audit`](examples/axiom_audit) for all three, with the negative
tests that prove each gate actually fires.

### A native executable

`lean_binary` runs its entry with `lean --run` by default. With `native = True`
it becomes a real executable, compiled from the C code Lean generates and
linked with the `leanc` that ships with Lean:

```python
lean_library(
    name = "core",
    srcs = glob(["Core/**/*.lean"]),
    native = True,
)

lean_binary(
    name = "tool",
    srcs = ["Main.lean"],
    entry = "Main.lean",
    native = True,
    deps = [":core"],
)
```

It starts at once and needs no Lean at run time. Every library it depends on
needs `native = True`. See [`examples/native`](examples/native).

A Lake package can be linked too, when Bazel compiles it: name it in both
`action_packages` and `native_packages` of `lake.workspace`.

```starlark
lake.workspace(
    name = "lake_deps",
    action_packages = ["batteries"],
    native_packages = ["batteries"],
    ...
)
```

A package that Lake builds while the repository is fetched, such as Mathlib
with its downloaded compiled files, cannot be linked this way.

### Showing that a file is refused

A model is only as good as what it rules out. `lean_reject_test` passes only
when Lean refuses a file, and with the message you expect:

```python
lean_reject_test(
    name = "wrong_variant_is_refused_test",
    src = "WrongVariant.lean",
    deps = [":model"],
    expected_errors = ["type mismatch"],
)
```

It fails if the file compiles, if Lean gives other errors but not the expected
one, if an import is missing, or if Lean crashes. The model is compiled once,
as a `lean_library`, and each variant is its own cached action. See
[`examples/reject`](examples/reject).

## How it works

`lake_workspace` is a Bazel repository rule that:

1. Reads `lean-toolchain`, downloads the matching Lean tarball
   (sha256-pinned for [known versions](lean/private/known_lean_versions.bzl)).
2. Stages your `lakefile` + `lake-manifest.json` into the external repo.
3. Runs `lake update` to materialize all transitive Lake package checkouts at
   the manifest-pinned revs.
4. If mathlib is in the dep graph, runs `lake exe cache get` to fetch
   prebuilt oleans from the upstream Reservoir cache.
5. Generates a `BUILD.bazel` exposing each resolved Lake package as its own
   `lean_prebuilt_library` (target name = Lake's directory name:
   `:mathlib`, `:batteries`, `:Cli`, `:LeanSearchClient`, …).

### What's hermetic

| Layer                | Pinned by                                                |
| -------------------- | -------------------------------------------------------- |
| Lean toolchain       | `sha256` in [`lean/private/known_lean_versions.bzl`](lean/private/known_lean_versions.bzl) |
| Lake dep git revs    | Your committed `lake-manifest.json` (Lake's lockfile)    |
| Mathlib oleans       | Content-addressed by mathlib commit in Reservoir cache (verified by Lake) |

For Lake packages **not** covered by the Reservoir cache (anything outside
mathlib's transitive deps), pass `allow_source_build = True` to `lake.workspace`
— the rule then runs `lake build <pkg>` to compile oleans from source. Slow
but unavoidable for custom deps.

Or have Bazel compile the package. Name it in `action_packages`, and its
sources become a `lean_library` with one action per file, built, cached and
run remotely like your own targets:

```starlark
lake.workspace(
    name = "lake_deps",
    action_packages = ["batteries"],
    ...
)
```

The label stays `@lake_deps//:batteries`. This is for packages of plain Lean
sources configured in `lakefile.toml`.

### What's not (yet) hermetic

- A Lean version that isn't pinned in `known_lean_versions.bzl`, and a
  download from your `olean_cache`, are fetched unverified unless you give
  their checksums: `lean_sha256` and `olean_cache_sha256` on `lake.workspace`.
  The warning for an unverified download prints the line to add.
- `lake update` reaches the network. The lake-manifest.json constrains
  *what* gets resolved, but the network has to be there. Bazel's normal
  repository-cache mitigates the cost on rebuilds.

## Compatibility

- **Bazel**: 7.4+, bzlmod required.
- **Lean**: 4.29.1 and 4.32.2 exercised; `lean_axiom_test` and the `sorry`
  gate are verified on both. Other versions: add the platform sha256 to
  [`lean/private/known_lean_versions.bzl`](lean/private/known_lean_versions.bzl)
  (compute with `curl -fsSL <url> | shasum -a 256`).
- **Platforms**: darwin_aarch64, darwin_x86_64, linux_x86_64, linux_aarch64.

## Executable dependencies

A `lean_binary` retains its declared compiled dependency closure in its runtime
import root. This includes transitive libraries and modules sharing a top-level
namespace with the executable. Downstream consumers receive this behavior from
the published rule; they do not need a root-only module override.

## Contributing

Rule reference docs (`docs/lean.md`, `docs/lake.md`) are stardoc-generated
from the `.bzl` docstrings and committed to source. After editing a rule
docstring, regenerate:

```sh
bazel run //docs:update
```

CI gates this via `bazel test //docs/...` (diff_test against the committed
output).

## License

MIT.
