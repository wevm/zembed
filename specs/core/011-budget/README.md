# 011. One budget

**A run and every run it starts, JavaScript, shell or Python, spend one grant of fuel and memory, and each nested run sits one level below its caller.**

The [execution chapter](../001-execution/README.md#nested-javascript) shares one budget
between a cell and its child cells. This chapter extends that rule to the shell and Python
runs a cell starts through `tools.sh.exec` and `tools.py.exec`, to a handler's scripts, and
to the runs a script starts itself: `python -c` in the shell and a nested Python interpreter.

## Motivation

Code Mode lets a guest call the shell and Python. Before this chapter, each nested script
started on its view's whole grant. A cell granted 2,000,000 fuel ran 8 shell loops and 8
Python loops of about 1,200,000 fuel each, about 19,000,000 in total, and a script's level
did not count toward the bound of 16. A pipeline, a background job and a `python -c` inside
a shell each copied the shell's fuel too.

## Design

### A loan per nested run

```text
 cell (fuel F, heap H)
   tools.sh.exec ----> loan: fuel min(grant, F/2), heap within every ceiling
                         shell: jobs and pipelines spend one counter
                           python -c --> loan: half the shell's fuel, at most
                                         half its memory, from its own budget
                       <---- repay: unspent fuel and all the heap
   tools.py.exec ----> loan from what the cell holds now
                         nested interpreter: pays the parent for every unit
```

A nested run borrows as a child cell does. It takes at most half the fuel its caller holds,
capped by its view's grant, and heap within every enclosing ceiling. It needs at least 2 MiB.
When it ends, it repays its unspent fuel and all its heap, so siblings and later runs share
what remains. A run that fails or stops keeps what it spent.

The lender is the waiting cell, its tree if it shares one, or the tree of the cell that waits
on a handler. An owner's own `sh.exec` and `py.exec` have no caller and spend the view's
grant, as before.

A script that `exec` runs keeps its interpreter at a tool call. It holds its loan until it
ends, and leaves up to 8 MiB of the heap it could borrow, at most half, for the cell and the
handler. A cell's next script starts once the waiting one ends, so it borrows from the whole
of what remains. A manual cell's script runs in passes that repeat from its start instead. A
pass that stops at a wait repays all its fuel, and only the pass that ends keeps what it spent.

A shell's processes spend one counter, which its subshells, pipelines, background jobs and
command substitutions share. A `python -c` in the shell borrows half that counter and takes
its heap from the shell's own memory, at most half of it. A nested Python interpreter already
paid its parent for every unit it spent ([PY-000](../../python/000-overview/README.md)).

### Levels

Each nested run sits one level below its caller: a child cell, a handler, a script, a
`python -c` and a nested interpreter alike. A script's call to a handler sits two levels below
the cell. No run sits more than 16 levels below its root, `max_depth` in the contract. A run
that would sit at 17 is refused before it starts.

### Limits

A nested script past any bound rejects its caller's call with `Limit`: fuel, memory, a pipe's
share, a level, a call past 256, or a reply past the tree's 64 MiB of exchanged JSON. The reply
counts whether the machine runs the script or the calling cell enters it. The caller
continues, since it kept half its fuel. The same
script on an owner's view fails with `limit`, as before. A close, a revocation or a
cancellation stops a nested script between slices of about 4 ms, as it stops a cell. A script
entered in its calling cell holds the runtime lock during its pass, so it steps aside for a
waiting close or revocation before it checks.

## Laws and invariants

B1 and B2 constrain a call tree of any mix of JavaScript, shell and Python. They assume runs
that end and make no progress guarantee.

- **B1. A call tree spends at most its root's fuel.** Inv `Bounded`. Mutation `spec:reset`, `spec:overspend`, `code:loan_unpaid`, `code:repay_spent`, `code:python_c_free`, `code:fork_copy`. Test `sim:budget`, `blood:cell/budget_tests#the design keeps B1 and B2, and the trees follow it for cells and scripts: budget.cfg`, `blood:sdk/scripts_tests#a script pays for each command that runs apart`.
- **B2. No run sits more than 16 levels below its root.** Inv `Shallow`. Mutation `spec:hop`, `code:script_hop`. Test `sim:budget`, `blood:sdk/scripts_tests#a script at the deepest level cannot start another`.

## Alternatives

A fixed share per script, such as a tenth of the grant, lost because it bounds the count of
scripts, not their total. A charge after the script ends, with no loan, lost because a
script could overrun its caller before the charge lands. Charging the shell for a `python -c`
by a fixed cost lost to the interpreter's own count, which follows the work it did.

## Verification

[Budget.tla](tla/Budget.tla) models a tree of runs that lend half their fuel, spend it and
repay what is left, with each run one level below its caller.

| Config | Bounds | Result |
| --- | --- | --- |
| `budget` | 8 fuel, 4 runs, 2 levels | model-checked |
| `budget-deep` | 16 fuel, 5 runs, 3 levels | model-checked |

A child paid from nothing, a repay of the whole loan and an uncounted level violate their
laws. Two witnesses reach a run at the deepest level and a spent grant.

[`tests/sim/budget.zig`](../../../tests/sim/budget.zig) drives the Zig SDK through fans of
shell and Python loops in turn, as siblings and in child cells, chains of 12 to 16 cells, and
manual shells that run `python -c` and background jobs. It measures each loop's cost alone on
the host first. The loops that ended must cost less than the root's fuel together. Each code
mutation fails the simulation, which `zig build mutants -Dpackets=budget` requires.

```sh
# Model-check the packet, check traceability and run the simulation.
zig build spec trace -Dpackets=budget -Dtla2tools="$TLA2TOOLS_JAR"
zig build sim-budget
zig build mutants -Dpackets=budget
```

## References

- [Execution](../001-execution/README.md#nested-javascript), the child cell's loan
- [Cells](../../javascript/018-cells/README.md), the tree a cell shares with its children
