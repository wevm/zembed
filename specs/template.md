# NNN. The design decision

Status: Shipped, experimental or superseded. Link the replacement for a superseded design.

State the problem in one sentence. Define the first unfamiliar term. Link prerequisites only
where the explanation needs them.

## Example: a small input exposes the decision

Follow one input through the engine. Show a value or state that a plausible alternative changes.
Label illustrative values. Link an executable case and state the expected result.

## The mechanism preserves a specific property

Give the claim a stable name. State its conditions, limit and failure behavior. Link the source
file and name the symbol that implements it. Cite an existing packet law by ID where one applies.

## The choice trades one cost for another

Compare the strongest alternative. Distinguish a rejected experiment from an idea nobody tried.
State what grows with the input and when the decision deserves another look.

## Evidence and limits

Link the smallest check that could contradict each claim. Name the mistake it catches.
Leave out unrelated checks. State which parts still lack evidence.

| Claim | Evidence | Scope |
| --- | --- | --- |
| Behavior | Case, command and expected result | Inputs, oracle and exclusions |
| Invariant | Theorem or model, configuration and lab | Assumptions, bounds and link to Zig |
| Cost | Derivation or benchmark with a matched control | Units, workload, revision, machine and rounds |

Give the commit and seed for a simulation. Report which events it reached. Separate an
unbounded proof about a model from a bounded comparison with code. A benchmark measures a
workload. A budget sets a limit.
