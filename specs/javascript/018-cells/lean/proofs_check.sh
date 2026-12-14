#!/bin/sh
# The check a planted bug in a Lean model must fail: Lean checks the file, and any
# error or `sorry` it prints fails the check. tools/mutate.zig sets ZEMBED_MUTANT to the patched copy.
# Thin wrapper (AGENTS.md): no logic of its own. Args: <lean> [model].
set -eu
out=$("$1" "${ZEMBED_MUTANT:-${2:-specs/javascript/018-cells/lean/Fuel.lean}}" 2>&1) || exit 1
[ -z "$out" ]
