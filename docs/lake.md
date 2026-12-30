<!-- Generated with Stardoc: http://skydoc.bazel.build -->

Lake integration for rules_lean.

`lake_workspace` is a repository rule that materializes any Lake workspace
(lakefile + lake-manifest.json) into a Bazel-managed external repo,
downloads the matching Lean toolchain, resolves Lake packages, and exposes
each resolved package as its own `lean_prebuilt_library` target.

Generated targets in `@<name>//:`:

  - `:lean_toolchain` / `:lean_toolchain_def` — register via
    `register_toolchains(...)`. This is the Lean for the machine Bazel runs
    on, whatever machine an action runs on.
  - `//toolchains:all` — one toolchain per platform Lean ships for (Linux and
    macOS, x86_64 and arm64), each limited to the execution platforms it runs
    on. Register this one instead when actions run on another kind of machine
    than Bazel does, such as a Mac with Linux remote workers. A platform's
    Lean is downloaded only when a build uses it.
  - `:<package>` — one `lean_prebuilt_library` per Lake package found under
    `.lake/packages/<package>/`. Target names preserve Lake's directory
    casing (e.g. `:mathlib`, `:batteries`, `:Cli`, `:LeanSearchClient`).
    Consumers depend on multiple packages by listing all needed names.

Deps are materialized from the pinned `lake-manifest.json` (never via `lake
update` — see `_lake_workspace_impl`). Fast path for mathlib-based workspaces:
if `.lake/packages/mathlib/` is present, the rule runs `lake exe cache get`
(tree-shaken by `cache_roots`) to pull prebuilt oleans from the Reservoir
cache (covering mathlib + its transitive deps). For non-mathlib packages and
workspaces, `lake build` produces oleans from source.

Use via the module extension:

    lake = use_extension("@rules_lean//lean:lake.bzl", "lake")
    lake.workspace(
        name = "lake_deps",
        lean_toolchain = "//:lean-toolchain",
        lakefile = "//:lakefile.lean",
        lake_manifest = "//:lake-manifest.json",
    )
    use_repo(lake, "lake_deps")
    register_toolchains("@lake_deps//:lean_toolchain_def")

    # In a BUILD.bazel:
    lean_test(
        name = "smoke",
        srcs = ["Smoke.lean"],
        entry = "Smoke.lean",
        deps = ["@lake_deps//:mathlib", "@lake_deps//:batteries"],
    )

A project with no Lake packages needs no lakefile and no manifest:

    lake.toolchain(name = "lean", version = "4.37.0")
    use_repo(lake, "lean")
    register_toolchains("@lean//:lean_toolchain_def")

Hermeticity:
  - The Lean toolchain is downloaded with a known sha256 (see
    private/known_lean_versions.bzl) when the version is pinned there.
    Unpinned versions download unverified (warning emitted).
  - Lake dep revs are pinned by the user's committed lake-manifest.json.
  - Mathlib oleans (when applicable) are content-addressed by mathlib's
    commit hash in the upstream Reservoir cache; integrity is verified by
    Lake.

Constraints on the lakefile passed in:
  - Should be a *deps-only* lakefile (the rule creates a placeholder
    package source). Build directives (`lean_lib`, `lean_exe`) for the
    user's own code don't belong here — those live in Bazel BUILD files
    via the `lean_test` / `lean_emit` rules.

<a id="lake_workspace"></a>

## lake_workspace

<pre>
load("@rules_lean//lean:lake.bzl", "lake_workspace")

lake_workspace(<a href="#lake_workspace-name">name</a>, <a href="#lake_workspace-action_packages">action_packages</a>, <a href="#lake_workspace-allow_source_build">allow_source_build</a>, <a href="#lake_workspace-cache_roots">cache_roots</a>, <a href="#lake_workspace-emit_imports_manifest">emit_imports_manifest</a>,
               <a href="#lake_workspace-lake_manifest">lake_manifest</a>, <a href="#lake_workspace-lakefile">lakefile</a>, <a href="#lake_workspace-lean_dist_lake">lean_dist_lake</a>, <a href="#lake_workspace-lean_dist_platform_toolchains">lean_dist_platform_toolchains</a>,
               <a href="#lake_workspace-lean_dist_toolchain">lean_dist_toolchain</a>, <a href="#lake_workspace-lean_toolchain">lean_toolchain</a>, <a href="#lake_workspace-native_packages">native_packages</a>, <a href="#lake_workspace-olean_cache">olean_cache</a>,
               <a href="#lake_workspace-olean_cache_packages">olean_cache_packages</a>, <a href="#lake_workspace-olean_cache_sha256">olean_cache_sha256</a>)
</pre>

Materializes a Lake workspace as a Bazel external repo. Produces `:lean_toolchain_def` + one `lean_prebuilt_library` per resolved Lake package (target name = Lake's directory name).

**ATTRIBUTES**


| Name  | Description | Type | Mandatory | Default |
| :------------- | :------------- | :------------- | :------------- | :------------- |
| <a id="lake_workspace-name"></a>name |  A unique name for this repository.   | <a href="https://bazel.build/concepts/labels#target-names">Name</a> | required |  |
| <a id="lake_workspace-action_packages"></a>action_packages |  Packages to compile with Bazel actions, one per source file, and not with `lake build` while the repository is fetched. Their compiled files are then cached and built remotely like any other target. For packages of plain Lean sources configured in `lakefile.toml`. A package with thousands of files and its own download of compiled files, such as Mathlib, is better left to that download.   | List of strings | optional |  `[]`  |
| <a id="lake_workspace-allow_source_build"></a>allow_source_build |  If True, run `lake build <pkg>` for every package whose oleans aren't covered by `lake exe cache get`. Slow for large packages (mathlib from source is ~30 min); fast and necessary for custom Lake deps that have no upstream cache.   | Boolean | optional |  `False`  |
| <a id="lake_workspace-cache_roots"></a>cache_roots |  Module specs to TREE-SHAKE mathlib's olean download to — the roots your workspace actually imports (e.g. ["Mathlib.Data.List.Infix", "Mathlib.Order.Basic"]). Passed to `lake exe cache get <roots>`, which mathlib's cache CLI resolves via `filterByRootModules` to those roots PLUS their transitive closure — so the set is always sound; you cannot under-fetch a module you import.<br><br>Empty (the default) fetches ALL of mathlib, which is what every consumer did before this attr existed. That is rarely what you want: measured against mathlib @ v4.30.0-rc2 (7933 modules, ~2.0 GB of olean+ilean), a Lean→SQL emitter needing 6 roots pulls 1302 modules / 324 MB — an 84% saving. Adding a CategoryTheory + Lie-algebra lane on top cost only +102 MB, so the win is in NOT fetching the other 6373 modules, not in trimming what you import.<br><br>Specs resolve against the src search path, so `Mathlib.Data.List.Infix` and `Mathlib/Data/List/Infix.lean` both work. Ignored for workspaces without mathlib (their `cache` exe does not exist).   | List of strings | optional |  `[]`  |
| <a id="lake_workspace-emit_imports_manifest"></a>emit_imports_manifest |  If True, populate `@<ws>//:lake_imports_manifest` (the `<olean-path>\t<imported-module>` TSV over every resolved package). Off by default because producing it first compiles the RulesLean `oleanImports` CLI with the consumer's Lean toolchain, which leaves a ~149 MB `.lake/build/` behind PER lake_workspace (measured, darwin/arm64, Lean v4.30.0-rc2). The manifest is a niche introspection aid ("what does olean X import?") and nothing needs it to build Lean code, so the default is not to pay for it.<br><br>The target and the `.tsv` exist either way — empty when off — so flipping this attr never breaks a consumer's BUILD file, only the contents it reads.   | Boolean | optional |  `False`  |
| <a id="lake_workspace-lake_manifest"></a>lake_manifest |  The committed lake-manifest.json (pins git revs of every Lake dep).   | <a href="https://bazel.build/concepts/labels">Label</a> | required |  |
| <a id="lake_workspace-lakefile"></a>lakefile |  The lakefile (deps-only — no library/exe directives for the user's own code).   | <a href="https://bazel.build/concepts/labels">Label</a> | required |  |
| <a id="lake_workspace-lean_dist_lake"></a>lean_dist_lake |  The shared toolchain's `bin/lake` (for fetch-time `lake` runs).   | <a href="https://bazel.build/concepts/labels">Label</a> | required |  |
| <a id="lake_workspace-lean_dist_platform_toolchains"></a>lean_dist_platform_toolchains |  The `lean_toolchain` of each platform's distribution, keyed to its platform name. They become `//toolchains:all`, one `toolchain()` per execution platform. Never read at fetch time.   | <a href="https://bazel.build/rules/lib/dict">Dictionary: Label -> String</a> | optional |  `{}`  |
| <a id="lake_workspace-lean_dist_toolchain"></a>lean_dist_toolchain |  The shared `lean_toolchain` rule; the workspace re-declares a `toolchain()` pointing at it and aliases `:lean_toolchain` to it.   | <a href="https://bazel.build/concepts/labels">Label</a> | required |  |
| <a id="lake_workspace-lean_toolchain"></a>lean_toolchain |  The `lean-toolchain` file. Drives both Lake's toolchain choice and the Lean binary Bazel downloads.   | <a href="https://bazel.build/concepts/labels">Label</a> | required |  |
| <a id="lake_workspace-native_packages"></a>native_packages |  Packages of `action_packages` that a `lean_binary(native = True)` can link. Each gets `native = True` on its library: Lean's C for every source file is kept, and compiled when an executable needs it. A package they require must be listed as well.   | List of strings | optional |  `[]`  |
| <a id="lake_workspace-olean_cache"></a>olean_cache |  Base URL/path for prebuilt-olean tarballs (a private cache — never public by default). The LEAN_OLEAN_CACHE repo_env overrides it. Empty → packages without an upstream cache fall back to source build.   | String | optional |  `""`  |
| <a id="lake_workspace-olean_cache_packages"></a>olean_cache_packages |  Lake packages to fetch from the olean cache instead of source-building (e.g. ["cslib"]). Needs a configured cache base; artifact path is <base>/<pkg>-<rev12>-<leanver>-<platform>.tar.gz (the .lake/build tree).   | List of strings | optional |  `[]`  |
| <a id="lake_workspace-olean_cache_sha256"></a>olean_cache_sha256 |  The sha256 of each olean cache download, keyed by its file name (`<package>-<rev12>-<leanversion>-<platform>.tar.gz`). A download that is named here is verified. One that is not is fetched unverified, and the warning prints the line to add.   | <a href="https://bazel.build/rules/lib/dict">Dictionary: String -> String</a> | optional |  `{}`  |


<a id="lean_dist"></a>

## lean_dist

<pre>
load("@rules_lean//lean:lake.bzl", "lean_dist")

lean_dist(<a href="#lean_dist-name">name</a>, <a href="#lean_dist-platform">platform</a>, <a href="#lean_dist-sha256">sha256</a>, <a href="#lean_dist-version">version</a>)
</pre>

Extracts the Lean toolchain once; shared by all lake.workspace repos of the same version (deduplicates the multi-GB toolchain across workspaces).

**ATTRIBUTES**


| Name  | Description | Type | Mandatory | Default |
| :------------- | :------------- | :------------- | :------------- | :------------- |
| <a id="lean_dist-name"></a>name |  A unique name for this repository.   | <a href="https://bazel.build/concepts/labels#target-names">Name</a> | required |  |
| <a id="lean_dist-platform"></a>platform |  The platform to download for. Empty: the machine Bazel runs on.   | String | optional |  `""`  |
| <a id="lean_dist-sha256"></a>sha256 |  The archive's sha256 per platform, for a version rules_lean does not pin.   | <a href="https://bazel.build/rules/lib/dict">Dictionary: String -> String</a> | optional |  `{}`  |
| <a id="lean_dist-version"></a>version |  Lean version tag (e.g. 'v4.30.0-rc2').   | String | required |  |


<a id="lake"></a>

## lake

<pre>
lake = use_extension("@rules_lean//lean:lake.bzl", "lake")
lake.toolchain(<a href="#lake.toolchain-name">name</a>, <a href="#lake.toolchain-lean_sha256">lean_sha256</a>, <a href="#lake.toolchain-lean_toolchain">lean_toolchain</a>, <a href="#lake.toolchain-version">version</a>)
lake.workspace(<a href="#lake.workspace-name">name</a>, <a href="#lake.workspace-action_packages">action_packages</a>, <a href="#lake.workspace-allow_source_build">allow_source_build</a>, <a href="#lake.workspace-cache_roots">cache_roots</a>, <a href="#lake.workspace-emit_imports_manifest">emit_imports_manifest</a>,
               <a href="#lake.workspace-lake_manifest">lake_manifest</a>, <a href="#lake.workspace-lakefile">lakefile</a>, <a href="#lake.workspace-lean_sha256">lean_sha256</a>, <a href="#lake.workspace-lean_toolchain">lean_toolchain</a>, <a href="#lake.workspace-native_packages">native_packages</a>, <a href="#lake.workspace-olean_cache">olean_cache</a>,
               <a href="#lake.workspace-olean_cache_packages">olean_cache_packages</a>, <a href="#lake.workspace-olean_cache_sha256">olean_cache_sha256</a>)
</pre>


**TAG CLASSES**

<a id="lake.toolchain"></a>

### toolchain

A Lean toolchain for a project with no Lake packages: no lakefile and no manifest. Creates the repository `name` with `:lean_toolchain_def` and `//toolchains:all`, the same targets a `lake.workspace` has.

**Attributes**

| Name  | Description | Type | Mandatory | Default |
| :------------- | :------------- | :------------- | :------------- | :------------- |
| <a id="lake.toolchain-name"></a>name |  The name of the repository to create.   | <a href="https://bazel.build/concepts/labels#target-names">Name</a> | required |  |
| <a id="lake.toolchain-lean_sha256"></a>lean_sha256 |  The sha256 of the Lean release archive per platform (`linux_x86_64`, `linux_aarch64`, `darwin_x86_64`, `darwin_aarch64`), for a Lean version this release of rules_lean does not pin. Without it such a version is downloaded unverified, and the warning prints the line to add here.   | <a href="https://bazel.build/rules/lib/dict">Dictionary: String -> String</a> | optional |  `{}`  |
| <a id="lake.toolchain-lean_toolchain"></a>lean_toolchain |  A `lean-toolchain` file to read the version from, so that Bazel and an editor agree on it. Give this or `version`.   | <a href="https://bazel.build/concepts/labels">Label</a> | optional |  `None`  |
| <a id="lake.toolchain-version"></a>version |  The Lean version, such as `4.37.0`. `v4.37.0` and `leanprover/lean4:v4.37.0` mean the same. Give this or `lean_toolchain`.   | String | optional |  `""`  |

<a id="lake.workspace"></a>

### workspace

**Attributes**

| Name  | Description | Type | Mandatory | Default |
| :------------- | :------------- | :------------- | :------------- | :------------- |
| <a id="lake.workspace-name"></a>name |  -   | <a href="https://bazel.build/concepts/labels#target-names">Name</a> | required |  |
| <a id="lake.workspace-action_packages"></a>action_packages |  Packages to compile with Bazel actions, one per source file, and not with `lake build` while the repository is fetched. See the repo rule's attr.   | List of strings | optional |  `[]`  |
| <a id="lake.workspace-allow_source_build"></a>allow_source_build |  -   | Boolean | optional |  `False`  |
| <a id="lake.workspace-cache_roots"></a>cache_roots |  Module specs to tree-shake mathlib's olean download to (the roots this workspace imports). Resolved to those roots PLUS their transitive closure, so the fetch cannot miss something you import. Empty → fetch ALL of mathlib (~2.0 GB at v4.30.0-rc2). See the repo rule's attr.   | List of strings | optional |  `[]`  |
| <a id="lake.workspace-emit_imports_manifest"></a>emit_imports_manifest |  Populate `@<ws>//:lake_imports_manifest`. Off by default: producing it compiles the RulesLean `oleanImports` CLI (~149 MB of `.lake/build/`) per workspace, and building Lean code never needs it. The target exists either way — empty when off. See the repo rule's attr.   | Boolean | optional |  `False`  |
| <a id="lake.workspace-lake_manifest"></a>lake_manifest |  -   | <a href="https://bazel.build/concepts/labels">Label</a> | required |  |
| <a id="lake.workspace-lakefile"></a>lakefile |  -   | <a href="https://bazel.build/concepts/labels">Label</a> | required |  |
| <a id="lake.workspace-lean_sha256"></a>lean_sha256 |  The sha256 of the Lean release archive per platform (`linux_x86_64`, `linux_aarch64`, `darwin_x86_64`, `darwin_aarch64`), for a Lean version this release of rules_lean does not pin. Without it such a version is downloaded unverified, and the warning prints the line to add here.   | <a href="https://bazel.build/rules/lib/dict">Dictionary: String -> String</a> | optional |  `{}`  |
| <a id="lake.workspace-lean_toolchain"></a>lean_toolchain |  -   | <a href="https://bazel.build/concepts/labels">Label</a> | required |  |
| <a id="lake.workspace-native_packages"></a>native_packages |  Packages of `action_packages` that a `lean_binary(native = True)` can link. See the repo rule's attr.   | List of strings | optional |  `[]`  |
| <a id="lake.workspace-olean_cache"></a>olean_cache |  Base URL/path for prebuilt-olean tarballs (private; overridden by the LEAN_OLEAN_CACHE repo_env). Empty → source-build packages with no cache.   | String | optional |  `""`  |
| <a id="lake.workspace-olean_cache_packages"></a>olean_cache_packages |  Lake packages to fetch from the olean cache instead of building.   | List of strings | optional |  `[]`  |
| <a id="lake.workspace-olean_cache_sha256"></a>olean_cache_sha256 |  The sha256 of each olean cache download, keyed by its file name. See the repo rule's attr.   | <a href="https://bazel.build/rules/lib/dict">Dictionary: String -> String</a> | optional |  `{}`  |


