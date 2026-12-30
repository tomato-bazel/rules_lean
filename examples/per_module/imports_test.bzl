"""Tests for the header reader behind `lean_imports`."""

load("@bazel_skylib//lib:unittest.bzl", "asserts", "unittest")
load("//lean:imports.bzl", "parse_imports")

def _reads_headers_impl(ctx):
    env = unittest.begin(ctx)
    asserts.equals(env, ["A.B", "C"], parse_imports("import A.B\nimport C\n\ndef x := 1\n"))
    asserts.equals(
        env,
        ["A", "B", "C", "D"],
        parse_imports("module\n\npublic import A\nmeta import B\nimport all C\npublic meta import D\n"),
    )
    asserts.equals(env, ["Init.Core"], parse_imports("prelude\nimport Init.Core\n"))

    # Comments: before the header, between imports, nested, and after it.
    asserts.equals(
        env,
        ["A", "B"],
        parse_imports("/- import X /- import Y -/ import Z -/\n-- import W\nimport A -- import V\nimport B\n/-- import U -/\ndef x := 1\n"),
    )

    # An `import` after the header is text, not an import.
    asserts.equals(env, ["A"], parse_imports("import A\ndef s := \"\nimport B\n\"\n"))
    asserts.equals(env, [], parse_imports("def x := 1\nimport A\n"))
    asserts.equals(env, [], parse_imports(""))
    return unittest.end(env)

_reads_headers_test = unittest.make(_reads_headers_impl)

def imports_test_suite(name):
    """Declares the tests of the header reader.

    Args:
      name: name of the test suite.
    """
    unittest.suite(name, _reads_headers_test)
