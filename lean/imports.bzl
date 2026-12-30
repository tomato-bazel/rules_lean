"""Reads the imports of Lean sources, so `lean_library` can compile file by file.

Bazel fixes a target's actions before it reads any source, so a rule cannot
find out by itself which file imports which. This extension reads the headers
ahead of time and writes the answer as a table that `lean_library` takes in
`module_imports`:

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

The table is read again whenever a `.lean` file under one of the packages
changes, appears or goes away. Reading the headers again is quick, and when
the imports did not change, neither does the table, so nothing is rebuilt
because of it.
"""

def _strip_comments(text):
    """Remove `--` and `/- -/` comments (nested ones too) from a header."""
    out = []
    depth = 0
    for line in text.split("\n"):
        kept = ""
        rest = line

        # Each pass consumes one comment marker; a line has fewer markers than
        # characters.
        for _ in range(len(line) + 1):
            if not rest:
                break
            if depth > 0:
                close = rest.find("-/")
                opened = rest.find("/-")
                if opened >= 0 and (close < 0 or opened < close):
                    depth += 1
                    rest = rest[opened + 2:]
                elif close >= 0:
                    depth -= 1
                    rest = rest[close + 2:]
                else:
                    rest = ""
                continue
            opened = rest.find("/-")
            dashes = rest.find("--")
            if dashes >= 0 and (opened < 0 or dashes < opened):
                kept += rest[:dashes]
                rest = ""
            elif opened >= 0:
                kept += rest[:opened] + " "
                depth = 1
                rest = rest[opened + 2:]
            else:
                kept += rest
                rest = ""
        out.append(kept)
    return "\n".join(out)

def parse_imports(text):
    """The module names a Lean source imports, read from its header.

    The header is an optional `module`, an optional `prelude`, then imports:
    `import X`, `public import X`, `meta import X`, `import all X` and their
    combinations. It ends at the first word that is none of these, so an
    `import` further down, in a string or a doc comment, is not taken for one.

    Args:
      text: the contents of a `.lean` file.

    Returns:
      The imported module names, in the order written.
    """
    words = [
        w
        for w in _strip_comments(text).replace("\t", " ").replace("\r", " ").replace("\n", " ").split(" ")
        if w
    ]
    imports = []
    expecting_name = False
    for word in words:
        if expecting_name:
            if word == "all":
                continue
            imports.append(word)
            expecting_name = False
        elif word == "import":
            expecting_name = True
        elif word in ("module", "prelude", "public", "meta", "private"):
            continue
        else:
            break
    return imports

def starts_with_module(text):
    """Whether a Lean source uses the module system, that is, begins with `module`.

    Args:
      text: the contents of a `.lean` file.

    Returns:
      True if the first word outside comments is `module`.
    """
    words = [
        w
        for w in _strip_comments(text[:4000]).replace("\t", " ").replace("\r", " ").replace("\n", " ").split(" ")
        if w
    ]
    return bool(words) and words[0] == "module"

def _walk_lean_files(root):
    """All `.lean` files under `root`, as paths relative to it, without `.lake`."""
    found = []
    todo = [(root, "")]

    # Starlark has no `while`: each pass lists one directory.
    for _ in range(100000):
        if not todo:
            break
        directory, prefix = todo.pop()
        for entry in directory.readdir():
            name = entry.basename
            if name.startswith("."):
                continue
            if entry.is_dir:
                # A directory with its own BUILD file is another package.
                if entry.get_child("BUILD.bazel").exists or entry.get_child("BUILD").exists:
                    continue
                todo.append((entry, prefix + name + "/"))
            elif name.endswith(".lean"):
                found.append(prefix + name)
    return sorted(found)

def _lean_import_table_impl(rctx):
    tables = {}
    for build_file in rctx.attr.packages:
        root = rctx.path(build_file).dirname
        if hasattr(rctx, "watch_tree"):
            rctx.watch_tree(root)
        files = _walk_lean_files(root)
        by_module = {f[:-len(".lean")].replace("/", "."): f for f in files}
        table = {}
        for f in files:
            imported = []
            for module in parse_imports(rctx.read(root.get_child(*f.split("/")))):
                if module in by_module and by_module[module] != f and by_module[module] not in imported:
                    imported.append(by_module[module])
            table[f] = sorted(imported)
        tables[build_file.package] = table

    lines = [
        '"""Generated by rules_lean from the headers of the Lean sources. Do not edit."""',
        "",
        "# package -> source -> the sources of that package it imports",
        "MODULE_IMPORTS = {",
    ]
    for package in sorted(tables.keys()):
        lines.append("    {}: {{".format(repr(package)))
        for f in sorted(tables[package].keys()):
            lines.append("        {}: {},".format(repr(f), repr(tables[package][f])))
        lines.append("    },")
    lines.append("}")
    rctx.file("imports.bzl", "\n".join(lines) + "\n")
    rctx.file("BUILD.bazel", 'exports_files(["imports.bzl"])\n')

lean_import_table = repository_rule(
    implementation = _lean_import_table_impl,
    attrs = {
        "packages": attr.label_list(
            mandatory = True,
            doc = "The BUILD file of each package whose Lean sources to read.",
        ),
    },
    doc = "Writes `imports.bzl` with `MODULE_IMPORTS`: for each package, which of its " +
          "Lean sources each source imports. Pass `MODULE_IMPORTS[package_name()]` to " +
          "`lean_library(module_imports = ...)`.",
)

def _lean_imports_impl(mctx):
    for mod in mctx.modules:
        for tag in mod.tags.table:
            lean_import_table(name = tag.name, packages = tag.packages)

lean_imports = module_extension(
    implementation = _lean_imports_impl,
    tag_classes = {"table": tag_class(attrs = {
        "name": attr.string(mandatory = True, doc = "Name of the repository to create."),
        "packages": attr.label_list(
            mandatory = True,
            doc = "The BUILD file of each package whose Lean sources to read, such as `//proofs:BUILD.bazel`.",
        ),
    })},
    doc = "Reads the imports of Lean sources into a table for `lean_library(module_imports = ...)`.",
)
