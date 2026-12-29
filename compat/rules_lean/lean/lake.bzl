"""Forwards to tbzl_rules_lean, the new name of these rules."""

load(
    "@tbzl_rules_lean//lean:lake.bzl",
    _lake = "lake",
    _lake_workspace = "lake_workspace",
    _lean_dist = "lean_dist",
)

lake = _lake
lake_workspace = _lake_workspace
lean_dist = _lean_dist
