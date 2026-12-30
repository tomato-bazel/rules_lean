"""Bazel rules for Lean 4.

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
"""

# Used by `lean_regen_test` (see bottom of this file) — kept up here
# to satisfy Bazel's "all load()s before any other top-level statement"
# rule.
load("@bazel_skylib//rules:common_settings.bzl", "BuildSettingInfo")
load("@bazel_skylib//rules:diff_test.bzl", _diff_test = "diff_test")
load("//lean/private:tools.bzl", "LeanToolsInfo")

LeanToolchainInfo = provider(
    doc = "Lean 4 compiler binary + runtime tree.",
    fields = {
        "lean": "File: the lean compiler binary (executable).",
        "runtime": "depset[File]: stdlib oleans, shared libs, etc.",
        "leanc": "File or None: the C compiler driver that ships with Lean, for native executables.",
        "linker_files": "depset[File] or None: what `leanc` reads: the bundled clang, linker, headers and static libraries.",
    },
)

LeanInfo = provider(
    doc = "A Lean library: a directory of importable .olean files, exposed " +
          "via a marker file whose parent directory is the LEAN_PATH entry.",
    fields = {
        "markers": "depset[File]: each marker's parent directory IS a LEAN_PATH entry.",
        "files": "depset[File]: all .olean files (and the marker) needed when this lib is consumed.",
        "native": "bool: whether `objects` holds this library's code and that of all its deps. Absent means False.",
        "objects": "depset[File]: object files to link into a native executable. Absent means none.",
    },
)

def _lean_prebuilt_library_impl(ctx):
    marker = ctx.file.path_marker
    files = ctx.files.srcs + [marker]
    info = LeanInfo(
        markers = depset([marker]),
        files = depset(files),
    )
    return [
        DefaultInfo(files = depset(files)),
        info,
    ]

lean_prebuilt_library = rule(
    implementation = _lean_prebuilt_library_impl,
    attrs = {
        "srcs": attr.label_list(
            allow_files = True,
            mandatory = True,
            doc = "All files in the prebuilt-olean tree (typically `glob([\"lib/**\"])`).",
        ),
        "path_marker": attr.label(
            allow_single_file = True,
            mandatory = True,
            doc = "Anchor file inside the import-root directory. The marker's parent is the LEAN_PATH entry.",
        ),
    },
)

def _collect_dep_lean_info(deps):
    """Aggregate LeanInfo across deps. Returns (markers, files) depsets."""
    markers = []
    files = []
    for dep in deps:
        info = dep[LeanInfo]
        markers.append(info.markers)
        files.append(info.files)
    return depset(transitive = markers), depset(transitive = files)

def _dep_manifest_lines(dep_files, dep_marker_dirs, consumer_tops):
    """Build the topo-compile manifest lines for a target's prebuilt olean deps.

    Lean resolves a module name in the FIRST `LEAN_PATH` root that owns its
    top-level directory and does not fall through to later roots. So a top-level
    namespace has to end up in exactly one place, and there are two ways it can
    be split across more than one:

      * the CONSUMER also has sources under it — the original case;
      * TWO OR MORE DEPS own it — e.g. two published modules both rooted at
        `Pg/`. Handling only the first case made this a silent failure:
        modules from the second dep resolve to the first dep's root and the
        compile dies with "object file ... does not exist" naming a path inside
        the wrong repository.

    Either way the answer is to `stage` — copy those oleans into the compile
    root so they merge into a single tree. Only namespaces owned by exactly one
    dep and untouched by the consumer can safely go on `leanpath` (no copy).
    """

    # Pass 1: which dep roots own each top-level namespace?
    roots_by_top = {}
    for f in dep_files.to_list():
        if not _is_compiled_module_file(f.path):
            continue
        for d in dep_marker_dirs:
            if f.path.startswith(d + "/"):
                top = f.path[len(d) + 1:].split("/")[0]
                if top not in roots_by_top:
                    roots_by_top[top] = {}
                roots_by_top[top][d] = True
                break

    # A namespace owned by more than one dep root cannot be resolved through
    # LEAN_PATH; it must be merged.
    contested = {}
    for top in roots_by_top:
        if len(roots_by_top[top]) > 1:
            contested[top] = True

    # Pass 2: emit. Decided per file, so a dep root whose namespaces are partly
    # contested still contributes its uncontested ones via leanpath.
    lines = []
    leanpath = {}
    for f in dep_files.to_list():
        if not _is_compiled_module_file(f.path):
            continue
        for d in dep_marker_dirs:
            if f.path.startswith(d + "/"):
                drel = f.path[len(d) + 1:]
                top = drel.split("/")[0]
                if top in consumer_tops or top in contested:
                    lines.append("stage\t" + f.path + "\t" + drel)
                else:
                    leanpath[d] = True
                break
    for d in leanpath:
        lines.append("leanpath\t" + d)
    return lines

_FORBID_SORRY_DOC = """If True (the default), an admitted goal — `sorry`, or any tactic that \
elaborates to `sorryAx` — fails the build.

Lean reports `sorry` as a WARNING and exits 0, so before 0.7.0 an admitted \
theorem type-checked, the driver discarded the warning along with the rest of \
the compiler's output, and the target went green. A proof that is not a proof \
is the one thing a Lean ruleset must not report as passing.

Set False for a development tree that is deliberately mid-proof. It does not \
suppress the warning — that is now always printed — only the failure."""

def _forbid_sorry_line(ctx):
    """Manifest directive for the topo-compile driver's sorry gate."""
    lines = "forbid_sorry\t" + ("1" if ctx.attr.forbid_sorry else "0")
    if ctx.attr.forbid_sorry:
        lines += "\nsorry_check\t" + ctx.attr._driver[LeanToolsInfo].sorry_check.path
    return lines

# The two Lean programs every compile action runs: the driver, and the check
# that reads the compiled modules for `sorryAx`.
def _tools(ctx):
    return ctx.attr._driver[LeanToolsInfo].files

# ── Compiling several modules of one target at once ──────────────────────────
# The driver starts a module as soon as its imports from the same target are
# compiled, and runs up to `//lean:compile_jobs` of them together. The action
# tells Bazel how many CPUs that takes, so that local scheduling stays honest.
_MAX_COMPILE_JOBS = 8

_COMPILE_JOBS_ATTR = attr.label(
    default = "@rules_lean//lean:compile_jobs",
    providers = [BuildSettingInfo],
)

def _compile_jobs(ctx, module_count):
    wanted = ctx.attr._compile_jobs[BuildSettingInfo].value
    return max(1, min(wanted, _MAX_COMPILE_JOBS, module_count))

def _jobs_line(jobs):
    return "jobs\t%d" % jobs

# `resource_set` has to be a top-level function, so there is one per CPU count.
def _cpu_1(_os, _inputs):
    return {"cpu": 1}

def _cpu_2(_os, _inputs):
    return {"cpu": 2}

def _cpu_3(_os, _inputs):
    return {"cpu": 3}

def _cpu_4(_os, _inputs):
    return {"cpu": 4}

def _cpu_5(_os, _inputs):
    return {"cpu": 5}

def _cpu_6(_os, _inputs):
    return {"cpu": 6}

def _cpu_7(_os, _inputs):
    return {"cpu": 7}

def _cpu_8(_os, _inputs):
    return {"cpu": 8}

_CPU_SETS = [_cpu_1, _cpu_2, _cpu_3, _cpu_4, _cpu_5, _cpu_6, _cpu_7, _cpu_8]

def _resource_set(jobs):
    return _CPU_SETS[jobs - 1]

_DRIVER_ATTR = attr.label(
    default = "@rules_lean//lean/private:tools",
    providers = [LeanToolsInfo],
    doc = "The compiled driver and sorry check (see lean/private/tools.bzl).",
)

# What Lean writes for one module besides `X.olean`, when the source begins
# with `module`. An importer needs all of them.
_COMPANION_EXTS = [".olean.server", ".olean.private", ".ir", ".ir.sig"]

def _is_compiled_module_file(path):
    if path.endswith(".olean"):
        return True
    for ext in _COMPANION_EXTS:
        if path.endswith(ext):
            return True
    return False

def _declare_module_outputs(ctx, root_dir, rel):
    """Declare `X.olean` for the source at `rel`, and its companions if asked.

    Returns (olean, [companions]). Whether a source is a `module` is not known
    until it is read, so the target says so with `module_system`.
    """
    base = "{}/{}".format(root_dir, rel[:-len(".lean")])
    olean = ctx.actions.declare_file(base + ".olean")
    if not ctx.attr.module_system:
        return olean, []
    return olean, [ctx.actions.declare_file(base + ext) for ext in _COMPANION_EXTS]

def _module_system_line(ctx):
    return "module_system\t" + ("1" if ctx.attr.module_system else "0")

_MODULE_SYSTEM_ATTR = attr.bool(
    default = False,
    doc = "Set True when the sources use Lean's module system, that is, each begins " +
          "with `module`. Lean then writes `X.olean.server`, `X.olean.private`, `X.ir` " +
          "and `X.ir.sig` beside `X.olean`, importers need all of them, and the rule " +
          "can only keep files it declares ahead of time. Every source of the target " +
          "must be of the same kind: the build fails, naming the file and this " +
          "attribute, when one is not.",
)

_FORBID_SORRY_ATTR = attr.bool(default = True, doc = _FORBID_SORRY_DOC)

def _lean_toolchain_impl(ctx):
    return [platform_common.ToolchainInfo(
        leantc = LeanToolchainInfo(
            lean = ctx.executable.lean,
            runtime = ctx.attr.runtime[DefaultInfo].files,
            leanc = ctx.executable.leanc,
            linker_files = ctx.attr.linker_files[DefaultInfo].files if ctx.attr.linker_files else None,
        ),
    )]

lean_toolchain = rule(
    implementation = _lean_toolchain_impl,
    attrs = {
        "lean": attr.label(
            executable = True,
            cfg = "exec",
            allow_single_file = True,
            mandatory = True,
        ),
        "runtime": attr.label(mandatory = True),
        "leanc": attr.label(
            executable = True,
            cfg = "exec",
            allow_single_file = True,
            doc = "The `leanc` of the distribution. Only native executables need it.",
        ),
        "linker_files": attr.label(
            doc = "What `leanc` reads: the bundled clang and linker, the headers and " +
                  "the static libraries. Only native executables need it.",
        ),
    },
)

def _module_path(src_short_path, file_package):
    """Relativize a source file against its OWN package to get its module path.

    The result is used to stage the file + derive its Lean module name.
    `file_package` is the package of the file itself (`src.owner.package`),
    NOT the consuming rule's package. This lets a rule mix sources from
    different packages — in particular cross-repo kernel sources like
    `@polyglot_ast//lean:Polyglot/C/Ast.lean` (package `lean`) consumed by
    a rule in a differently-named package (e.g. `//engine`). Both stage to
    `Polyglot/C/Ast.lean` regardless of the consumer's package.

    Handles external-repo sources where Bazel produces a short_path like
    `../<repo>+/<package>/<file>`; the `../<repo>+/` prefix is stripped
    first, leaving `<package>/<file>` which is then package-relativized.
    """
    if src_short_path.startswith("../"):
        rest = src_short_path[len("../"):]
        slash = rest.find("/")
        if slash >= 0:
            src_short_path = rest[slash + 1:]
    if file_package == "":
        return src_short_path
    if not src_short_path.startswith(file_package + "/"):
        fail("source %s is not inside its package %s" % (src_short_path, file_package))
    return src_short_path[len(file_package) + 1:]

# The manifest path includes configuration, repository, package, and target.
# Keep scratch beside it so local/fallback actions cannot share staged modules.
def _lean_test_impl(ctx):
    tc = ctx.toolchains["@rules_lean//lean:toolchain_type"].leantc
    name = ctx.label.name
    manifest = ctx.actions.declare_file(name + ".topo_manifest")

    rel_paths = []
    entry_rel = None
    consumer_tops = {}
    for src in ctx.files.srcs:
        rel = _module_path(src.short_path, src.owner.package)
        rel_paths.append((src, rel))
        consumer_tops[rel.split("/")[0]] = True
        if rel == ctx.attr.entry:
            entry_rel = rel

    if entry_rel == None:
        fail("entry %r not found among srcs (got %s)" % (ctx.attr.entry, [r for (_, r) in rel_paths]))

    dep_markers, dep_files = _collect_dep_lean_info(ctx.attr.deps)
    dep_marker_dirs = [m.path[:m.path.rfind("/")] for m in dep_markers.to_list()]

    # The type-check IS the test: compile every src (import-topological) at build
    # time via the driver. If anything fails to type-check, the marker action
    # fails → the test target fails to build → red. The test executable is then a
    # trivial pass (the marker is a build prerequisite). No compile shell.
    marker = ctx.actions.declare_file(name + ".typecheck_ok")
    lines = [
        "lean\t" + tc.lean.path,
        "work\t" + manifest.path + ".work",
        "marker\t" + marker.path,
    ]
    for src, rel in rel_paths:
        lines.append("stage\t" + src.path + "\t" + rel)
        lines.append("module\t" + rel)
    lines.append(_forbid_sorry_line(ctx))
    jobs = _compile_jobs(ctx, len(rel_paths))
    lines.append(_jobs_line(jobs))
    lines += _dep_manifest_lines(dep_files, dep_marker_dirs, consumer_tops)

    ctx.actions.write(output = manifest, content = "\n".join(lines) + "\n")
    ctx.actions.run(
        executable = tc.lean,
        arguments = ["--run", ctx.attr._driver[LeanToolsInfo].driver.path, manifest.path],
        env = {"LEAN_PATH": ctx.attr._driver[LeanToolsInfo].lean_path},
        outputs = [marker],
        inputs = depset(
            direct = _tools(ctx) + [manifest, tc.lean] + [s for (s, _) in rel_paths],
            transitive = [tc.runtime, dep_files],
        ),
        mnemonic = "LeanTest",
        resource_set = _resource_set(jobs),
        progress_message = "Lean test %s" % name,
    )

    runner = ctx.actions.declare_file(name + ".sh")
    ctx.actions.write(
        output = runner,
        is_executable = True,
        content = "#!/bin/sh\nexit 0\n",
    )
    return [DefaultInfo(executable = runner, runfiles = ctx.runfiles(files = [marker]))]

lean_test = rule(
    implementation = _lean_test_impl,
    test = True,
    attrs = {
        "srcs": attr.label_list(
            allow_files = [".lean"],
            mandatory = True,
            doc = "All .lean files in the proof tree. Module path is derived from the file's path relative to this BUILD.bazel's package. Compiled in import-topological order, so list order is irrelevant — `glob([\"**/*.lean\"])` is fine.",
        ),
        "entry": attr.string(
            mandatory = True,
            doc = "Path of the entry-point .lean file relative to the package.",
        ),
        "deps": attr.label_list(
            providers = [LeanInfo],
            doc = "Prebuilt Lean libraries. Same-top-namespace deps are staged into the compile root; disjoint ones are on LEAN_PATH.",
        ),
        "forbid_sorry": _FORBID_SORRY_ATTR,
        "_compile_jobs": _COMPILE_JOBS_ATTR,
        "_driver": _DRIVER_ATTR,
    },
    toolchains = ["@rules_lean//lean:toolchain_type"],
)

def _lean_emit_impl(ctx):
    tc = ctx.toolchains["@rules_lean//lean:toolchain_type"].leantc
    name = ctx.label.name
    manifest = ctx.actions.declare_file(name + ".topo_manifest")
    output = ctx.outputs.out

    rel_paths = []
    entry_rel = None
    for src in ctx.files.srcs:
        rel = _module_path(src.short_path, src.owner.package)
        rel_paths.append((src, rel))
        if rel == ctx.attr.entry:
            entry_rel = rel

    if entry_rel == None:
        fail("entry %r not found among srcs (got %s)" %
             (ctx.attr.entry, [r for (_, r) in rel_paths]))

    # `data` files: staged alongside srcs in the work dir but NOT
    # compiled. Lets the entry script open them at runtime via a
    # workspace-relative path (the action runs from $WORK). Used e.g.
    # for `.dat` / `.txt` fixture inputs.
    #
    # External-repo data files (e.g. `@some_repo//path:file`) have
    # short_paths like `../+canon+some_repo/path/file`. We strip the
    # leading `../<repo>/` so the file lands under $WORK at its
    # natural workspace-relative path. Workspace-local data uses its
    # short_path verbatim. No package-prefix check (data files are
    # arbitrary fixtures, not Lean modules — they don't need to live
    # inside the rule's package).
    data_paths = []
    for d in ctx.files.data:
        sp = d.short_path
        if sp.startswith("../"):
            rest = sp[len("../"):]
            slash = rest.find("/")
            if slash >= 0:
                sp = rest[slash + 1:]
        data_paths.append((d, sp))

    dep_markers, dep_files = _collect_dep_lean_info(ctx.attr.deps)
    dep_marker_dirs = [m.path[:m.path.rfind("/")] for m in dep_markers.to_list()]
    consumer_tops = {rel.split("/")[0]: True for (_, rel) in rel_paths}

    # Manifest: compile the srcs (topo), stage `data` (uncompiled), then `--run`
    # the entry with its stdout captured to `out`. (See topo_compile.lean.)
    lines = [
        "lean\t" + tc.lean.path,
        "work\t" + manifest.path + ".work",
        "entry\t" + entry_rel,
        "stdout\t" + output.path,
    ]
    for src, rel in rel_paths:
        lines.append("stage\t" + src.path + "\t" + rel)
        lines.append("module\t" + rel)
    for src, rel in data_paths:
        lines.append("stage\t" + src.path + "\t" + rel)
    lines.append(_forbid_sorry_line(ctx))
    jobs = _compile_jobs(ctx, len(rel_paths))
    lines.append(_jobs_line(jobs))
    lines += _dep_manifest_lines(dep_files, dep_marker_dirs, consumer_tops)

    ctx.actions.write(output = manifest, content = "\n".join(lines) + "\n")

    ctx.actions.run(
        executable = tc.lean,
        arguments = ["--run", ctx.attr._driver[LeanToolsInfo].driver.path, manifest.path],
        env = {"LEAN_PATH": ctx.attr._driver[LeanToolsInfo].lean_path},
        outputs = [output],
        inputs = depset(
            direct = (
                _tools(ctx) + [manifest, tc.lean] +
                [src for (src, _) in rel_paths] +
                [src for (src, _) in data_paths]
            ),
            transitive = [tc.runtime, dep_files],
        ),
        mnemonic = "LeanEmit",
        resource_set = _resource_set(jobs),
        progress_message = "Lean emit %s" % name,
    )

    return [DefaultInfo(files = depset([output]))]

lean_emit = rule(
    implementation = _lean_emit_impl,
    attrs = {
        "srcs": attr.label_list(
            allow_files = [".lean"],
            mandatory = True,
        ),
        "entry": attr.string(
            mandatory = True,
            doc = "Path of the entry-point .lean file (relative to the package) defining `main : IO Unit`. Stdout is captured to `out`.",
        ),
        "out": attr.output(
            mandatory = True,
            doc = "The emitted artifact (one file). Filename should reflect the artifact kind.",
        ),
        "deps": attr.label_list(providers = [LeanInfo]),
        "data": attr.label_list(
            allow_files = True,
            doc = "Non-Lean files staged alongside `srcs` in the action's work directory (NOT compiled). The Lean entry runs from that directory, so it can `IO.FS.readFile` them by their package-relative path. Typical use: fixture `.dat` / `.txt` / `.json` inputs the entry processes.",
        ),
        "forbid_sorry": _FORBID_SORRY_ATTR,
        "_compile_jobs": _COMPILE_JOBS_ATTR,
        "_driver": _DRIVER_ATTR,
    },
    toolchains = ["@rules_lean//lean:toolchain_type"],
)

# =============================================================================
# lean_regen_test: assert a committed file matches the current
# `lean_emit` output for a given Lean main. Captures the "Lean spec is
# the source of truth; the committed Rust/C/whatever was emitted from
# it" idiom that consumers like rules_postgres' Pg.Ir cluster gates
# build their `Gate 1 — regen idempotence` checks on.
#
# Expands to a `lean_emit` (running Lean as a sandboxed Bazel action +
# capturing stdout) plus a skylib `diff_test` (byte-exact comparison
# against the committed `expected` label). Fails the build whenever
# the committed file has drifted from what the Lean source-of-truth
# currently emits — exactly the failure mode `Lean spec edited, regen
# forgotten` introduces.
#
# Usage:
#
#   load("@rules_lean//lean:lean.bzl", "lean_regen_test")
#
#   lean_regen_test(
#       name = "regen_int_arith",                # diff_test target name
#       srcs = [...],                            # ordered .lean deps
#       entry = "Pg/Ir/Emit/IntArith.lean",      # has `main : IO Unit`
#       expected = "//rust/pg_int4_arith:lib_rs",
#   )
#
# `bazel test //path:regen_int_arith` fails with the diff if the Lean
# emit and `expected` disagree.
# =============================================================================
def lean_regen_test(name, srcs, entry, expected, out = None, deps = None, data = None, tags = None):
    """Assert a committed file matches the current `lean_emit` output.

    Args:
      name: target name for the generated diff_test (e.g.
        `regen_int_arith`). The helper `lean_emit` is named
        `<name>_emit`.
      srcs: list of `.lean` source labels needed to compile the
        entry. Compiled in import-topological order, so list order
        is irrelevant (a `glob()` is fine). Must include the entry.
      entry: path of the entry-point `.lean` file (relative to the
        rule's package) defining `main : IO Unit`. Stdout is captured.
      expected: Bazel label of the committed file the lean_emit
        output is diffed against.
      out: optional filename for the emitted artifact (defaults to
        `<name>_emit.out`).
      deps: optional list of `LeanInfo`-providing deps for prebuilt
        olean closures (passed through to `lean_emit`).
      data: optional runtime files the entry point reads while it
        executes (passed through to `lean_emit`). Paths resolve
        relative to the emit action's working directory.
      tags: optional tags propagated to the generated `diff_test`
        target only.
    """
    if out == None:
        out = name + "_emit.out"

    emit_name = name + "_emit"

    lean_emit(
        name = emit_name,
        srcs = srcs,
        entry = entry,
        out = out,
        deps = deps if deps else [],
        data = data if data else [],
    )

    _diff_test(
        name = name,
        file1 = ":" + emit_name,
        file2 = expected,
        tags = tags if tags else [],
    )

# =============================================================================
# lean_main_test: compile + run a Lean entry as a test. Passes iff
# the entry's `main : IO UInt32` exits 0. No expected-output diff
# needed — exit code IS the test result.
#
# Use case: gates that check a Lean script self-validates (e.g.
# round-trip stability, structural equivalence) where the script
# already returns the right exit code. Drops the need for a
# committed `expected.txt` fixture.
# =============================================================================

def _lean_main_test_impl(ctx):
    tc = ctx.toolchains["@rules_lean//lean:toolchain_type"].leantc
    name = ctx.label.name
    manifest = ctx.actions.declare_file(name + ".topo_manifest")

    rel_paths = []
    entry_rel = None
    consumer_tops = {}
    for src in ctx.files.srcs:
        rel = _module_path(src.short_path, src.owner.package)
        rel_paths.append((src, rel))
        consumer_tops[rel.split("/")[0]] = True
        if rel == ctx.attr.entry:
            entry_rel = rel

    if entry_rel == None:
        fail("entry %r not found among srcs (got %s)" %
             (ctx.attr.entry, [r for (_, r) in rel_paths]))

    data_paths = []
    for d in ctx.files.data:
        sp = d.short_path
        if sp.startswith("../"):
            rest = sp[len("../"):]
            slash = rest.find("/")
            if slash >= 0:
                sp = rest[slash + 1:]
        data_paths.append((d, sp))

    dep_markers, dep_files = _collect_dep_lean_info(ctx.attr.deps)
    dep_marker_dirs = [m.path[:m.path.rfind("/")] for m in dep_markers.to_list()]

    # Compile every src + `--run` the entry at build time via the driver. If the
    # entry's `main` exits non-zero (or anything fails to compile), the action
    # fails → the test target fails to build → red. The marker (written last)
    # proves a clean run; the test executable is a trivial pass. No shell.
    marker = ctx.actions.declare_file(name + ".run_ok")
    lines = [
        "lean\t" + tc.lean.path,
        "work\t" + manifest.path + ".work",
        "entry\t" + entry_rel,
        "marker\t" + marker.path,
    ]
    for src, rel in rel_paths:
        lines.append("stage\t" + src.path + "\t" + rel)
        lines.append("module\t" + rel)
    for src, rel in data_paths:
        lines.append("stage\t" + src.path + "\t" + rel)
    lines.append(_forbid_sorry_line(ctx))
    jobs = _compile_jobs(ctx, len(rel_paths))
    lines.append(_jobs_line(jobs))
    lines += _dep_manifest_lines(dep_files, dep_marker_dirs, consumer_tops)

    ctx.actions.write(output = manifest, content = "\n".join(lines) + "\n")
    ctx.actions.run(
        executable = tc.lean,
        arguments = ["--run", ctx.attr._driver[LeanToolsInfo].driver.path, manifest.path],
        env = {"LEAN_PATH": ctx.attr._driver[LeanToolsInfo].lean_path},
        outputs = [marker],
        inputs = depset(
            direct = (
                _tools(ctx) + [manifest, tc.lean] +
                [src for (src, _) in rel_paths] +
                [src for (src, _) in data_paths]
            ),
            transitive = [tc.runtime, dep_files],
        ),
        mnemonic = "LeanMainTest",
        resource_set = _resource_set(jobs),
        progress_message = "Lean main test %s" % name,
    )

    runner = ctx.actions.declare_file(name + ".sh")
    ctx.actions.write(output = runner, is_executable = True, content = "#!/bin/sh\nexit 0\n")
    return [DefaultInfo(executable = runner, runfiles = ctx.runfiles(files = [marker]))]

lean_main_test = rule(
    implementation = _lean_main_test_impl,
    test = True,
    attrs = {
        "srcs": attr.label_list(
            allow_files = [".lean"],
            mandatory = True,
            doc = "All .lean files needed to compile the entry. Compiled in import-topological order, so list order is irrelevant (a `glob()` is fine).",
        ),
        "entry": attr.string(
            mandatory = True,
            doc = "Path of the entry-point .lean file (relative to the package) defining `main : IO UInt32` (test result = exit code).",
        ),
        "deps": attr.label_list(providers = [LeanInfo]),
        "data": attr.label_list(
            allow_files = True,
            doc = "Non-Lean files staged at their workspace-relative path in the action's work directory. The Lean entry runs from that directory, so it can `IO.FS.readFile` them.",
        ),
        "forbid_sorry": _FORBID_SORRY_ATTR,
        "_compile_jobs": _COMPILE_JOBS_ATTR,
        "_driver": _DRIVER_ATTR,
    },
    toolchains = ["@rules_lean//lean:toolchain_type"],
)

# =============================================================================
# lean_library: compile .lean sources to a persistent .olean import-root tree
# (build outputs) and expose it as LeanInfo, so one module can be a *compiled*
# dependency of another. DefaultInfo carries only THIS library's own tree (the
# unit a `lean_olean_archive` packages); LeanInfo carries the transitive
# closure (own + deps) so downstream consumers list only direct deps.
# =============================================================================

_MARKER_NAME = ".lean_root"

def _lean_option_lines(ctx):
    """Manifest lines that pass `lean_options` to every compile as `-D`."""
    return ["lean_arg\t-D" + option for option in ctx.attr.lean_options]

def _import_closures(name, rels, module_imports):
    """For each source, every source of the target it imports, directly or not.

    `module_imports` maps a source to the sources of this target it imports
    directly. Entries for files outside `rels` are ignored, so one generated
    table can serve several targets of a package.
    """
    known = {rel: True for rel in rels}
    direct = {}
    for rel in rels:
        if rel not in module_imports:
            fail(("lean_library {}: module_imports has no entry for {}. It needs one for " +
                  "every source, with an empty list for a file that imports none of the " +
                  "others. Generate the table again if a file was added.").format(name, rel))
        direct[rel] = [d for d in module_imports[rel] if d in known and d != rel]

    closures = {}
    for rel in rels:
        seen = {}
        todo = list(direct[rel])

        # Starlark has no `while`: each pass takes one file off the list, and
        # there are at most len(rels) distinct files to take.
        for _ in range(len(rels) * len(rels) + 1):
            if not todo:
                break
            d = todo.pop()
            if d in seen:
                continue
            if d == rel:
                fail("lean_library {}: module_imports has an import cycle through {}".format(name, rel))
            seen[d] = True
            todo.extend(direct[d])
        closures[rel] = sorted(seen.keys())
    return closures

_NATIVE_LIBRARY_DOC = (
    "If True, also keep the C code Lean generates for each source and compile it, " +
    "so that a `lean_binary` with `native = True` can link this library. Every " +
    "library such a binary depends on needs it."
)

def _declare_c_units(ctx, units):
    """[(rel, File)]: the C file of each source, when the target is `native`."""
    if not ctx.attr.native:
        return []
    return [
        (rel, ctx.actions.declare_file("{}_c/{}.c".format(ctx.label.name, rel[:-len(".lean")])))
        for (_, rel, _) in units
    ]

def _compile_c_units(ctx, tc, c_units):
    """Compile each generated C file to an object, one action per file."""
    if not c_units:
        return []
    if not tc.leanc:
        fail("{}: native = True needs a Lean toolchain with `leanc` (lean_toolchain(leanc = ..., linker_files = ...)). The toolchains of lake.workspace have it.".format(ctx.label))
    objects = []
    for rel, c_file in c_units:
        obj = ctx.actions.declare_file("{}_c/{}.o".format(ctx.label.name, rel[:-len(".lean")]))
        ctx.actions.run(
            executable = tc.leanc,
            arguments = ["-c", "-O3", "-DNDEBUG", "-o", obj.path, c_file.path],
            inputs = depset([c_file], transitive = [tc.linker_files]),
            outputs = [obj],
            mnemonic = "LeanCc",
            progress_message = "Compiling C of Lean module %s of %s" % (rel, ctx.label.name),
        )
        objects.append(obj)
    return objects

def _dep_objects(ctx):
    """The objects of every dep, for a native target. Fails on a dep without them."""
    objects = []
    for dep in ctx.attr.deps:
        info = dep[LeanInfo]
        if not getattr(info, "native", False):
            fail(("{me}: native = True, but its dependency {dep} has no native code. " +
                  "Set native = True on {dep} too (a lean_library), since an executable " +
                  "links the code of everything it imports.").format(me = ctx.label, dep = dep.label))
        objects.append(info.objects)
    return depset(transitive = objects)

def _lean_library_per_module(ctx, tc, root_dir, units, marker, dep_markers, dep_files, dep_marker_dirs, consumer_tops):
    """One action per source: a change rebuilds only the files that import it.

    Each action compiles one file. Its inputs are that file and the compiled
    files of the sources it imports, so Bazel runs independent files at the
    same time, across machines with remote execution, and reuses the cached
    result of every file a change does not reach.
    """
    name = ctx.label.name
    closures = _import_closures(name, [rel for (_, rel, _) in units], ctx.attr.module_imports)
    dep_lines = _dep_manifest_lines(dep_files, dep_marker_dirs, consumer_tops)

    compiled = {}  # rel -> [(File, path relative to the compile root)]
    for _, rel, olean in units:
        base = rel[:-len(".lean")]
        compiled[rel] = [(olean, base + ".olean")]
        if ctx.attr.module_system:
            for ext in _COMPANION_EXTS:
                compiled[rel].append((ctx.actions.declare_file("{}/{}{}".format(root_dir, base, ext)), base + ext))

    c_units = _declare_c_units(ctx, units)
    c_by_rel = {rel: c_file for rel, c_file in c_units}
    own_files = [marker]
    for src, rel, _ in units:
        manifest = ctx.actions.declare_file("{}.{}.topo_manifest".format(name, rel[:-len(".lean")].replace("/", ".")))
        lines = [
            "lean\t" + tc.lean.path,
            "work\t" + manifest.path + ".work",
            "stage\t" + src.path + "\t" + rel,
            "module\t" + rel,
            "output\t" + rel + "\t" + compiled[rel][0][0].path,
            "declared_imports\t" + rel + "\t" + ",".join(ctx.attr.module_imports[rel]),
        ]
        if rel in c_by_rel:
            lines.append("c_output\t" + rel + "\t" + c_by_rel[rel].path)
        imported = []
        for d in closures[rel]:
            for f, staged_at in compiled[d]:
                lines.append("stage\t" + f.path + "\t" + staged_at)
                imported.append(f)
        lines.append(_forbid_sorry_line(ctx))
        lines.append(_jobs_line(1))
        lines.append(_module_system_line(ctx))
        lines += _lean_option_lines(ctx)
        lines += dep_lines
        ctx.actions.write(output = manifest, content = "\n".join(lines) + "\n")

        outputs = [f for f, _ in compiled[rel]]
        own_files += outputs
        if rel in c_by_rel:
            outputs = outputs + [c_by_rel[rel]]
        ctx.actions.run(
            executable = tc.lean,
            arguments = ["--run", ctx.attr._driver[LeanToolsInfo].driver.path, manifest.path],
            env = {"LEAN_PATH": ctx.attr._driver[LeanToolsInfo].lean_path},
            outputs = outputs,
            inputs = depset(
                direct = _tools(ctx) + [manifest, tc.lean, src] + imported,
                transitive = [tc.runtime, dep_files],
            ),
            mnemonic = "LeanModule",
            progress_message = "Lean module %s of %s" % (rel, name),
        )

    ctx.actions.write(output = marker, content = "rules_lean ok\n")
    return [
        DefaultInfo(files = depset(own_files)),
        LeanInfo(
            markers = depset([marker], transitive = [dep_markers]),
            files = depset(own_files, transitive = [dep_files]),
            native = ctx.attr.native,
            objects = depset(_compile_c_units(ctx, tc, c_units), transitive = [_dep_objects(ctx)]) if ctx.attr.native else depset(),
        ),
    ]

def _lean_library_impl(ctx):
    tc = ctx.toolchains["@rules_lean//lean:toolchain_type"].leantc
    name = ctx.label.name
    root_dir = name + "_lib"

    dep_markers, dep_files = _collect_dep_lean_info(ctx.attr.deps)
    dep_marker_dirs = [m.path[:m.path.rfind("/")] for m in dep_markers.to_list()]

    # srcs → (rel, declared .olean output); collect this lib's top-level
    # namespaces (used to decide which deps must share the compile root).
    units = []  # (src File, rel, olean File)
    companions = []
    consumer_tops = {}
    for src in ctx.files.srcs:
        rel = _module_path(src.short_path, src.owner.package)
        if not rel.endswith(".lean"):
            fail("lean_library srcs must be .lean files; got %s" % rel)
        consumer_tops[rel.split("/")[0]] = True
        olean, extra = _declare_module_outputs(ctx, root_dir, rel)
        companions += extra
        units.append((src, rel, olean))

    marker = ctx.actions.declare_file("{}/{}".format(root_dir, _MARKER_NAME))

    if ctx.attr.module_imports:
        return _lean_library_per_module(ctx, tc, root_dir, units, marker, dep_markers, dep_files, dep_marker_dirs, consumer_tops)

    manifest = ctx.actions.declare_file(name + ".topo_manifest")

    # Build the topo-compile driver manifest (see lean/private/topo_compile.lean).
    lines = [
        "lean\t" + tc.lean.path,
        "work\t" + manifest.path + ".work",
        "marker\t" + marker.path,
    ]
    for src, rel, olean in units:
        lines.append("stage\t" + src.path + "\t" + rel)
        lines.append("module\t" + rel)
        lines.append("output\t" + rel + "\t" + olean.path)
    c_units = _declare_c_units(ctx, units)
    lines += ["c_output\t" + rel + "\t" + c_file.path for rel, c_file in c_units]

    lines.append(_forbid_sorry_line(ctx))
    jobs = _compile_jobs(ctx, len(units))
    lines.append(_jobs_line(jobs))
    lines.append(_module_system_line(ctx))
    lines += _lean_option_lines(ctx)
    lines += _dep_manifest_lines(dep_files, dep_marker_dirs, consumer_tops)

    ctx.actions.write(output = manifest, content = "\n".join(lines) + "\n")

    own_files = [olean for (_, _, olean) in units] + companions + [marker]
    ctx.actions.run(
        executable = tc.lean,
        arguments = ["--run", ctx.attr._driver[LeanToolsInfo].driver.path, manifest.path],
        env = {"LEAN_PATH": ctx.attr._driver[LeanToolsInfo].lean_path},
        outputs = own_files + [c_file for _, c_file in c_units],
        inputs = depset(
            direct = _tools(ctx) + [manifest, tc.lean] + [s for (s, _, _) in units],
            transitive = [tc.runtime, dep_files],
        ),
        mnemonic = "LeanLibrary",
        resource_set = _resource_set(jobs),
        progress_message = "Lean library %s" % name,
    )

    return [
        DefaultInfo(files = depset(own_files)),
        LeanInfo(
            markers = depset([marker], transitive = [dep_markers]),
            files = depset(own_files, transitive = [dep_files]),
            native = ctx.attr.native,
            objects = depset(_compile_c_units(ctx, tc, c_units), transitive = [_dep_objects(ctx)]) if ctx.attr.native else depset(),
        ),
    ]

lean_library = rule(
    implementation = _lean_library_impl,
    attrs = {
        "srcs": attr.label_list(
            allow_files = [".lean"],
            mandatory = True,
            doc = "All .lean files in this library. Module path is derived from the file's path relative to its own package. Compiled in import-topological order, so list order is irrelevant (a `glob()` is fine).",
        ),
        "deps": attr.label_list(
            providers = [LeanInfo],
            doc = "Compiled Lean libraries this one imports. Same-top-namespace deps are staged into the compile root; disjoint ones are on LEAN_PATH. All propagate transitively in this library's LeanInfo.",
        ),
        "forbid_sorry": _FORBID_SORRY_ATTR,
        "module_system": _MODULE_SYSTEM_ATTR,
        "lean_options": attr.string_list(
            default = [],
            doc = "Options for every source of this library, as `name=value`: " +
                  "`[\"autoImplicit=false\", \"linter.missingDocs=true\"]`. Each is " +
                  "passed to `lean` as `-Dname=value`, which is what a Lake package's " +
                  "`leanOptions` does.",
        ),
        "native": attr.bool(default = False, doc = _NATIVE_LIBRARY_DOC),
        "module_imports": attr.string_list_dict(
            default = {},
            doc = "Which sources of this target each source imports, as paths relative " +
                  "to the package: `{\"Lib/A.lean\": [\"Lib/B.lean\"], \"Lib/B.lean\": []}`. " +
                  "When given, every source compiles in its own action, so a change " +
                  "rebuilds only the files that import it, directly or not, and the " +
                  "rest come from the cache. Without it the whole target is one action " +
                  "that recompiles every source on any change. Bazel has to know the " +
                  "imports before it reads the sources, which is why they are stated " +
                  "here. The `lean_imports` extension in `@rules_lean//lean:imports.bzl` " +
                  "writes the table from the sources. A table that lags behind the " +
                  "sources fails the build with a message naming the file and the import.",
        ),
        "_compile_jobs": _COMPILE_JOBS_ATTR,
        "_driver": _DRIVER_ATTR,
    },
    toolchains = ["@rules_lean//lean:toolchain_type"],
    doc = "Compile .lean sources to a persistent .olean import-root tree and expose it as LeanInfo.",
)

# =============================================================================
# lean_binary: a runnable Lean executable. Compiles all srcs to an .olean
# import root (like lean_library), then emits a runner that `lean --run`s the
# entry against that root, forwarding command-line args to the program's
# `main (args : List String)`. Unlike lean_emit (build-time, fixed stdout) /
# lean_main_test (build-time test), this runs at runtime with real argv — so a
# Lean lowering can be a real CLI tool (e.g. a codec deparse reading a file).
# =============================================================================

def _lean_binary_impl(ctx):
    tc = ctx.toolchains["@rules_lean//lean:toolchain_type"].leantc
    name = ctx.label.name
    manifest = ctx.actions.declare_file(name + ".topo_manifest")
    root_dir = name + "_bin"

    entry_rel = None
    entry_src = None
    units = []  # (src, rel, olean)
    companions = []
    consumer_tops = {}
    for src in ctx.files.srcs:
        rel = _module_path(src.short_path, src.owner.package)
        if not rel.endswith(".lean"):
            fail("lean_binary srcs must be .lean files; got %s" % rel)
        consumer_tops[rel.split("/")[0]] = True
        olean, extra = _declare_module_outputs(ctx, root_dir, rel)
        companions += extra
        units.append((src, rel, olean))
        if rel == ctx.attr.entry:
            entry_rel = rel
            entry_src = src
    if entry_rel == None:
        fail("entry %r not found among srcs" % ctx.attr.entry)

    dep_markers, dep_files = _collect_dep_lean_info(ctx.attr.deps)
    dep_marker_dirs = [m.path[:m.path.rfind("/")] for m in dep_markers.to_list()]

    marker = ctx.actions.declare_file("{}/{}".format(root_dir, _MARKER_NAME))
    lines = [
        "lean\t" + tc.lean.path,
        "work\t" + manifest.path + ".work",
        "marker\t" + marker.path,
    ]
    for src, rel, olean in units:
        lines.append("stage\t" + src.path + "\t" + rel)
        lines.append("module\t" + rel)
        lines.append("output\t" + rel + "\t" + olean.path)
    c_units = _declare_c_units(ctx, units)
    lines += ["c_output\t" + rel + "\t" + c_file.path for rel, c_file in c_units]
    lines.append(_forbid_sorry_line(ctx))
    jobs = _compile_jobs(ctx, len(units))
    lines.append(_jobs_line(jobs))
    lines.append(_module_system_line(ctx))
    lines += _dep_manifest_lines(dep_files, dep_marker_dirs, consumer_tops)

    ctx.actions.write(output = manifest, content = "\n".join(lines) + "\n")
    own_oleans = [olean for (_, _, olean) in units] + companions
    ctx.actions.run(
        executable = tc.lean,
        arguments = ["--run", ctx.attr._driver[LeanToolsInfo].driver.path, manifest.path],
        env = {"LEAN_PATH": ctx.attr._driver[LeanToolsInfo].lean_path},
        outputs = own_oleans + [marker] + [c_file for _, c_file in c_units],
        inputs = depset(
            direct = _tools(ctx) + [manifest, tc.lean] + [s for (s, _, _) in units],
            transitive = [tc.runtime, dep_files],
        ),
        mnemonic = "LeanBinary",
        resource_set = _resource_set(jobs),
        progress_message = "Lean binary %s" % name,
    )

    if ctx.attr.native:
        # A real executable: the C that Lean generated for these sources and
        # for every library they import, linked by the toolchain's own `leanc`.
        # It needs no Lean at run time.
        objects = depset(_compile_c_units(ctx, tc, c_units), transitive = [_dep_objects(ctx)])
        binary = ctx.actions.declare_file(name)
        args = ctx.actions.args()
        args.add("-o", binary)
        args.add_all(objects)
        ctx.actions.run(
            executable = tc.leanc,
            arguments = [args],
            inputs = depset(transitive = [objects, tc.linker_files]),
            outputs = [binary],
            mnemonic = "LeanLink",
            progress_message = "Linking Lean executable %s" % name,
        )
        return [DefaultInfo(executable = binary, files = depset([binary]))]

    # Runner: `lean --run <entry-source> "$@"` with LEAN_PATH = the olean root.
    lean_rf = tc.lean.short_path
    if lean_rf.startswith("../"):
        lean_rf = lean_rf[len("../"):]
    pkg = ctx.label.package
    root_rf = (pkg + "/" if pkg else "") + root_dir
    runner = ctx.actions.declare_file(name)
    ctx.actions.write(
        output = runner,
        is_executable = True,
        content = """#!/usr/bin/env bash
set -euo pipefail
if [[ -n "${{RUNFILES_DIR:-}}" ]]; then rf="$RUNFILES_DIR"
elif [[ -d "$0.runfiles" ]]; then rf="$0.runfiles"
else rf="${{BASH_SOURCE[0]}}.runfiles"; fi
ws="{ws}"
exec env LEAN_PATH="$rf/$ws/{root}" "$rf/{lean}" --run "$rf/$ws/{entry}" "$@"
""".format(ws = ctx.workspace_name, root = root_rf, lean = lean_rf, entry = entry_src.short_path),
    )

    # lean --run sees this binary's root, so stage the full compiled dependency
    # closure there as well. Keep own modules authoritative when namespaces overlap.
    own_modules = {}
    for (_, rel, _) in units:
        own_modules[rel[:-len(".lean")] + ".olean"] = True
        for ext in _COMPANION_EXTS:
            own_modules[rel[:-len(".lean")] + ext] = True
    runtime_links = {}
    for file in dep_files.to_list():
        if not _is_compiled_module_file(file.path):
            continue
        for dep_root in dep_marker_dirs:
            prefix = dep_root + "/"
            if file.path.startswith(prefix):
                rel = file.path[len(prefix):]
                link = root_rf + "/" + rel
                if rel not in own_modules and link not in runtime_links:
                    runtime_links[link] = file
                break
    runfiles = ctx.runfiles(
        symlinks = runtime_links,
        files = own_oleans + [marker, entry_src, tc.lean],
        transitive_files = depset(transitive = [tc.runtime, dep_files]),
    )
    return [DefaultInfo(executable = runner, runfiles = runfiles)]

lean_binary = rule(
    implementation = _lean_binary_impl,
    executable = True,
    attrs = {
        "srcs": attr.label_list(allow_files = [".lean"], mandatory = True),
        "entry": attr.string(mandatory = True, doc = "Module-path of the src whose `main` is the entry point."),
        "deps": attr.label_list(providers = [LeanInfo]),
        "forbid_sorry": _FORBID_SORRY_ATTR,
        "module_system": _MODULE_SYSTEM_ATTR,
        "native": attr.bool(
            default = False,
            doc = "If True, build a real executable: the C code Lean generates for " +
                  "the sources and for every library they import, compiled and " +
                  "linked with the `leanc` of the toolchain. It starts at once and " +
                  "needs no Lean at run time. Every `lean_library` in `deps` needs " +
                  "`native = True` too. If False (the default), the target runs its " +
                  "entry with `lean --run`.",
        ),
        "_compile_jobs": _COMPILE_JOBS_ATTR,
        "_driver": _DRIVER_ATTR,
    },
    toolchains = ["@rules_lean//lean:toolchain_type"],
    doc = "A runnable Lean executable: compiles srcs to an olean root and `lean --run`s the entry with runtime argv. With `native = True` it is compiled to machine code.",
)

# =============================================================================
# lean_olean_archive: tar a lean_library's OWN .olean import-root tree into a
# deployable artifact. The tarball unpacks to an import root (`Foo/Bar.olean`,
# `.lean_root` at top) consumable by `lean_imported_library`. One archive per
# `(lean-version, os, arch)` — build it on each target platform (oleans are not
# cross-compilable); the release/upload step names the asset per-platform.
# =============================================================================

def _lean_olean_archive_impl(ctx):
    own_files = ctx.attr.library[DefaultInfo].files.to_list()
    marker = None
    for f in own_files:
        if f.basename == _MARKER_NAME:
            marker = f
    if marker == None:
        fail("library %s has no %s marker; is it a lean_library?" % (ctx.attr.library.label, _MARKER_NAME))
    root = marker.dirname

    out = ctx.actions.declare_file(ctx.attr.out if ctx.attr.out else (ctx.label.name + ".tar.gz"))

    # STAGE, then tar the stage — do NOT tar the import root directly.
    #
    # The import root is a symlink farm into bazel-out, so the archive has to
    # dereference to capture real .olean bytes rather than dangling build-time
    # paths. Doing that with `tar -czhf <root>` reads THROUGH the links while
    # bazel may still be materialising them, and GNU tar treats that as fatal:
    #
    #   tar: ./Gnomon/Db/EntityType/EntityTypeFieldPredicates.olean:
    #        file changed as we read it
    #
    # GNU tar exits 1 on that warning; BSD tar (macOS) does not — so the bug is
    # invisible on a Mac and breaks every linux/RBE build. Observed on gnomon/sql
    # RBE workers, green on the same commit locally on darwin.
    #
    # `cp -RL` resolves every link once into a private scratch dir; `tar` then
    # reads a tree nothing else is writing, and needs no `-h`. cp does not fail
    # on concurrent mtime churn the way tar does, so the race cannot resurface.
    # `mktemp -d` honours TMPDIR, which bazel points at a writable per-action
    # directory. Both steps are portable across GNU and BSD userland.
    #
    # Determinism: the tarball ships as a release asset that consumers pin by
    # sha256, so the same olean tree must give the same bytes. Three sources of
    # nondeterminism, all removed:
    #   * entry ORDER would otherwise follow readdir — hence the LC_ALL=C-sorted
    #     file list fed via `-T -` with `--no-recursion`;
    #   * entry MTIMES, because `cp` stamps the copies with the current time —
    #     hence the `touch` to a fixed date. `gzip -n` alone does NOT cover this;
    #     it only clears the timestamp in the gzip header, not tar's per-entry
    #     ones, and the archive stayed non-reproducible until this was added;
    #   * the gzip HEADER timestamp — hence `gzip -n`.
    # `-T`/`--no-recursion`, `-n` and `touch -t` are GNU/BSD-portable.
    #
    # Not normalized: uid/gid/uname/gname, which tar takes from the builder.
    # Reproducible for a given builder (so a CI runner rebuilding the same
    # commit gets identical bytes); not across accounts.
    ctx.actions.run_shell(
        outputs = [out],
        inputs = depset(own_files),
        command = """set -eu
stage="$(mktemp -d)"
trap 'rm -rf "$stage"' EXIT
cp -RL "{root}/." "$stage/"
find "$stage" -exec touch -t 200001010000 {{}} +
(cd "$stage" && find . -print | LC_ALL=C sort | tar -cf - --no-recursion -T -) | gzip -n > "{out}"
""".format(out = out.path, root = root),
        mnemonic = "LeanOleanArchive",
        progress_message = "Lean olean archive %s" % ctx.label.name,
    )
    return [DefaultInfo(files = depset([out]))]

lean_olean_archive = rule(
    implementation = _lean_olean_archive_impl,
    attrs = {
        "library": attr.label(
            providers = [LeanInfo],
            mandatory = True,
            doc = "The `lean_library` whose own .olean tree is archived.",
        ),
        "out": attr.string(doc = "Output tarball name (default `<name>.tar.gz`)."),
    },
    doc = "Bundle a lean_library's .olean import-root tree into a deployable tarball.",
)

# =============================================================================
# lean_imported_library: expose an unpacked .olean tarball (e.g. extracted by
# an `http_archive` of a release asset) as LeanInfo, with NO recompile. This is
# the cross-repo consume side of lean_olean_archive. Identical mechanics to
# lean_prebuilt_library; named + documented for the import-from-release case.
# The consumer must pin the SAME lean-toolchain version and `select()` the
# matching-platform archive — Lean rejects a mismatched olean loudly at use.
# =============================================================================

lean_imported_library = rule(
    implementation = _lean_prebuilt_library_impl,
    attrs = {
        "srcs": attr.label_list(
            allow_files = True,
            mandatory = True,
            doc = "All files of the unpacked .olean tree (typically `@<archive_repo>//:all` or a `glob`).",
        ),
        "path_marker": attr.label(
            allow_single_file = True,
            mandatory = True,
            doc = "Anchor file inside the unpacked import root (the archive's `.lean_root`). Its parent dir becomes the LEAN_PATH entry.",
        ),
    },
    doc = "Expose an unpacked .olean release tarball as LeanInfo (no recompile).",
)

# =============================================================================
# lean_axiom_test: gate a theorem's TRANSITIVE axiom dependencies against an
# allowlist.
#
# `#print axioms Foo` prints. It does not gate. A proof that silently acquires
# a new axiom — a `sorry` somewhere in a lemma it depends on, a `native_decide`
# that swaps the kernel for the compiler — keeps printing a line nobody reads,
# and CI stays green. This rule turns that line into a build failure.
#
# The check runs at ELABORATION time, inside the same Lean process that just
# compiled the proof, via `Lean.collectAxioms` — the identical API backing
# `#print axioms`. So it agrees with the hand audit by construction rather than
# by re-implementing it, and it is transitive: an axiom reached through any
# depth of imported lemmas is reported at the theorem.
#
# Two axioms are worth naming because they are what an allowlist is FOR:
#   * `sorryAx`           — an admitted goal. The theorem is not proved.
#   * `Lean.ofReduceBool` — a `native_decide`. The claim rests on the compiler
#                           and the runtime rather than on the kernel.
# Neither is in the default allowlist, so both fail unless asked for by name.
# =============================================================================

# Lean's three standard axioms — classical logic with quotient types, which is
# what ordinary mathematics in Lean 4 assumes. This is the default because it
# is the allowlist essentially every "no `sorry`, no `native_decide`" audit
# actually wants, and because writing it out is how `sorryAx` gets excluded.
DEFAULT_LEAN_AXIOMS = [
    "propext",
    "Classical.choice",
    "Quot.sound",
]

# The generated audit module's name. Fixed, not derived from the target name:
# it is a Lean module identifier, and target names are not (`foo-bar_test` is a
# legal label and an illegal Lean name). Each target compiles in its own work
# dir, so two audits in one package do not collide.
_AUDIT_MODULE = "RulesLeanAxiomAudit"

def _check_lean_name(kind, name):
    """Reject anything that would not survive being pasted into Lean source."""
    if not name:
        fail("lean_axiom_test: empty %s name" % kind)
    for bad in [" ", "\t", "\n", "\"", "`", "\\", "(", ")", "[", "]", ",", "-"]:
        if bad in name:
            fail("lean_axiom_test: %s %r contains %r; expected a plain Lean identifier " %
                 (kind, name, bad) + "such as `Soma.network_confluence`.")
    return name

def _render_audit_module(imports, theorems, allowed, modules = []):
    """The generated Lean file: an assertion command, then one call per theorem."""
    lines = [
        "/-",
        "  GENERATED by rules_lean `lean_axiom_test`. Do not edit.",
        "",
        "  Each `#assert_axioms` below fails elaboration — and therefore the",
        "  build — unless the theorem's transitive axiom dependencies are a",
        "  subset of the allowlist.",
        "-/",
        "import Lean",
    ]
    for mod in imports:
        lines.append("import " + mod)
    lines += [
        "",
        "namespace RulesLeanAxiomAudit",
        "",
        "open Lean Elab Command",
        "",
        "/--",
        "Fail unless every axiom `thm` transitively depends on is in `allowed`.",
        "",
        "`Lean.collectAxioms` is the same API `#print axioms` uses, so the two",
        "agree by construction. Both the theorem and the allowlist are resolved",
        "as real constants, so a typo in either is an error rather than a",
        "silently vacuous check.",
        "-/",
        "elab \"#assert_axioms \" thm:ident \" within \" \"[\" allowed:ident,* \"]\" : command => do",
        "  let thmName ← liftCoreM <| realizeGlobalConstNoOverload thm",
        "  let mut allowedNames : Array Name := #[]",
        "  for i in allowed.getElems do",
        "    allowedNames := allowedNames.push (← liftCoreM <| realizeGlobalConstNoOverload i)",
        "  let axs ← liftCoreM <| Lean.collectAxioms thmName",
        "  let bad := axs.filter fun a => !allowedNames.contains a",
        "  unless bad.isEmpty do",
        "    throwError \"axiom audit FAILED for {thmName}{Format.line",
        "      }  depends on : {axs.toList}{Format.line",
        "      }  allowed    : {allowedNames.toList}{Format.line",
        "      }  DISALLOWED : {bad.toList}\"",
        "",
        "/-- Every axiom reachable from `roots`, each constant visited once. -/",
        "partial def reachableAxioms (env : Environment) (roots : Array Name) : Array Name := Id.run do",
        "  let mut seen : NameSet := {}",
        "  let mut axs : Array Name := #[]",
        "  let mut todo := roots",
        "  while !todo.isEmpty do",
        "    let n := todo.back!",
        "    todo := todo.pop",
        "    if seen.contains n then continue",
        "    seen := seen.insert n",
        "    let some ci := env.find? n | continue",
        "    let mut used := ci.type.getUsedConstants",
        "    match ci with",
        "    | .axiomInfo _ => axs := axs.push n",
        "    | .defnInfo v => used := used ++ v.value.getUsedConstants",
        "    | .thmInfo v => used := used ++ v.value.getUsedConstants",
        "    | .opaqueInfo v => used := used ++ v.value.getUsedConstants",
        "    | .inductInfo v => used := used ++ v.ctors.toArray",
        "    | _ => pure ()",
        "    todo := todo ++ used",
        "  return axs",
        "",
        "/--",
        "Fail unless every declaration of the named modules depends only on axioms",
        "in `allowed`. A module that is not imported, or that declares nothing, is",
        "an error, so the check cannot pass by looking at nothing.",
        "-/",
        "elab \"#assert_module_axioms \" mods:ident,* \" within \" \"[\" allowed:ident,* \"]\" : command => do",
        "  let env ← getEnv",
        "  let mut allowedNames : Array Name := #[]",
        "  for i in allowed.getElems do",
        "    allowedNames := allowedNames.push (← liftCoreM <| realizeGlobalConstNoOverload i)",
        "  let mut decls : Array Name := #[]",
        "  for m in mods.getElems do",
        "    let some idx := env.getModuleIdx? m.getId",
        "      | throwError \"axiom audit: module {m.getId} is not imported, so nothing of it was checked\"",
        "    let names := env.header.moduleData[idx.toNat]!.constNames",
        "    if names.isEmpty then",
        "      throwError \"axiom audit: module {m.getId} declares nothing, so nothing of it was checked\"",
        "    decls := decls ++ names",
        "  -- One walk over everything first: the usual case is that all is well.",
        "  let all := reachableAxioms env decls",
        "  if all.all allowedNames.contains then",
        "    logInfo m!\"axiom audit: {decls.size} declarations checked\"",
        "    return",
        "  -- Something is outside the allowlist. Find which declarations.",
        "  let mut report : String := \"\"",
        "  let mut failed : Nat := 0",
        "  for d in decls do",
        "    let bad := (reachableAxioms env #[d]).filter fun a => !allowedNames.contains a",
        "    if bad.isEmpty || d.isInternalDetail then continue",
        "    failed := failed + 1",
        "    if failed <= 20 then",
        "      report := report ++ s!\"\\n  {d} depends on {bad.toList}\"",
        "  let disallowed := all.filter fun a => !allowedNames.contains a",
        "  throwError \"axiom audit FAILED: {failed} of {decls.size} declarations depend on axioms outside the allowlist{Format.line",
        "    }  allowed    : {allowedNames.toList}{Format.line",
        "    }  DISALLOWED : {disallowed.toList}{report}\"",
        "",
        "end RulesLeanAxiomAudit",
        "",
    ]
    allow_clause = "[" + ", ".join(allowed) + "]"
    for thm in theorems:
        lines.append("#assert_axioms {thm} within {allowed}".format(
            thm = thm,
            allowed = allow_clause,
        ))
    if modules:
        lines.append("#assert_module_axioms {mods} within {allowed}".format(
            mods = ", ".join(modules),
            allowed = allow_clause,
        ))
    return "\n".join(lines) + "\n"

def _lean_axiom_test_impl(ctx):
    tc = ctx.toolchains["@rules_lean//lean:toolchain_type"].leantc
    name = ctx.label.name
    manifest = ctx.actions.declare_file(name + ".topo_manifest")

    if not ctx.attr.theorems and not ctx.attr.modules:
        fail("lean_axiom_test: `theorems` and `modules` are both empty — the target " +
             "would assert nothing and pass. Name the theorems or the modules to audit.")
    modules = [_check_lean_name("module", m) for m in ctx.attr.modules]

    theorems = [_check_lean_name("theorem", t) for t in ctx.attr.theorems]
    allowed = [_check_lean_name("axiom", a) for a in ctx.attr.allowed_axioms]

    rel_paths = []
    consumer_tops = {}
    src_modules = []
    for src in ctx.files.srcs:
        rel = _module_path(src.short_path, src.owner.package)
        if not rel.endswith(".lean"):
            fail("lean_axiom_test srcs must be .lean files; got %s" % rel)
        rel_paths.append((src, rel))
        consumer_tops[rel.split("/")[0]] = True
        src_modules.append(rel[:-len(".lean")].replace("/", "."))

    # What the generated module imports. Explicit `imports` wins; otherwise
    # every src, which is redundant but never wrong (importing a module its own
    # root already pulls in costs nothing) and keeps the common single-library
    # case free of boilerplate.
    imports = ctx.attr.imports if ctx.attr.imports else src_modules
    imports = imports + [m for m in ctx.attr.modules if m not in imports]
    imports = [_check_lean_name("import", m) for m in imports]
    if not imports:
        fail("lean_axiom_test: no `srcs` and no `imports` — nothing would be in " +
             "scope for the audit. With `deps` only, name the modules to import.")

    consumer_tops[_AUDIT_MODULE] = True

    audit_src = ctx.actions.declare_file("{}.axiom_audit/{}.lean".format(name, _AUDIT_MODULE))
    ctx.actions.write(
        output = audit_src,
        content = _render_audit_module(imports, theorems, allowed, modules),
    )

    dep_markers, dep_files = _collect_dep_lean_info(ctx.attr.deps)
    dep_marker_dirs = [m.path[:m.path.rfind("/")] for m in dep_markers.to_list()]

    marker = ctx.actions.declare_file(name + ".axioms_ok")
    lines = [
        "lean\t" + tc.lean.path,
        "work\t" + manifest.path + ".work",
        "marker\t" + marker.path,
    ]
    for src, rel in rel_paths:
        lines.append("stage\t" + src.path + "\t" + rel)
        lines.append("module\t" + rel)

    # The generated module is staged at a FIXED rel path, not one derived from
    # `_module_path`: it is a build output under `<name>.axiom_audit/`, and that
    # directory name is a target name, which need not be a legal Lean module
    # component.
    lines.append("stage\t" + audit_src.path + "\t" + _AUDIT_MODULE + ".lean")
    lines.append("module\t" + _AUDIT_MODULE + ".lean")
    lines.append(_forbid_sorry_line(ctx))
    jobs = _compile_jobs(ctx, len(rel_paths) + 1)
    lines.append(_jobs_line(jobs))
    lines += _dep_manifest_lines(dep_files, dep_marker_dirs, consumer_tops)

    ctx.actions.write(output = manifest, content = "\n".join(lines) + "\n")
    ctx.actions.run(
        executable = tc.lean,
        arguments = ["--run", ctx.attr._driver[LeanToolsInfo].driver.path, manifest.path],
        env = {"LEAN_PATH": ctx.attr._driver[LeanToolsInfo].lean_path},
        outputs = [marker],
        inputs = depset(
            direct = (
                _tools(ctx) + [manifest, tc.lean, audit_src] +
                [s for (s, _) in rel_paths]
            ),
            transitive = [tc.runtime, dep_files],
        ),
        mnemonic = "LeanAxiomTest",
        resource_set = _resource_set(jobs),
        progress_message = "Lean axiom audit %s" % name,
    )

    runner = ctx.actions.declare_file(name + ".sh")
    ctx.actions.write(output = runner, is_executable = True, content = "#!/bin/sh\nexit 0\n")
    return [DefaultInfo(
        executable = runner,
        runfiles = ctx.runfiles(files = [marker]),
    )]

lean_axiom_test = rule(
    implementation = _lean_axiom_test_impl,
    test = True,
    attrs = {
        "srcs": attr.label_list(
            allow_files = [".lean"],
            doc = "Lean sources to compile before auditing. Compiled in " +
                  "import-topological order, so list order is irrelevant (a `glob()` " +
                  "is fine). May be empty when the theorems come from `deps`.",
        ),
        "deps": attr.label_list(
            providers = [LeanInfo],
            doc = "Compiled Lean libraries holding the theorems (e.g. a `lean_library`). " +
                  "Name the modules to import via `imports`.",
        ),
        "imports": attr.string_list(
            doc = "Lean modules the generated audit imports (e.g. `[\"Soma\"]`). " +
                  "Defaults to every module in `srcs`, which is what a single-library " +
                  "audit wants; required when the theorems come only from `deps`.",
        ),
        "theorems": attr.string_list(
            doc = "Fully-qualified theorem names to audit (e.g. " +
                  "`[\"Soma.network_confluence\"]`). Each is resolved as a real " +
                  "constant, so a typo fails rather than passing vacuously. Leaving " +
                  "both this and `modules` empty is an error for the same reason.",
        ),
        "modules": attr.string_list(
            doc = "Modules to audit whole (e.g. `[\"Soma.Network\"]`): every " +
                  "declaration in them, so a theorem added later is covered without " +
                  "being named here. A module that is not found, or that declares " +
                  "nothing, fails the test. A failure names the declarations at fault.",
        ),
        "allowed_axioms": attr.string_list(
            default = DEFAULT_LEAN_AXIOMS,
            doc = "The allowlist. A theorem depending on anything outside it fails the " +
                  "build, naming the theorem and the offending axioms.\n\n" +
                  "Defaults to Lean's three standard axioms — `propext`, " +
                  "`Classical.choice`, `Quot.sound` — which is classical logic with " +
                  "quotient types. What that default EXCLUDES is the point: `sorryAx` " +
                  "(an admitted goal) and `Lean.ofReduceBool` (a `native_decide`, which " +
                  "trusts the compiler rather than the kernel).\n\n" +
                  "Tighten it when a theorem is meant to be constructive: a proof that " +
                  "needs only `[propext, Quot.sound]` today and silently acquires " +
                  "`Classical.choice` tomorrow is a real change, and this is what " +
                  "reports it. An empty list allows NOTHING.",
        ),
        "forbid_sorry": _FORBID_SORRY_ATTR,
        "_compile_jobs": _COMPILE_JOBS_ATTR,
        "_driver": _DRIVER_ATTR,
    },
    toolchains = ["@rules_lean//lean:toolchain_type"],
    doc = "Fail the build unless the transitive axiom dependencies of every named " +
          "theorem, and of every declaration in the named modules, are inside " +
          "`allowed_axioms`.",
)

def _lean_reject_test_impl(ctx):
    tc = ctx.toolchains["@rules_lean//lean:toolchain_type"].leantc
    name = ctx.label.name
    src = ctx.file.src
    rel = _module_path(src.short_path, src.owner.package)

    if not ctx.attr.expected_errors:
        fail("lean_reject_test: `expected_errors` is empty. Without the message to " +
             "expect, a file refused for any other reason (a typo, a missing import) " +
             "would pass. Give the text Lean should print.")
    for text in ctx.attr.expected_errors:
        if not text or "\t" in text or "\n" in text:
            fail("lean_reject_test: an expected error must be one line of text without tabs; got %r" % text)

    dep_markers, dep_files = _collect_dep_lean_info(ctx.attr.deps)
    dep_marker_dirs = [m.path[:m.path.rfind("/")] for m in dep_markers.to_list()]

    manifest = ctx.actions.declare_file(name + ".topo_manifest")
    marker = ctx.actions.declare_file(name + ".refused_ok")
    lines = [
        "lean\t" + tc.lean.path,
        "work\t" + manifest.path + ".work",
        "marker\t" + marker.path,
        "stage\t" + src.path + "\t" + rel,
        "module\t" + rel,
        "expect_failure\t" + rel,
    ]
    lines += ["expect_error\t" + text for text in ctx.attr.expected_errors]
    lines += ["lean_arg\t-D" + option for option in ctx.attr.lean_options]
    lines += _dep_manifest_lines(dep_files, dep_marker_dirs, {rel.split("/")[0]: True})

    ctx.actions.write(output = manifest, content = "\n".join(lines) + "\n")
    ctx.actions.run(
        executable = tc.lean,
        arguments = ["--run", ctx.attr._driver[LeanToolsInfo].driver.path, manifest.path],
        env = {"LEAN_PATH": ctx.attr._driver[LeanToolsInfo].lean_path},
        outputs = [marker],
        inputs = depset(
            direct = _tools(ctx) + [manifest, tc.lean, src],
            transitive = [tc.runtime, dep_files],
        ),
        mnemonic = "LeanRejectTest",
        progress_message = "Lean must refuse %s" % name,
    )

    runner = ctx.actions.declare_file(name + ".sh")
    ctx.actions.write(output = runner, is_executable = True, content = "#!/bin/sh\nexit 0\n")
    return [DefaultInfo(
        executable = runner,
        runfiles = ctx.runfiles(files = [marker]),
    )]

lean_reject_test = rule(
    implementation = _lean_reject_test_impl,
    test = True,
    attrs = {
        "src": attr.label(
            allow_single_file = [".lean"],
            mandatory = True,
            doc = "The Lean source that must be refused.",
        ),
        "deps": attr.label_list(
            providers = [LeanInfo],
            doc = "Compiled Lean libraries the source imports. They are built once and " +
                  "shared, so many small variants of one large model each cost only " +
                  "their own lines.",
        ),
        "expected_errors": attr.string_list(
            mandatory = True,
            doc = "Text that Lean's output must contain, every entry of it (e.g. " +
                  "`[\"type mismatch\"]`). It is what tells the refusal you meant from " +
                  "any other: a file that fails for another reason does not pass. An " +
                  "empty list is an error.",
        ),
        "lean_options": attr.string_list(
            default = [],
            doc = "Options as `name=value`, passed to `lean` as `-Dname=value`.",
        ),
        "_driver": _DRIVER_ATTR,
    },
    toolchains = ["@rules_lean//lean:toolchain_type"],
    doc = "Pass only if Lean refuses `src` with the expected message. The test fails " +
          "if the file compiles, if Lean prints other errors but not the expected " +
          "ones, if an import cannot be loaded, or if Lean crashes. Use it to show " +
          "that a model rules out what it should: each wrong variant is its own " +
          "cached action.",
)
