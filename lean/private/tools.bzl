"""Compiles the two Lean programs every compile action runs, once per toolchain.

`lean --run topo_compile.lean` elaborates the driver from source each time,
which takes about a second, and the sorry check another. Compiled to `.olean`
once, an action only loads them: it runs a one-line file that imports the
compiled module, with the directory that holds it on `LEAN_PATH`.
"""

LeanToolsInfo = provider(
    doc = "The compiled driver and sorry check.",
    fields = {
        "driver": "File: run with `lean --run` to start the driver.",
        "sorry_check": "File: run with `lean --run` to start the sorry check.",
        "files": "list of File: everything an action that runs them needs.",
        "lean_path": "string: the directory to put on LEAN_PATH when running either.",
    },
)

# (module name, source attribute). The names are long so that no user module
# is likely to share them; they are never on the LEAN_PATH of user code.
_PROGRAMS = [
    ("RulesLeanDriver", "driver_src"),
    ("RulesLeanSorryCheck", "sorry_check_src"),
]

def _lean_compiled_tools_impl(ctx):
    tc = ctx.toolchains["@rules_lean//lean:toolchain_type"].leantc
    root = ctx.label.name
    files = []
    starters = {}
    for module, attr_name in _PROGRAMS:
        src = getattr(ctx.file, attr_name)
        olean = ctx.actions.declare_file("{}/{}.olean".format(root, module))

        # The driver, run from source this once, compiles each program. It
        # copies the source into a scratch directory under the module's name
        # first: `lean -o` on the source itself refuses a sandbox's symlinks.
        manifest = ctx.actions.declare_file("{}/{}.topo_manifest".format(root, module))
        ctx.actions.write(manifest, "\n".join([
            "lean\t" + tc.lean.path,
            "work\t" + manifest.path + ".work",
            "stage\t{}\t{}.lean".format(src.path, module),
            "module\t{}.lean".format(module),
            "output\t{}.lean\t{}".format(module, olean.path),
            "forbid_sorry\t0",
            "",
        ]))
        ctx.actions.run(
            executable = tc.lean,
            arguments = ["--run", ctx.file.driver_src.path, manifest.path],
            inputs = depset([src, ctx.file.driver_src, manifest, tc.lean], transitive = [tc.runtime]),
            outputs = [olean],
            mnemonic = "LeanTool",
            progress_message = "Compiling rules_lean's %s" % src.basename,
        )
        starter = ctx.actions.declare_file("{}/run_{}.lean".format(root, module))
        ctx.actions.write(starter, "import {}\n".format(module))
        starters[attr_name] = starter
        files += [olean, starter]

    return [
        DefaultInfo(files = depset(files)),
        LeanToolsInfo(
            driver = starters["driver_src"],
            sorry_check = starters["sorry_check_src"],
            files = files,
            lean_path = starters["driver_src"].dirname,
        ),
    ]

lean_compiled_tools = rule(
    implementation = _lean_compiled_tools_impl,
    attrs = {
        "driver_src": attr.label(allow_single_file = [".lean"], mandatory = True),
        "sorry_check_src": attr.label(allow_single_file = [".lean"], mandatory = True),
    },
    toolchains = ["@rules_lean//lean:toolchain_type"],
    doc = "Compiles the driver and the sorry check with the Lean toolchain in use.",
)
