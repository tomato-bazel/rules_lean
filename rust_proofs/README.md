# Lean proofs about Rust

Tools for proving things about Rust code as it is. [Charon](https://github.com/AeneasVerif/charon)
and [Aeneas](https://github.com/AeneasVerif/aeneas) read Rust functions into Lean, and you
prove theorems about what they read. If the Rust changes in a way that matters, the proof fails.

Aeneas, Charon, Lean and the Rust compiler have to match exactly. `versions.sh` pins one
Aeneas release, which brings the rest.

This is a set of scripts, not Bazel rules. It runs on Linux x86-64 only.

## Use it

In a GitHub workflow, pinned to a commit of this repository:

```yaml
- uses: tomato-bazel/rules_lean/rust_proofs@<commit>
  with:
    tools: ${{ runner.temp }}/tools
- run: my-proof/check.sh "$RUNNER_TEMP/tools"
```

On your own machine, `rust_proofs/install.sh TOOLS` does the same once.

Your `check.sh` starts with `. "$1/rust_proofs.sh"`, which gives it these functions:

| Function | What it does |
| --- | --- |
| `rust_to_lean DIR [--split] [CHARON_ARG...]` | Reads the crate in `DIR` into Lean. `--split` leaves room for your own definitions of library items that Aeneas does not know. |
| `lean_modules DIR MODULE...` | Compiles Lean modules in that order, with the Aeneas library. |
| `only_standard_axioms DIR MODULE THEOREM...` | Fails if a theorem rests on anything but Lean's three standard axioms, such as a `sorry`. |
| `broken_copy FILE SED COPY` | Makes a copy with a mistake in it. |
| `rejected NAME LOG COMMAND...` | Fails unless the command returns 1, which is how a check says that the proof failed. |

[`example/`](example) is a complete small one. Copy it to start.

## What Aeneas can read

Safe Rust without async, floating point or `dyn`. One function it cannot read can stop a
whole crate, so name the ones you want: `rust_to_lean DIR --start-from crate::module::function`.

## Updates

A weekly workflow finds the newest Aeneas release, installs it, checks the example and opens
a pull request. To do it by hand, run `update.sh`. Projects that use these tools move when
they change the commit they pin, and their own proofs decide whether they can.
