# SH-002. Script admission

**Admission decides whether a whole script may start after preflight.**

## Motivation

A supported prefix can change files before an unsupported command stops the script.
Inspection must report the same findings as execution without starting that prefix.
A missing command must not hide a denial.

## Design

Preflight covers the entire script. A parse error or exhausted limit ends the request
before admission. Otherwise the caller supplies the support and denial flags and the
request mode. Admission returns the first matching decision.

```text
Mode       Denied   Supported   Decision
inspect    either   either      inspect
execute    yes      either      deny
execute    no       no          reject
execute    no       yes         dispatch
```

Only `dispatch` permits execution. The caller still checks each resource at use.
The decision grants no permission for a later request.

## Laws and invariants

The A laws describe admission. jxom approved A1–A4 on 14 December 2026.

- **A1. Inspection returns only the report.** Inv `InspectOnly`. Mutation `spec:run_inspect`, `code:run_inspect`. Test `shell:admission`.
- **A2. Denial wins over lack of support on execution.** Inv `DenialWins`. Mutation `spec:miss_denial`, `code:miss_denial`. Test `shell:admission`.
- **A3. Execution rejects unsupported scripts without a denial.** Inv `RejectUnsupported`. Mutation `spec:run_unknown`, `code:run_unknown`. Test `shell:admission`.
- **A4. Dispatch requires preflight, support and permission to execute.** Inv `DispatchGate`. Mutation `spec:early`, `code:early`. Test `shell:admission`.

## Alternatives

Per-command admission would let an earlier command run before a later denial.
A single support flag would conflate denial with an unknown command.

## Verification

The [model](tla/Admission.tla) covers all eight Boolean triples. `Preflight` supplies
the flags, `Decide` selects a plan and `Reset` starts another request. The early dispatch
mutation skips preflight. Two witnesses reach dispatch and a denial without support.

The [lab](../../../tests/labs/admission_lab.zig) compares every decision with Zig and
walks repeated requests. The model treats preflight as atomic. The three flags cannot
establish when the caller invokes admission or whether the parser has side effects.

The shell integration check must observe an unchanged file after inspection and after
an unsupported suffix. It must distinguish denial from rejection and run a supported script.
The `early` mutation checks only the first command before execution. The `block` mutation
refuses even a supported script.

```sh
# Check the model and the Zig decisions, then plant each bug in the shell.
zig build spec lab mutate trace -Dpackets=admission -Dtla2tools="$JAR"
zig build test:shell mutants -Dpackets=admission
```

## References

[Admission](../../../src/shell/admission.zig) implements the
[script inspection contract](../000-overview/README.md#script-inspection).

### Prior art

[POSIX shell operation](https://pubs.opengroup.org/onlinepubs/9799919799/utilities/V3_chap02.html#tag_19_01)
separates parsing from expansion and execution. Whole-script preflight adds a Zembed policy
before expansion.

[Specs](../../README.md)
