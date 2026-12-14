# 007. Frozen fork reviews

**A fork proposes private file changes that the parent can publish exactly as reviewed.**

## Motivation

The branch can change after review. The parent can restore old bytes under a new revision.
The parent can also lose access to a path. Publication must distinguish these events without
granting the branch authority to change the parent.

## Design

Fork the published private tree at one parent revision. Bind the base to the parent identity.
Keep branch writes private. A diff records the base revision and owns the before and after
bytes for each changed path. A later diff creates another record.

Compare the ordered files against the checkpoint. An absent after value records deletion.
The checkpoint retains empty directories. The review contains no descriptor or cursor.
Refuse a nonempty publication with `unsupported` while the parent holds any handle.
Carry the descriptor counter and borrowed names across a staged swap.

```text
Parent at base  ------> current parent ----> revision and rights gate
     |                                                |
     +--> branch -----> frozen review ----------------+--> publish
             |
             +--------> later edits (outside the review)
```

The owner checks the parent identity and validates the record. For that parent, compare the
base revision with the current revision before returning a permission failure. Check current
read and write access for every changed path. Neither refusal changes the parent.

On success, stage the recorded changes and publish the whole tree once. A nonempty change
advances the revision once. An empty change leaves it alone. Never wrap a revision or publish
a partial record when a limit stops the operation.

### Stored publication

The [store](../005-store/README.md) binds a review to the machine incarnation across owner changes.
Revalidate current rights before any receipt lookup. Hash the incarnation, operation and frozen
record with length prefixes. A matching retry returns the saved answer before the revision gate.

Stage immutable blocks in batches of 256. Compare the predecessor token and authenticated head
inside the final transaction. Install the catalog root, revision and optional receipt together.
Only acceptance reopens the owner. A failed proposal requires a fresh claim.

The catalog retains empty directories in a `DIR2` prefix. Readers also accept `DIR1` catalogs.
Restore counts file names separately from revisions. One publication can add many names.
The fork model checks the decision gate. SQLite process cuts and browser aborts exercise the store boundary.

## Laws and invariants

jxom approved R1–R3 on 14 December 2026. R names review safety laws for one valid nonempty record.
The model assumes one owner, enough space and a parent revision that can advance.

- **R1. Stale reviews conflict even after a return to the base bytes.** Inv `Fresh`. Mutation `spec:aba`, `code:aba`. Test `example:forks`.
- **R2. A current review without permission fails with denial.** Inv `Rights`. Mutation `spec:rights`, `code:rights`. Test `example:forks`.
- **R3. A current permitted review publishes its frozen value.** Inv `Frozen`. Mutation `spec:live`, `code:reject_review`. Test `example:forks`.

## Alternatives

Comparing only bytes accepts a parent that changed from A to B and back to A. A revision
rejects that history at the cost of rejecting unrelated writes too. A live branch lookup
saves a copy but can substitute unreviewed data.

## Verification

[Forks.tla](tla/Forks.tla) interleaves one freeze, one later branch edit, up to two parent
writes, one revocation and one apply. Witnesses require publication of X despite Y, denial
and a stale conflict after both parent writes and revocation.

The [lab](../../../tests/labs/forks_lab.zig) calls the real decision function on every apply
edge. It supplies abstract bytes and rights. The model mutation substitutes live bytes.
The Zig mutation refuses a valid review. The [SDK test](../../../tests/sdk/examples/forks.zig)
checks the actual review bytes.

The model excludes multiple records, identity checks, decoding, allocation failures and
concurrent owners. It makes no progress claim.

[Lean](lean/Forks.lean) proves the abstract gate for arbitrary byte lists, grant lists and
parent write counts. It assumes revisions never wrap. It does not prove the Zig codec.

```sh
# Run the model, the decision lab and the law checks, then the SDK mutants.
zig build spec lab mutate trace -Dpackets=forks -Dtla2tools="$JAR"
zig build mutants -Dpackets=forks
zig build proofs -Dlean="$LEAN"
```

## References

- [Publication and handoff](../004-handoff/README.md) defines the private tree boundary.
- [Apply gate](../../../src/files/fork_plan.zig) decides whether publication may proceed.
- [File records](../../../src/files/fork.zig) encode and apply the review.

### Prior art

[Git update-ref](https://git-scm.com/docs/git-update-ref) checks an expected old value
before publication. The parent revision here distinguishes successive instances of that value.

### Research

[Fork design](research/README.md) compares storage strategies.
