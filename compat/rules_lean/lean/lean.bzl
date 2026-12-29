"""Forwards to tbzl_rules_lean, the new name of these rules."""

load(
    "@tbzl_rules_lean//lean:lean.bzl",
    _LeanInfo = "LeanInfo",
    _LeanToolchainInfo = "LeanToolchainInfo",
    _lean_axiom_test = "lean_axiom_test",
    _lean_binary = "lean_binary",
    _lean_emit = "lean_emit",
    _lean_imported_library = "lean_imported_library",
    _lean_library = "lean_library",
    _lean_main_test = "lean_main_test",
    _lean_olean_archive = "lean_olean_archive",
    _lean_prebuilt_library = "lean_prebuilt_library",
    _lean_regen_test = "lean_regen_test",
    _lean_test = "lean_test",
    _lean_toolchain = "lean_toolchain",
)

LeanInfo = _LeanInfo
LeanToolchainInfo = _LeanToolchainInfo
lean_axiom_test = _lean_axiom_test
lean_binary = _lean_binary
lean_emit = _lean_emit
lean_imported_library = _lean_imported_library
lean_library = _lean_library
lean_main_test = _lean_main_test
lean_olean_archive = _lean_olean_archive
lean_prebuilt_library = _lean_prebuilt_library
lean_regen_test = _lean_regen_test
lean_test = _lean_test
lean_toolchain = _lean_toolchain
