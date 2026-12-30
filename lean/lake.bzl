"""Lake integration for rules_lean.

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
"""

load("//lean:imports.bzl", "parse_imports", "starts_with_module")
load("//lean/private:known_lean_versions.bzl", "KNOWN_LEAN_VERSIONS", "PLATFORM_ASSETS")

LEAN_RELEASE_BASE = "https://github.com/leanprover/lean4/releases/download"

def _detect_platform(rctx):
    os_name = rctx.os.name.lower()
    arch = rctx.os.arch.lower()
    if "mac" in os_name or "darwin" in os_name:
        if arch in ("aarch64", "arm64"):
            return "darwin_aarch64"
        return "darwin_x86_64"
    if "linux" in os_name:
        if arch in ("aarch64", "arm64"):
            return "linux_aarch64"
        return "linux_x86_64"
    fail("rules_lean: unsupported platform os=%s arch=%s" % (os_name, arch))

# The platforms Lean publishes a toolchain for, and the constraints an execution
# platform must have for that toolchain to run on it.
_PLATFORM_CONSTRAINTS = {
    "darwin_aarch64": ["@platforms//os:macos", "@platforms//cpu:aarch64"],
    "darwin_x86_64": ["@platforms//os:macos", "@platforms//cpu:x86_64"],
    "linux_aarch64": ["@platforms//os:linux", "@platforms//cpu:aarch64"],
    "linux_x86_64": ["@platforms//os:linux", "@platforms//cpu:x86_64"],
}

def _parse_lean_toolchain(content):
    """Parse a `lean-toolchain` file. Returns the version tag (with leading 'v')."""
    line = content.strip().split("\n")[0].strip()
    if ":" not in line:
        fail("lean-toolchain: expected 'leanprover/lean4:vX.Y.Z', got %r" % line)
    _, version = line.split(":", 1)
    version = version.strip()
    if not version.startswith("v"):
        version = "v" + version
    return version

def _download_lean(rctx, version, platform):
    """Download the toolchain. Returns whether a sha256 verified it."""
    asset_template = PLATFORM_ASSETS.get(platform)
    if not asset_template:
        fail("rules_lean: no asset template for platform %s" % platform)
    asset = asset_template.format(v = version.lstrip("v"))
    known = KNOWN_LEAN_VERSIONS.get(version, {}).get(platform, "")
    given = rctx.attr.sha256.get(platform, "")
    if known and given and known != given:
        fail(("rules_lean: lean_sha256 gives {given} for Lean {v} on {p}, but rules_lean " +
              "pins {known} for it. Remove the entry: this version is already verified.").format(
            given = given,
            v = version,
            p = platform,
            known = known,
        ))
    sha = known or given
    url = "{base}/{ver}/{asset}".format(base = LEAN_RELEASE_BASE, ver = version, asset = asset)
    downloaded = rctx.download_and_extract(
        url = url,
        sha256 = sha,
        output = "lean_toolchain",
        stripPrefix = asset.removesuffix(".zip"),
    )
    if not sha:
        # buildifier: disable=print
        print(("rules_lean: WARNING: Lean {v} for {p} was downloaded without a checksum, " +
               "because this release of rules_lean has none for it. To have it verified, " +
               "add to lake.workspace:\n    lean_sha256 = {{\"{p}\": \"{sha}\"}},").format(
            v = version,
            p = platform,
            sha = downloaded.sha256,
        ))
    return bool(sha)

# ── Shared Lean toolchain distribution ────────────────────────────────────────
# A standalone repo that extracts the Lean toolchain ONCE per (version, platform).
# Every `lake.workspace` then references this instead of extracting its own 2.5G
# copy — the lake extension creates one `lean_dist` per distinct lean-toolchain
# version and wires each workspace to it. Without this, N lake.workspace tags ×
# M output bases each carry a full toolchain (the source of the multi-GB blowup).
_DIST_BUILD = '''\
load("@rules_lean//lean:lean.bzl", "lean_toolchain")

package(default_visibility = ["//visibility:public"])

filegroup(name = "lean_bin", srcs = ["lean_toolchain/bin/lean"])

# What `lean` reads when it compiles or runs a module: itself, its shared
# libraries and the compiled standard library. Left out are the files only a
# linker, an editor or Lake needs (static libraries, `.ilean`, headers, the
# bundled clang and LLVM, the other tools in bin/), about a quarter of the
# toolchain's bytes. They are in `:everything`.
filegroup(
    name = "runtime",
    srcs = glob(
        [
            "lean_toolchain/lib/lean/**",
            # macOS keeps the C++ runtime that `lean` loads beside lib/lean.
            "lean_toolchain/lib/*.dylib",
        ],
        exclude = [
            "lean_toolchain/lib/lean/**/*.a",
            "lean_toolchain/lib/lean/**/*.ilean",
            "lean_toolchain/lib/libLLVM*",
            "lean_toolchain/lib/libclang*",
        ],
        allow_empty = True,
    ) + ["lean_toolchain/bin/lean"],
)

filegroup(
    name = "everything",
    srcs = glob(
        [
            "lean_toolchain/bin/**",
            "lean_toolchain/lib/**",
            "lean_toolchain/include/**",
        ],
        allow_empty = True,
    ),
)

# What `leanc` reads to compile and link a native executable: the bundled
# clang and linker, the C headers and the static libraries.
filegroup(
    name = "linker",
    srcs = glob(
        [
            "lean_toolchain/bin/leanc",
            "lean_toolchain/bin/clang",
            "lean_toolchain/bin/ld.lld",
            "lean_toolchain/bin/ld64.lld",
            "lean_toolchain/bin/llvm-ar",
            "lean_toolchain/include/**",
            "lean_toolchain/lib/*",
            "lean_toolchain/lib/clang/**",
            "lean_toolchain/lib/glibc/**",
            "lean_toolchain/lib/libc/**",
            "lean_toolchain/lib/lean/*.a",
            "lean_toolchain/lib/lean/*.so",
            "lean_toolchain/lib/lean/*.dylib",
        ],
        allow_empty = True,
    ),
)

filegroup(name = "leanc_bin", srcs = ["lean_toolchain/bin/leanc"])

lean_toolchain(
    name = "lean_toolchain",
    lean = ":lean_bin",
    leanc = ":leanc_bin",
    linker_files = ":linker",
    runtime = ":runtime",
)

toolchain(
    name = "lean_toolchain_def",
    toolchain = ":lean_toolchain",
    toolchain_type = "@rules_lean//lean:toolchain_type",
)

# Lake binary, exposed so each lake.workspace can find it (fetch-time `lake` runs)
# without owning a toolchain copy.
exports_files(["lean_toolchain/bin/lake"])
'''

def _lean_dist_impl(rctx):
    pinned = _download_lean(rctx, rctx.attr.version, rctx.attr.platform or _detect_platform(rctx))
    rctx.file("BUILD.bazel", _DIST_BUILD)

    # With a pinned sha256 the contents depend on the version and platform only.
    # Saying so lets Bazel keep the extracted toolchain in its repo contents cache
    # and share it between output bases. Bazel before 8.3 has no `repo_metadata`.
    if pinned and hasattr(rctx, "repo_metadata"):
        return rctx.repo_metadata(reproducible = True)
    return None

lean_dist = repository_rule(
    implementation = _lean_dist_impl,
    attrs = {
        "version": attr.string(
            mandatory = True,
            doc = "Lean version tag (e.g. 'v4.30.0-rc2').",
        ),
        "platform": attr.string(
            default = "",
            values = [""] + sorted(_PLATFORM_CONSTRAINTS.keys()),
            doc = "The platform to download for. Empty: the machine Bazel runs on.",
        ),
        "sha256": attr.string_dict(
            default = {},
            doc = "The archive's sha256 per platform, for a version rules_lean does not pin.",
        ),
    },
    doc = "Extracts the Lean toolchain once; shared by all lake.workspace repos of " +
          "the same version (deduplicates the multi-GB toolchain across workspaces).",
)

def _stage_lake_workspace(rctx):
    """Stage lakefile + manifest + lean-toolchain + placeholder package source into lake_ws/."""

    # Use the user's actual filenames so Lake recognizes them.
    lakefile_basename = rctx.path(rctx.attr.lakefile).basename
    manifest_basename = rctx.path(rctx.attr.lake_manifest).basename

    rctx.symlink(rctx.attr.lakefile, "lake_ws/" + lakefile_basename)
    rctx.symlink(rctx.attr.lake_manifest, "lake_ws/" + manifest_basename)
    rctx.symlink(rctx.attr.lean_toolchain, "lake_ws/lean-toolchain")

    # Lake refuses to operate without at least one source file matching the
    # package. The placeholder is a minimal valid Lean module.
    rctx.file("lake_ws/_RulesLeanPlaceholder.lean", "-- generated by rules_lean\n")

def _run_lake(rctx, args, timeout, env):
    lake_bin = str(rctx.path(rctx.attr.lean_dist_lake))
    result = rctx.execute(
        [lake_bin] + args,
        working_directory = "lake_ws",
        environment = env,
        timeout = timeout,
        quiet = False,
    )
    return result

def _lake_env(rctx):
    bin_dir = rctx.path(rctx.attr.lean_dist_lake).dirname
    return {
        "PATH": "{bin}:{rest}".format(bin = bin_dir, rest = rctx.os.environ.get("PATH", "/usr/bin:/bin")),
        "LEAN_HOME": str(bin_dir.dirname),
        "ELAN_TOOLCHAINS": "",  # discourage elan from intervening
        # mathlib's `cache get` defaults to the user-wide ~/.cache/mathlib and
        # rewrites a fixed `curl.cfg` and `.ltar` names there, so two workspaces
        # fetched concurrently delete or truncate each other's files. Give each
        # workspace its own cache.
        "MATHLIB_CACHE_DIR": str(rctx.path("mathlib_cache")),
    }

def _list_lake_packages(rctx):
    """Return list of package directory names under lake_ws/.lake/packages/."""
    pkgs_dir = rctx.path("lake_ws/.lake/packages")
    if not pkgs_dir.exists:
        return []
    result = rctx.execute(["ls", "-1", str(pkgs_dir)])
    if result.return_code != 0:
        return []
    return [line for line in result.stdout.strip().split("\n") if line]

def _write_package_markers(rctx, packages):
    """Drop a `.marker` file at each package's olean root for lean_prebuilt_library.

    Returns the list of (package_name, lib_dir) that actually have oleans.
    """
    ready = []
    for pkg in packages:
        lib = "lake_ws/.lake/packages/{pkg}/.lake/build/lib/lean".format(pkg = pkg)
        if not rctx.path(lib).exists:
            continue
        rctx.file("{lib}/.marker".format(lib = lib), "")
        ready.append((pkg, lib))
    return ready

# ── Packages compiled by Bazel actions ────────────────────────────────────────
# A package named in `action_packages` is not built by `lake build` while the
# repository is fetched. Its sources become a `lean_library` with one action
# per file, so its compiled files are cached, shared and built remotely like
# any other target, and a toolchain or option change rebuilds only that.

def _toml_string_list(value):
    """`["a", "b"]` -> ["a", "b"]. Good for the one-line lists Lake files use."""
    value = value.strip()
    if not (value.startswith("[") and value.endswith("]")):
        return []
    return [v.strip().strip('"') for v in value[1:-1].split(",") if v.strip()]

def _read_lakefile_toml(text):
    """What `action_packages` needs from a `lakefile.toml`.

    Returns a struct: `libs`, each a dict of the keys of one `[[lean_lib]]`;
    `default_targets`; and `options`, the package's `[leanOptions]` as
    `name=value` strings.
    """
    libs = []
    options = []
    default_targets = []
    section = ""
    for raw in text.split("\n"):
        line = raw.strip()
        if not line or line.startswith("#"):
            continue
        if line.startswith("["):
            section = line
            if section == "[[lean_lib]]":
                libs.append({})
            continue
        if "=" not in line:
            continue
        key, value = [part.strip() for part in line.split("=", 1)]
        if " #" in value:
            value = value[:value.find(" #")].strip()
        if section == "" and key == "defaultTargets":
            default_targets = _toml_string_list(value)
        elif section == "[[lean_lib]]":
            libs[-1][key] = value.strip('"')
        elif section == "[leanOptions]":
            options.append("{}={}".format(key, value.strip('"')))
    return struct(libs = libs, default_targets = default_targets, options = options)

def _action_package_sources(rctx, pkg):
    """Decide what to compile for `pkg`. Returns (libs, options)."""
    root = rctx.path("lake_ws/.lake/packages/" + pkg)
    toml = root.get_child("lakefile.toml")
    if not toml.exists:
        fail(("rules_lean: action_packages: {pkg} has no lakefile.toml. Packages configured " +
              "in lakefile.lean can't be read ahead of a build; leave {pkg} out of " +
              "action_packages to have Lake build it.").format(pkg = pkg))
    lakefile = _read_lakefile_toml(rctx.read(toml))

    # The libraries Lake builds by default, or all of them when the package
    # names none. Libraries with their own source directory or globs are left
    # out: their files can't be told from the names alone.
    libs = []
    for lib in lakefile.libs:
        name = lib.get("name", "")
        if not name or "globs" in lib or "srcDir" in lib or "roots" in lib:
            continue
        if lakefile.default_targets and name not in lakefile.default_targets:
            continue
        libs.append(name)
    if not libs:
        fail(("rules_lean: action_packages: found no plain `[[lean_lib]]` to compile in " +
              "{pkg}'s lakefile.toml. Leave {pkg} out of action_packages to have Lake build it.").format(pkg = pkg))
    return libs, lakefile.options

def _generate_action_package(rctx, pkg, packages, action_packages):
    """Write the BUILD file that compiles `pkg` from source, one action per file."""
    root = "lake_ws/.lake/packages/" + pkg
    libs, options = _action_package_sources(rctx, pkg)

    found = rctx.execute(
        ["find"] + libs + [lib + ".lean" for lib in libs] + ["-name", "*.lean", "-type", "f"],
        working_directory = root,
    )
    files = sorted([f for f in found.stdout.split("\n") if f.endswith(".lean")])
    if not files:
        fail("rules_lean: action_packages: no .lean files found for {} (libraries {})".format(pkg, libs))

    by_module = {f[:-len(".lean")].replace("/", "."): f for f in files}
    imports = {}
    module_files = 0
    for f in files:
        text = rctx.read("{}/{}".format(root, f))
        if starts_with_module(text):
            module_files += 1
        imports[f] = sorted({
            by_module[m]: True
            for m in parse_imports(text)
            if m in by_module and by_module[m] != f
        }.keys())
    if module_files not in (0, len(files)):
        fail(("rules_lean: action_packages: {} mixes sources that begin with `module` ({}) " +
              "and sources that don't ({}), which one library can't hold.").format(pkg, module_files, len(files) - module_files))

    # The packages this one requires, from its own manifest.
    deps = []
    manifest = rctx.path(root + "/lake-manifest.json")
    if manifest.exists:
        for entry in json.decode(rctx.read(manifest)).get("packages", []):
            dep = entry.get("name", "")
            if dep in packages and dep != pkg:
                deps.append(_package_label(rctx, dep, action_packages))

    lines = [
        "# Generated by rules_lean: {} compiled by Bazel, one action per file.".format(pkg),
        'load("@rules_lean//lean:lean.bzl", "lean_library")',
        "",
        "lean_library(",
        '    name = "{}",'.format(pkg),
        "    srcs = {},".format(repr(files)),
        "    # A package's own code is not held to this workspace's proof gate.",
        "    forbid_sorry = False,",
        "    lean_options = {},".format(repr(options)),
        "    module_imports = {",
    ]
    for f in files:
        lines.append("        {}: {},".format(repr(f), repr(imports[f])))
    lines += [
        "    },",
        "    module_system = {},".format(repr(module_files > 0)),
        "    native = {},".format(repr(pkg in rctx.attr.native_packages)),
        '    visibility = ["//visibility:public"],',
        "    deps = {},".format(repr(sorted(deps))),
        ")",
        "",
    ]
    rctx.file(root + "/BUILD.bazel", "\n".join(lines))

def _package_label(rctx, pkg, action_packages):
    if pkg in action_packages:
        return "@@{}//lake_ws/.lake/packages/{}:{}".format(rctx.name, pkg, pkg)
    return "@@{}//:{}".format(rctx.name, pkg)

def _generate_platform_toolchains(rctx):
    """Emit `toolchains/BUILD.bazel`: one `toolchain()` per platform Lean ships for.

    Each is limited to the execution platforms it runs on, so Bazel picks the
    Lean that matches the machine an action runs on, not the machine Bazel runs
    on. A platform's toolchain is downloaded only when a build picks it. The
    one for this machine is the shared copy `:lean_toolchain_def` uses.
    """
    host = _detect_platform(rctx)
    by_platform = {platform: str(label) for label, platform in rctx.attr.lean_dist_platform_toolchains.items()}
    lines = [
        "# Generated by rules_lean. Register with:",
        '#   register_toolchains("@<workspace name>//toolchains:all")',
        "",
    ]
    for platform in sorted(by_platform.keys()):
        actual = str(rctx.attr.lean_dist_toolchain) if platform == host else by_platform[platform]
        lines += [
            "toolchain(",
            '    name = "{}",'.format(platform),
            "    exec_compatible_with = {},".format(repr(_PLATFORM_CONSTRAINTS[platform])),
            '    toolchain = "{}",'.format(actual),
            '    toolchain_type = "@rules_lean//lean:toolchain_type",',
            ")",
            "",
        ]
    rctx.file("toolchains/BUILD.bazel", "\n".join(lines))

def _generate_build_file(rctx, packages, action_packages = [], all_packages = []):
    """Emit a BUILD.bazel exposing the toolchain + one prebuilt_library per package."""
    lines = [
        'load("@rules_lean//lean:lean.bzl", "lean_prebuilt_library")',
        "",
        'package(default_visibility = ["//visibility:public"])',
        "",
        "# The Lean toolchain itself lives in the shared @lean_dist repo (one extraction",
        "# per version, deduplicated across every lake.workspace). Re-declare the",
        "# `toolchain()` here (a real target, so `register_toolchains(\"@<ws>//:",
        "# lean_toolchain_def\")` keeps working) pointing at the shared lean_toolchain rule.",
    ] + _toolchain_build_lines(rctx)
    _generate_platform_toolchains(rctx)
    for pkg in action_packages:
        _generate_action_package(rctx, pkg, all_packages, action_packages)
        lines += [
            "alias(",
            '    name = "{}",'.format(pkg),
            '    actual = "{}",'.format(_package_label(rctx, pkg, action_packages)),
            ")",
            "",
        ]
    for pkg, lib in packages:
        lines += [
            "lean_prebuilt_library(",
            '    name = "{name}",'.format(name = pkg),
            '    srcs = glob(["{lib}/**"], allow_empty = True),'.format(lib = lib),
            '    path_marker = "{lib}/.marker",'.format(lib = lib),
            ")",
            "",
            # The package's full `.lake/build` tree, for PUBLISHING prebuilt oleans to an
            # olean cache: `pkg_tar(srcs=["@<ws>//:{pkg}_build_tree"], strip_prefix=...)`
            # produces the hermetic <pkg>-<rev>-<lean>-<platform>.tar.gz the fetch path
            # (LEAN_OLEAN_CACHE) consumes. One-time per (rev, lean, platform).
            "filegroup(",
            '    name = "{name}_build_tree",'.format(name = pkg),
            '    srcs = glob(["lake_ws/.lake/packages/{p}/.lake/build/**"], allow_empty = True),'.format(p = pkg),
            ")",
            "",
        ]

    # Exposes the module-level imports manifest produced by RulesLean's
    # oleanImports CLI. Consumed by downstream tooling that wants to ask
    # "what does .olean X import?" without parsing oleans themselves.
    # See //lean/lib/RulesLean/Olean.lean for the library API.
    #
    # Declared UNCONDITIONALLY, even though the manifest is opt-in
    # (`emit_imports_manifest`) — the .tsv is always written, empty when off. A
    # consumer's BUILD file therefore never has to branch on the attr, and
    # flipping it changes only the file's contents, never whether the label
    # resolves.
    lines += [
        "filegroup(",
        '    name = "lake_imports_manifest",',
        '    srcs = ["lake_imports_manifest.tsv"],',
        ")",
        "",
        "exports_files([",
        '    "lake_imports_manifest.tsv",',
        "])",
        "",
    ]
    rctx.file("BUILD.bazel", "\n".join(lines))

    # Also emit packages.bzl exporting the full package-label set, so
    # consumers `load("@<ws>//:packages.bzl", "LAKE_PACKAGES")` instead of
    # hand-maintaining the list. Derived from the resolved Lake packages —
    # bump mathlib/cslib/etc. and this updates automatically. Labels are
    # canonical (`@@<repo>//:<pkg>`) so they resolve from any load context
    # regardless of the apparent name the consumer chose in `use_repo`.
    pkg_labels = ['    "@@{name}//:{pkg}",'.format(name = rctx.name, pkg = pkg) for pkg in sorted([p for p, _ in packages] + action_packages)]
    rctx.file("packages.bzl", "\n".join([
        '"""Auto-generated by rules_lean\'s `lake.workspace` extension.',
        "",
        "`LAKE_PACKAGES` is the full set of resolved Lake package targets in",
        "this workspace, as labels usable directly in `lean_test` / `lean_emit`",
        "`deps`. Derived from the lake-manifest, so bumping a dependency that",
        "adds/removes transitive packages keeps the list correct with no manual",
        "edits.",
        '"""',
        "",
        "LAKE_PACKAGES = [",
    ] + pkg_labels + [
        "]",
        "",
    ]))

def _read_manifest_revs(rctx):
    """Map lower-cased Lake package name -> git rev, from the lake-manifest.json."""
    revs = {}
    data = json.decode(rctx.read(rctx.path(rctx.attr.lake_manifest)))
    for pkg in data.get("packages", []):
        name = pkg.get("name", "")
        rev = pkg.get("rev", "")
        if name and rev:
            revs[name.lower()] = rev
    return revs

def _fetch_prebuilt_oleans(rctx):
    """Fetch prebuilt oleans for configured packages from an internal cache.

    For packages with no upstream cache (e.g. cslib — Reservoir only serves mathlib),
    fetch a prebuilt `.lake/build` tarball instead of source-building (`lake build`,
    which is slow — cslib is ~2.6k jobs). The cache base is consumer-configurable, never
    hardcoded/public: the `LEAN_OLEAN_CACHE` repo_env (set via `--repo_env=...` in
    .bazelrc — "bazel config") takes precedence, else the `olean_cache` tag attr (set in
    the MODULE). Artifact path convention (so the publish side and this fetch agree):

        <base>/<package>-<rev12>-<leanversion>-<platform>.tar.gz

    where the tarball is the package's `.lake/build` tree. No base configured → skip
    (source-build handles it).
    """
    base = rctx.getenv("LEAN_OLEAN_CACHE", rctx.attr.olean_cache)
    if not base or not rctx.attr.olean_cache_packages:
        return
    base = base.rstrip("/")
    platform = _detect_platform(rctx)
    leanver = _parse_lean_toolchain(rctx.read(rctx.path(rctx.attr.lean_toolchain))).lstrip("v")
    revs = _read_manifest_revs(rctx)
    for pkg in rctx.attr.olean_cache_packages:
        rev = revs.get(pkg.lower(), "")
        if not rev:
            fail("rules_lean: olean_cache package %r not found in the lake-manifest." % pkg)
        url = "{base}/{pkg}-{rev}-{lean}-{plat}.tar.gz".format(
            base = base,
            pkg = pkg,
            rev = rev[:12],
            lean = leanver,
            plat = platform,
        )

        # Tarball = the package's `.lake/build` tree, so it unpacks straight back to
        # where `lake build` would have produced it; the source-build loop then skips it.
        artifact = url[len(base) + 1:]
        sha = rctx.attr.olean_cache_sha256.get(artifact, "")
        downloaded = rctx.download_and_extract(
            url = url,
            sha256 = sha,
            output = "lake_ws/.lake/packages/{p}/.lake".format(p = pkg),
        )
        if not sha:
            # buildifier: disable=print
            print(("rules_lean: WARNING: {a} was downloaded from the olean cache without a " +
                   "checksum. To have it verified, add to lake.workspace:\n" +
                   "    olean_cache_sha256 = {{\"{a}\": \"{sha}\"}},").format(
                a = artifact,
                sha = downloaded.sha256,
            ))

def _lake_workspace_impl(rctx):
    # Use the shared Lean toolchain (extracted once by the `@<lean_dist>` repo the
    # lake extension created for this version) instead of extracting a private 2.5G
    # copy. Symlink it in as `lean_toolchain/` so the fetch-time `lake` runs below
    # (which call `lean_toolchain/bin/lake`) work unchanged. lean_dist_lake points at
    # `<dist>/lean_toolchain/bin/lake`; its grandparent is the toolchain root.
    dist_lake = rctx.path(rctx.attr.lean_dist_lake)
    rctx.symlink(dist_lake.dirname.dirname, "lean_toolchain")
    _stage_lake_workspace(rctx)

    env = _lake_env(rctx)

    # Materialize deps from the PINNED lake-manifest.json: any non-update command
    # resolves the workspace and clones each package at its manifest rev.
    #
    # Deliberately NOT `lake update` — do not "fix" this back. That command exists to
    # REGENERATE the manifest we just pinned, and it fires every dep's `post_update`
    # hook. mathlib's hook (its lakefile.lean) runs a hardcoded, UNFILTERED
    # `lake exe cache get` — pulling all ~7900 oleans (~7G) before the tree-shaken
    # `cache get` + cache_roots below ever gets a say, leaving it a no-op.
    resolve = _run_lake(rctx, ["env", "true"], timeout = 1200, env = env)
    if resolve.return_code != 0:
        fail("rules_lean: resolving deps from lake-manifest.json (`lake env true`) " +
             "failed.\nstdout:\n%s\nstderr:\n%s" % (resolve.stdout, resolve.stderr))

    packages = _list_lake_packages(rctx)
    action_packages = sorted(rctx.attr.action_packages)
    for pkg in action_packages:
        if pkg not in packages:
            fail("rules_lean: action_packages names {}, which is not a package of this workspace (it has {})".format(pkg, packages))
    for pkg in rctx.attr.native_packages:
        if pkg not in action_packages:
            fail(("rules_lean: native_packages names {pkg}, which is not in action_packages ({have}). " +
                  "Only a package compiled by Bazel can be linked into a native executable; " +
                  "add {pkg} to action_packages too.").format(pkg = pkg, have = action_packages))
    if not packages:
        # Dep-free workspace: the lakefile declares no `require`s because the
        # project's Lean sources import only Lean 4 core (no mathlib/batteries).
        # That's valid — there's nothing to fetch or source-build. Emit just the
        # toolchain (+ an empty imports manifest / dep BUILD) and return. The
        # registered `:lean_toolchain_def` is all a dep-free consumer needs.
        #
        # Nothing here compiles the RulesLean CLI: with no packages there are no
        # oleans to enumerate, so the manifest is empty by construction and the
        # CLI would never be invoked. Building it anyway cost every dep-free
        # workspace a ~149 MB Lake build whose output was provably unread.
        _generate_imports_manifest(rctx, [], env)
        _generate_build_file(rctx, [])
        return

    # Fast path: if mathlib is in the dep graph, run its `cache get` exe to pull
    # prebuilt oleans for mathlib + its transitive deps from the Reservoir
    # cache. For non-mathlib workspaces, this command does not exist, so skip.
    #
    # `cache_roots` TREE-SHAKES that download. mathlib's cache CLI takes module
    # specs and resolves them through `filterByRootModules` to the roots plus
    # their transitive closure, so the fetch is always sound — you cannot
    # under-fetch something you import. With no roots it fetches EVERYTHING, which
    # for mathlib @ v4.30.0-rc2 is 7933 modules / ~2.0 GB even when a workspace
    # touches ~1300 of them.
    if "mathlib" in packages:
        cache = _run_lake(
            rctx,
            ["exe", "cache", "get"] + rctx.attr.cache_roots,
            timeout = 3600,
            env = env,
        )
        if cache.return_code != 0 and not rctx.attr.allow_source_build:
            fail("rules_lean: `lake exe cache get` failed (cache miss for this " +
                 "mathlib rev?).\nSet `allow_source_build = True` to fall back " +
                 "to `lake build` (slow).\nstdout:\n%s\nstderr:\n%s" %
                 (cache.stdout, cache.stderr))

    # Prebuilt-olean cache (consumer-configurable): fetch oleans for packages with no
    # upstream cache (e.g. cslib) instead of source-building them below.
    _fetch_prebuilt_oleans(rctx)

    # For any package whose oleans aren't yet on disk (no mathlib cache hit, no
    # prebuilt-olean cache, or non-mathlib workspace), source-build via `lake build
    # <pkg>`. Skipped unless allow_source_build (slow); otherwise the missing-oleans
    # state will surface as a clear error when lean_test/lean_emit can't find imports.
    if rctx.attr.allow_source_build:
        for pkg in packages:
            lib = "lake_ws/.lake/packages/{p}/.lake/build/lib/lean".format(p = pkg)
            if rctx.path(lib).exists or pkg in action_packages:
                continue
            build = _run_lake(rctx, ["build", pkg], timeout = 7200, env = env)
            if build.return_code != 0:
                fail("rules_lean: `lake build %s` failed.\nstdout:\n%s\nstderr:\n%s" %
                     (pkg, build.stdout, build.stderr))

    ready = _write_package_markers(rctx, [p for p in packages if p not in action_packages])
    if not ready and not action_packages:
        fail("rules_lean: no package oleans found under " +
             "lake_ws/.lake/packages/*/.lake/build/lib/lean/. " +
             "Cache get may have failed silently; consider allow_source_build = True.")

    _generate_imports_manifest(rctx, ready, env)
    _generate_build_file(rctx, ready, action_packages, packages)

def _build_ruleslean_library(rctx, env):
    """Stage the RulesLean library source and build it with the consumer's Lean toolchain.

    The library at @rules_lean//lean/lib/ ships its own lakefile and Lake project.
    We stage it into `ruleslean_lib/` (a sibling of `lake_ws/`) and invoke
    `lake build oleanImports` to compile both the library and the CLI executable.

    Cost, and why this is now gated behind `emit_imports_manifest`:

    The old docstring said "~3-5s cold", which is roughly right about the CLOCK
    and badly wrong about the COST. Measured on darwin/arm64, Lean v4.30.0-rc2,
    fresh output base, uncontended: the six Lake steps total ~9s wall
    (4.9 + 0.6 + 1.4 + 0.13 + 1.8) — and leave a **149 MB** `.lake/build/` behind,
    PER lake_workspace. Three lake_workspaces in one output base is three copies.
    A separate investigation measured 130.9s / 237.6s / 497.5s for this same step
    on darwin; that was NOT reproduced here, so treat the wall time as
    environment-dependent somewhere between ~9s and several minutes. Nothing has
    been measured on linux.

    The bytes are the real cost, not the seconds — and the CLI's only consumer is
    the imports manifest, which nothing in either org reads. Hence the gate.

    `timeout = 3600`, not 600: at ~9s the cap is nowhere near binding, but the
    upper end of the other measurements is within 2x of 600s, several
    lake_workspaces can materialize concurrently on a cold fetch, and a
    repository-rule timeout is a hard analysis failure rather than a slow build.
    A larger cap on a step that now rarely runs at all costs nothing.

    The cached `.lake/build/` persists across builds, so the cost is per cold
    output base, not per build.
    """

    # The library lives at @rules_lean//lean/lib/. We need the whole directory;
    # rctx.path() on the lakefile gives us a starting point, then copy the tree.
    lakefile_path = rctx.path(Label("@rules_lean//lean/lib:lakefile.lean"))
    src_dir = str(lakefile_path.dirname)

    cp = rctx.execute(["cp", "-RL", src_dir, "ruleslean_lib"])
    if cp.return_code != 0:
        fail("rules_lean: failed to stage RulesLean library source from %s: %s" %
             (src_dir, cp.stderr))

    lake_bin = str(rctx.path(rctx.attr.lean_dist_lake))
    result = rctx.execute(
        [lake_bin, "build", "oleanImports"],
        working_directory = "ruleslean_lib",
        environment = env,
        timeout = 3600,
        quiet = False,
    )
    if result.return_code != 0:
        fail(("rules_lean: building the RulesLean library / oleanImports CLI " +
              "failed.\nstdout:\n%s\nstderr:\n%s") %
             (result.stdout, result.stderr))

def _generate_imports_manifest(rctx, ready, env):
    """Run oleanImports over every package's olean tree and write the manifest.

    For each (`package`, olean root) pair, enumerate every `.olean` file and
    pipe the path list through the freshly-built `oleanImports` binary. The
    resulting `<path>\\t<imported-module>` lines aggregate into
    `lake_imports_manifest.tsv` at the @lake_deps repo root, exposed via the
    generated BUILD.

    OPT-IN (`emit_imports_manifest`, default False). Producing the manifest first
    requires compiling the RulesLean `oleanImports` CLI with the consumer's Lean
    toolchain — see `_build_ruleslean_library` for what that actually costs — and
    a workspace that never reads the manifest should not pay for it. When off (or
    when there are no packages to enumerate) the `.tsv` is still written, empty,
    so `@<ws>//:lake_imports_manifest` resolves either way and no consumer BUILD
    file has to care.
    """

    # `not ready` is the dep-free case, and it is deliberately checked BEFORE the
    # CLI build rather than after: with no packages there are no oleans to
    # enumerate, so the manifest is empty by construction and the binary would
    # never be invoked. Building it first is pure cost, and that is exactly the
    # bug this release fixes — do not reorder these.
    if not rctx.attr.emit_imports_manifest or not ready:
        rctx.file("lake_imports_manifest.tsv", "")
        return

    _build_ruleslean_library(rctx, env)

    olean_paths = []
    for _, lib in ready:
        result = rctx.execute(
            ["sh", "-c", "find {lib} -name '*.olean' -type f".format(lib = lib)],
        )
        if result.return_code != 0:
            continue
        for line in result.stdout.strip().split("\n"):
            if line:
                olean_paths.append(line)

    if not olean_paths:
        rctx.file("lake_imports_manifest.tsv", "")
        return

    rctx.file("olean_paths.txt", "\n".join(olean_paths) + "\n")

    cli_bin = "ruleslean_lib/.lake/build/bin/oleanImports"
    if not rctx.path(cli_bin).exists:
        # buildifier: disable=print
        print("rules_lean: WARNING — oleanImports binary not at %s; manifest empty" % cli_bin)
        rctx.file("lake_imports_manifest.tsv", "")
        return

    # Pipe paths through the CLI. stderr is collected but per-file errors
    # don't fail the rule — a single bad olean shouldn't block analysis.
    result = rctx.execute(
        ["sh", "-c", "'%s' < olean_paths.txt" % str(rctx.path(cli_bin))],
        environment = env,
        timeout = 600,
    )
    if result.return_code != 0:
        # buildifier: disable=print
        print("rules_lean: WARNING — oleanImports CLI exited %d; manifest empty.\nstderr:\n%s" %
              (result.return_code, result.stderr))
        rctx.file("lake_imports_manifest.tsv", "")
        return

    rctx.file("lake_imports_manifest.tsv", result.stdout)

lake_workspace = repository_rule(
    implementation = _lake_workspace_impl,
    attrs = {
        "lean_toolchain": attr.label(
            allow_single_file = True,
            mandatory = True,
            doc = "The `lean-toolchain` file. Drives both Lake's toolchain choice and the Lean binary Bazel downloads.",
        ),
        "lakefile": attr.label(
            allow_single_file = [".lean", ".toml"],
            mandatory = True,
            doc = "The lakefile (deps-only — no library/exe directives for the user's own code).",
        ),
        "lake_manifest": attr.label(
            allow_single_file = [".json"],
            mandatory = True,
            doc = "The committed lake-manifest.json (pins git revs of every Lake dep).",
        ),
        "allow_source_build": attr.bool(
            default = False,
            doc = "If True, run `lake build <pkg>` for every package whose oleans " +
                  "aren't covered by `lake exe cache get`. Slow for large packages " +
                  "(mathlib from source is ~30 min); fast and necessary for custom " +
                  "Lake deps that have no upstream cache.",
        ),
        "cache_roots": attr.string_list(
            default = [],
            doc = "Module specs to TREE-SHAKE mathlib's olean download to — the roots " +
                  "your workspace actually imports (e.g. [\"Mathlib.Data.List.Infix\", " +
                  "\"Mathlib.Order.Basic\"]). Passed to `lake exe cache get <roots>`, " +
                  "which mathlib's cache CLI resolves via `filterByRootModules` to those " +
                  "roots PLUS their transitive closure — so the set is always sound; you " +
                  "cannot under-fetch a module you import.\n\n" +
                  "Empty (the default) fetches ALL of mathlib, which is what every " +
                  "consumer did before this attr existed. That is rarely what you want: " +
                  "measured against mathlib @ v4.30.0-rc2 (7933 modules, ~2.0 GB of " +
                  "olean+ilean), a Lean→SQL emitter needing 6 roots pulls 1302 modules / " +
                  "324 MB — an 84% saving. Adding a CategoryTheory + Lie-algebra lane on " +
                  "top cost only +102 MB, so the win is in NOT fetching the other 6373 " +
                  "modules, not in trimming what you import.\n\n" +
                  "Specs resolve against the src search path, so `Mathlib.Data.List.Infix` " +
                  "and `Mathlib/Data/List/Infix.lean` both work. Ignored for workspaces " +
                  "without mathlib (their `cache` exe does not exist).",
        ),
        "olean_cache": attr.string(
            default = "",
            doc = "Base URL/path for prebuilt-olean tarballs (a private cache — never " +
                  "public by default). The LEAN_OLEAN_CACHE repo_env overrides it. Empty " +
                  "→ packages without an upstream cache fall back to source build.",
        ),
        "olean_cache_packages": attr.string_list(
            default = [],
            doc = "Lake packages to fetch from the olean cache instead of source-building " +
                  "(e.g. [\"cslib\"]). Needs a configured cache base; artifact path is " +
                  "<base>/<pkg>-<rev12>-<leanver>-<platform>.tar.gz (the .lake/build tree).",
        ),
        "olean_cache_sha256": attr.string_dict(
            default = {},
            doc = "The sha256 of each olean cache download, keyed by its file name " +
                  "(`<package>-<rev12>-<leanversion>-<platform>.tar.gz`). A download " +
                  "that is named here is verified. One that is not is fetched " +
                  "unverified, and the warning prints the line to add.",
        ),
        "emit_imports_manifest": attr.bool(
            default = False,
            doc = "If True, populate `@<ws>//:lake_imports_manifest` (the " +
                  "`<olean-path>\\t<imported-module>` TSV over every resolved package). " +
                  "Off by default because producing it first compiles the RulesLean " +
                  "`oleanImports` CLI with the consumer's Lean toolchain, which leaves a " +
                  "~149 MB `.lake/build/` behind PER lake_workspace (measured, " +
                  "darwin/arm64, Lean v4.30.0-rc2). " +
                  "The manifest is a niche introspection aid (\"what does olean X " +
                  "import?\") and nothing needs it to build Lean code, so the default is " +
                  "not to pay for it.\n\n" +
                  "The target and the `.tsv` exist either way — empty when off — so " +
                  "flipping this attr never breaks a consumer's BUILD file, only the " +
                  "contents it reads.",
        ),
        # Wired by the lake extension to the shared @lean_dist repo for this version,
        # so the workspace reuses one toolchain extraction instead of its own copy.
        "lean_dist_lake": attr.label(
            mandatory = True,
            doc = "The shared toolchain's `bin/lake` (for fetch-time `lake` runs).",
        ),
        "lean_dist_toolchain": attr.label(
            mandatory = True,
            doc = "The shared `lean_toolchain` rule; the workspace re-declares a " +
                  "`toolchain()` pointing at it and aliases `:lean_toolchain` to it.",
        ),
        "action_packages": attr.string_list(
            default = [],
            doc = "Packages to compile with Bazel actions, one per source file, and not " +
                  "with `lake build` while the repository is fetched. Their compiled " +
                  "files are then cached and built remotely like any other target. For " +
                  "packages of plain Lean sources configured in `lakefile.toml`. A " +
                  "package with thousands of files and its own download of compiled " +
                  "files, such as Mathlib, is better left to that download.",
        ),
        "native_packages": attr.string_list(
            default = [],
            doc = "Packages of `action_packages` that a `lean_binary(native = True)` " +
                  "can link. Each gets `native = True` on its library: Lean's C for " +
                  "every source file is kept, and compiled when an executable needs " +
                  "it. A package they require must be listed as well.",
        ),
        "lean_dist_platform_toolchains": attr.label_keyed_string_dict(
            default = {},
            doc = "The `lean_toolchain` of each platform's distribution, keyed to its " +
                  "platform name. They become `//toolchains:all`, one `toolchain()` " +
                  "per execution platform. Never read at fetch time.",
        ),
    },
    doc = "Materializes a Lake workspace as a Bazel external repo. " +
          "Produces `:lean_toolchain_def` + one `lean_prebuilt_library` " +
          "per resolved Lake package (target name = Lake's directory name).",
)

def _toolchain_build_lines(rctx):
    """The `toolchain()` and alias every generated repository declares."""
    return [
        "toolchain(",
        '    name = "lean_toolchain_def",',
        '    toolchain = "{tc}",'.format(tc = str(rctx.attr.lean_dist_toolchain)),
        '    toolchain_type = "@rules_lean//lean:toolchain_type",',
        ")",
        "",
        "alias(",
        '    name = "lean_toolchain",',
        '    actual = "{actual}",'.format(actual = str(rctx.attr.lean_dist_toolchain)),
        ")",
        "",
    ]

def _lean_toolchain_repo_impl(rctx):
    _generate_platform_toolchains(rctx)
    rctx.file("BUILD.bazel", "\n".join([
        "# Generated by rules_lean's `lake.toolchain`: Lean {}, no Lake packages.".format(rctx.attr.version),
        "",
        'package(default_visibility = ["//visibility:public"])',
        "",
    ] + _toolchain_build_lines(rctx)))

_lean_toolchain_repo = repository_rule(
    implementation = _lean_toolchain_repo_impl,
    attrs = {
        "version": attr.string(mandatory = True, doc = "The Lean version, for the generated comment."),
        "lean_dist_toolchain": attr.label(
            mandatory = True,
            doc = "The shared `lean_toolchain` rule of this machine's distribution.",
        ),
        "lean_dist_platform_toolchains": attr.label_keyed_string_dict(
            default = {},
            doc = "The `lean_toolchain` of each platform's distribution, keyed to its " +
                  "platform name. Never read at fetch time.",
        ),
    },
    doc = "A Lean toolchain and nothing else: `:lean_toolchain_def` for this machine " +
          "and `//toolchains:all`, one per execution platform. Runs no command and " +
          "downloads nothing when fetched; Lean is downloaded when a build first uses it.",
)

def _dist_name(version):
    """Repo name for the shared toolchain of a given version (e.g. lean_dist_4_30_0_rc2)."""
    return "lean_dist_" + version.lstrip("v").replace(".", "_").replace("-", "_")

def _lake_extension_impl(mctx):
    # First pass: discover the distinct Lean toolchain versions across all workspace
    # tags. Create ONE shared `lean_dist` repo per version — the toolchain is then
    # extracted once and shared, instead of a full ~2.5G copy per workspace.
    seen_versions = {}
    resolved = []
    toolchains = []
    for mod in mctx.modules:
        for tag in mod.tags.workspace:
            version = _parse_lean_toolchain(mctx.read(mctx.path(tag.lean_toolchain)))
            seen_versions[version] = True
            resolved.append((tag, version))
        for tag in mod.tags.toolchain:
            version = _toolchain_tag_version(mctx, tag)
            seen_versions[version] = True
            toolchains.append((tag, version))

    for version in seen_versions:
        sha256 = {}
        for tag, tag_version in resolved + toolchains:
            if tag_version != version:
                continue
            for platform, sha in tag.lean_sha256.items():
                if platform not in _PLATFORM_CONSTRAINTS:
                    fail("rules_lean: lean_sha256 of {} names platform {}; the platforms are {}".format(
                        tag.name,
                        platform,
                        sorted(_PLATFORM_CONSTRAINTS.keys()),
                    ))
                if sha256.get(platform, sha) != sha:
                    fail("rules_lean: two tags give different lean_sha256 values for Lean {} on {}".format(version, platform))
                sha256[platform] = sha
        lean_dist(name = _dist_name(version), version = version, sha256 = sha256)

        # One more per platform, for actions that run on another kind of
        # machine than Bazel does. Bazel fetches one only when a build uses it.
        for platform in _PLATFORM_CONSTRAINTS:
            lean_dist(name = _dist_name(version) + "_" + platform, version = version, platform = platform, sha256 = sha256)

    for tag, version in resolved:
        dist = _dist_name(version)
        lake_workspace(
            name = tag.name,
            lean_toolchain = tag.lean_toolchain,
            lakefile = tag.lakefile,
            lake_manifest = tag.lake_manifest,
            allow_source_build = tag.allow_source_build,
            action_packages = tag.action_packages,
            native_packages = tag.native_packages,
            cache_roots = tag.cache_roots,
            olean_cache = tag.olean_cache,
            olean_cache_packages = tag.olean_cache_packages,
            olean_cache_sha256 = tag.olean_cache_sha256,
            emit_imports_manifest = tag.emit_imports_manifest,
            lean_dist_lake = "@%s//:lean_toolchain/bin/lake" % dist,
            lean_dist_toolchain = "@%s//:lean_toolchain" % dist,
            lean_dist_platform_toolchains = {
                "@%s_%s//:lean_toolchain" % (dist, platform): platform
                for platform in _PLATFORM_CONSTRAINTS
            },
        )

    for tag, version in toolchains:
        dist = _dist_name(version)
        _lean_toolchain_repo(
            name = tag.name,
            version = version.lstrip("v"),
            lean_dist_toolchain = "@%s//:lean_toolchain" % dist,
            lean_dist_platform_toolchains = {
                "@%s_%s//:lean_toolchain" % (dist, platform): platform
                for platform in _PLATFORM_CONSTRAINTS
            },
        )

def _toolchain_tag_version(mctx, tag):
    """The Lean version of a `lake.toolchain` tag, with its leading 'v'."""
    if bool(tag.version) == bool(tag.lean_toolchain):
        fail("rules_lean: lake.toolchain {} needs exactly one of version and lean_toolchain".format(tag.name))
    if tag.lean_toolchain:
        return _parse_lean_toolchain(mctx.read(mctx.path(tag.lean_toolchain)))
    version = tag.version
    if ":" in version:
        version = version.split(":", 1)[1]
    version = version.strip()
    if not version:
        fail("rules_lean: lake.toolchain {}: version {} is not a Lean version such as 4.37.0".format(tag.name, repr(tag.version)))
    return version if version.startswith("v") else "v" + version

_SHA256_DOC = ("The sha256 of the Lean release archive per platform (`linux_x86_64`, " +
               "`linux_aarch64`, `darwin_x86_64`, `darwin_aarch64`), for a Lean version " +
               "this release of rules_lean does not pin. Without it such a version is " +
               "downloaded unverified, and the warning prints the line to add here.")

_toolchain_tag = tag_class(
    attrs = {
        "name": attr.string(mandatory = True, doc = "The name of the repository to create."),
        "version": attr.string(
            default = "",
            doc = "The Lean version, such as `4.37.0`. `v4.37.0` and " +
                  "`leanprover/lean4:v4.37.0` mean the same. Give this or `lean_toolchain`.",
        ),
        "lean_toolchain": attr.label(
            doc = "A `lean-toolchain` file to read the version from, so that Bazel and " +
                  "an editor agree on it. Give this or `version`.",
        ),
        "lean_sha256": attr.string_dict(default = {}, doc = _SHA256_DOC),
    },
    doc = "A Lean toolchain for a project with no Lake packages: no lakefile and no " +
          "manifest. Creates the repository `name` with `:lean_toolchain_def` and " +
          "`//toolchains:all`, the same targets a `lake.workspace` has.",
)

_workspace_tag = tag_class(attrs = {
    "name": attr.string(mandatory = True),
    "lean_toolchain": attr.label(mandatory = True),
    "lakefile": attr.label(mandatory = True),
    "lake_manifest": attr.label(mandatory = True),
    "allow_source_build": attr.bool(default = False),
    "action_packages": attr.string_list(
        default = [],
        doc = "Packages to compile with Bazel actions, one per source file, and not " +
              "with `lake build` while the repository is fetched. See the repo rule's attr.",
    ),
    "native_packages": attr.string_list(
        default = [],
        doc = "Packages of `action_packages` that a `lean_binary(native = True)` can " +
              "link. See the repo rule's attr.",
    ),
    "cache_roots": attr.string_list(
        default = [],
        doc = "Module specs to tree-shake mathlib's olean download to (the roots this " +
              "workspace imports). Resolved to those roots PLUS their transitive " +
              "closure, so the fetch cannot miss something you import. Empty → fetch " +
              "ALL of mathlib (~2.0 GB at v4.30.0-rc2). See the repo rule's attr.",
    ),
    "olean_cache": attr.string(
        default = "",
        doc = "Base URL/path for prebuilt-olean tarballs (private; overridden by the " +
              "LEAN_OLEAN_CACHE repo_env). Empty → source-build packages with no cache.",
    ),
    "olean_cache_packages": attr.string_list(
        default = [],
        doc = "Lake packages to fetch from the olean cache instead of building.",
    ),
    "olean_cache_sha256": attr.string_dict(
        default = {},
        doc = "The sha256 of each olean cache download, keyed by its file name. " +
              "See the repo rule's attr.",
    ),
    "lean_sha256": attr.string_dict(
        default = {},
        doc = "The sha256 of the Lean release archive per platform (`linux_x86_64`, " +
              "`linux_aarch64`, `darwin_x86_64`, `darwin_aarch64`), for a Lean version " +
              "this release of rules_lean does not pin. Without it such a version is " +
              "downloaded unverified, and the warning prints the line to add here.",
    ),
    "emit_imports_manifest": attr.bool(
        default = False,
        doc = "Populate `@<ws>//:lake_imports_manifest`. Off by default: producing it " +
              "compiles the RulesLean `oleanImports` CLI (~149 MB of `.lake/build/`) per " +
              "workspace, and building Lean code never needs it. The target exists " +
              "either way — empty when off. See the repo rule's attr.",
    ),
})

lake = module_extension(
    implementation = _lake_extension_impl,
    tag_classes = {"toolchain": _toolchain_tag, "workspace": _workspace_tag},
)
