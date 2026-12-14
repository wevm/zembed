# JS-032. Sandbox

**The sandbox limits each cell to host grants and a cumulative budget across stops and restores.**

## Motivation

A machine can share a realm image across runs without sharing authority. A library determines
which interfaces exist, not which host resources a cell may use. A snapshot must preserve
execution without reviving revoked access, repeating effects or replenishing fuel.

The model checks the design. Host integration tests check the bridges. The application owns
the durable journal, authentication of snapshots and the mapping of providers to tenants.

## Design

### Resolve authority

The default image serves `esnext`. `web` adds Web APIs and `node` includes both plus a subset of Node modules. Build with `zig build -Dlib=node`, enable the `node` Cargo feature or use `Sandbox.create({ programs: [javascript({ lib: ['node'] })] })` in TypeScript.

Node starts with private files and a synthetic environment. A workspace provider must confine resolved paths to its grants. Custom tools enforce their own policy.

Registration fixes the library, image identity and available tools. Manual cells and sessions
can narrow the program's sandbox. Fresh `sandbox.js.exec` calls never inherit sandbox providers.
Guest inputs and tool metadata confer no authority.

The model treats the tool map and sandbox grants independently. The SDK always supplies a
ceiling for both. Omission at registration means an empty set, so only the last two rows apply.

| Host ceiling | Run option | Effective grants |
| --- | --- | --- |
| Absent | Absent | None |
| Absent | Present | Host grants for this run |
| Present | Absent | Host grants |
| Present | Present | Intersection only |

Tool grants identify host bindings, not just spellings. A narrower map cannot substitute
a more powerful handler under an existing name. Sandbox grants identify builtin operations
and their scopes. Intersect scopes as sets of permitted targets. Drop entries outside the ceiling.

Calling a tool requires its own grant. It neither requires nor grants builtin resource access.
The host controls what its handler does. A builtin cannot fall back to a tool or ambient host
access. Deny missing authority before invoking the host.

### Account for limits

Resolve each limit separately. An omitted run field inherits the program field. Without either,
use the engine default. When both specify a ceiling, apply the tighter bound. For `maxChecks`,
zero means infinity, so zero cannot override a finite ceiling.

Fresh calls take exact fuel. Manual cells and sessions use `(maxChecks + 1) × 10,000` fuel.
Round the machine ceiling down to whole intervals. Below 20,000 fuel, refuse those operations
because zero checks would remove the ceiling.

Charge work against the same total across slices, waits and restores. Preserve exact fuel,
including partial checks and overdraft. A slice controls scheduling, not total fuel.
Apply a tighter restore ceiling to total consumption, not to the remaining allowance.
Fail on exhaustion before further charged work. Reject a restore that cannot fit its memory bound.

### Mediate effects

The host supplies separate synchronous filesystem read and write operations. Each checks its
own grant and the resolved target within the tenant's host scope at access time. Reject scope
escapes and ambiguous targets. Return a value or error before guest execution continues.

Use a durable record per tenant, run and effect ID. Bind each ID to its operation and input.
Persist dispatch intent before host work and the outcome before delivery. Treat clock and random
samples as outcomes. Replay the exact bytes or error in order, without fetching a fresh sample.

```text
Host effect lifecycle for one ID:
new  -> denied
new  -> sent -> committed -> deliver or replay
          |
          +--> uncertain on recovery without a committed outcome
```

Report uncertainty instead of dispatching again, even if the crash preceded the host call.
Reject divergent replay inputs. This contract permits lost work, not duplicate dispatch.

### Restore

Bind the snapshot to its tenant, library, image identity, effective grants, limits, consumption
and effect cursor. Keep live handlers and resource handles outside snapshot bytes. The host must
authenticate that metadata and retain a durable record of charges and dispatches across rollback.

Reject tenant, library or image mismatch before resuming. Resolve current grants with the same
table, then intersect with saved grants. Recheck pending work before first dispatch. Preserve
committed outcomes and report unresolved dispatches as uncertain. Reject stale state if the host
cannot reconcile it with durable records.

## Laws and invariants

S identifies a sandbox safety law. S1 is a resolution rule. S2 through S7 constrain reachable
states and transitions.

- **S1. Resolve tools and builtins independently by the option table.** Inv `Policy`.
- **S2. Refuse identity mismatches.** Inv `Identity`.
- **S3. Restore only the intersection of current and saved grants.** Inv `Authority`.
- **S4. Dispatch filesystem work only within its granted scope.** Inv `Scope`.
- **S5. Preserve charges and enforce both ceilings with zero as infinity.** Inv `Budget`.
- **S6. Dispatch each effect ID at most once, even after uncertainty.** Inv `AtMostOnce`.
- **S7. Preserve the committed result across restore.** Inv `Replay`.

Progress requires host responses or recovery, available record storage and a driver that resumes
the cell. Unlimited checks permit nontermination. The model allows stuttering and checks no liveness.

## Alternatives

Library selection alone cannot express per-run restrictions. Replacing program grants at run
entry lets a narrower caller add authority. Trusting saved grants alone ignores revocation.
Retrying uncertain operations trades possible lost work for duplicate effects.

## Verification

[Sandbox.lean](lean/Sandbox.lean) proves the host ceiling for arbitrary grant predicates
and the exact intersection after any finite sequence of restores. It also proves that a cap
on the remaining budget bounds the sum of fuel and overdraft without discarding usable fuel.
Run `zig build proofs -Dlean="$LEAN"` to check the proofs and three planted faults.

The SDK caps the remaining balance. For a cumulative ceiling across policy changes the host
must subtract prior charges first. Supply only saved grants that remain authorized at restore.
The SDK does not store a tenant journal or authenticate this metadata.

[Sandbox.tla](tla/Sandbox.tla) checks all 7,225 combinations of omitted or explicit subsets
for two tools and four builtin operations at two levels. It then projects each effect onto
one saved and one current membership bit. The projection covers both values independently.

The transition model covers three libraries, matching identity or one mismatch, both filesystem
scope outcomes, caps 0 through 2, up to three abstract charges, one snapshot and one effect ID.
Two values represent distinct committed outcomes. Zero marks no result.

TLC `3ebc60c` generated 53,112 states, found 24,354 distinct states and exhausted the queue
at depth 8. All seven mutations violated the expected invariant in [check.tsv](tla/check.tsv).
The witness violated `NoResume` at depth 7 with three charges and an uncertain effect.

| Mutation | Fault | Expected violation |
| --- | --- | --- |
| `couple` | A tool grants filesystem access | `Policy` |
| `mismatch` | Restore accepts a foreign identity | `Identity` |
| `widen` | Current grants replace saved restrictions | `Authority` |
| `outside` | Dispatch ignores target scope | `Scope` |
| `reset` | Restore clears consumption | `Budget` |
| `repeat` | Restore returns sent work to the dispatch queue | `AtMostOnce` |
| `resample` | Restore replaces a committed value | `Replay` |

Run from the repository root. The baseline must pass. Each other row must violate its named invariant.

```sh
# Check each TLC verdict against the table.
zig build spec -Dpackets=sandbox -Dtla2tools="$TLA2TOOLS_JAR"
```

The model assumes correct identity comparison, scope classification and atomic records.
It does not check bridge code, handler identity, filesystem resolution, synchronous delivery,
fuel conversion, memory limits, multiple effects, snapshot authentication or stale snapshot reuse.
Those require host integration checks.

The [Sandbox host tests](../../../bindings/ts/src/Sandbox.test.ts) check the narrower JavaScript interface.
Registration grants exactly the supplied callbacks. Views and runs select names from the parent
without replacing handlers. A denied call in a batch prevents dispatch of the entire batch.

## References

- [Program options](../../../bindings/ts/src/programs/index.ts) and [cell API](../../../bindings/ts/src/Cell.ts)
- [Wasm start and thaw](../../../bindings/ts/src/internal/Engine.ts)
- [Cell fuel accounting](../../../src/cell/cell.zig) and [cell protocol](../018-cells/README.md)
- [Realm images](../029-realm-images/README.md)
- [Restore validation](../030-restore-validation/README.md)
- [Shared TLC runner](../../../tools/tlc.zig)

### Research

[A tighter fuel limit after restore must account for prior work](research/README.md)

[Specs](../../README.md)
