# 000. Machine overview

**A Zembed machine lets an agent harness choose which programs can run, what they can access and when they must stop.**

## Motivation

An agent can call a tool from JavaScript, then ask another program to work on the result.
Both calls must agree on access, file versions and the remaining budget.

After a crash, the harness also needs to distinguish an unfinished calculation from a write
that reached another system. Restarting the program can repeat the write.

## Design

### What the SDK implements

`Os.create` installs [JavaScript](../../javascript/000-overview/README.md) with named host tools.
Each `os.js.exec` starts a fresh cell. A scope or run can remove names and lower fuel or memory
limits. Closing the owner cancels active runs and invalidates its views.

The standalone `Runtime` also supports sessions and snapshots. A cell snapshot records the
JavaScript computation alone. It cannot establish whether a host tool committed a write.

### What the proposed kernel adds

The [kernel](../001-kernel/README.md) schedules a job and its descendants. It accepts one
event and returns a plan. The host driver performs I/O and returns completions. Programs own
their instruction state and report work against the job's remaining budget.

```text
One machine, with optional programs and storage:
Harness         owner -> narrower views -> program methods
Kernel          ready queue | limits | permissions | pipes | open files
Programs        javascript() | sh() | python() | command() | fs()
Host driver     callbacks | live volumes | machine store
```

Zembed will implement its [shell and utilities](../../shell/000-overview/README.md) and
[Python interpreter](../../python/000-overview/README.md) from scratch in Zig. Each program will
run natively and in Wasm. A build without a program must omit its code and library data.

Registration grants names. Resource permissions govern operations on files, the environment,
clocks, randomness and the network. A registered callback still runs with the host's authority.
The harness must enforce its own policy inside the callback.

### Workspace lifetimes

The [filesystem program](../002-volume/README.md#file-surfaces) exposes `os.fs` without an
interpreter. It shares the kernel's workspace with every other program.
The [filesystem](../003-files/README.md) keeps an open file distinct from its
name, so renaming a file cannot redirect an existing reader.

| State | Owner | What survives a driver loss |
| --- | --- | --- |
| Private `/work` | Machine | The published root if a [store](../005-store/README.md) survives. |
| Job state | Machine | A checkpoint can retain staged changes, `/tmp`, pipes and program continuations until the job ends. |
| Live mount | External provider | The provider's current files. Restore rebinds the same workspace without rolling it back. |

A store saves the machine. A mount connects an existing filesystem. The harness can choose
either, both or neither. New work starts in `/work` unless the harness chooses another directory.

### Recovery follows evidence

For a stored job, commit the waiting tree and the exact operation before dispatch. Save replies
in delivery order with the next position. Publish the private root and terminal receipt together.
Only private computation since the last checkpoint may repeat.

[Recovery](../004-handoff/README.md#recovery-order) returns an existing receipt first.
An unresolved effect yields `uncertain`. Without such an effect, a lost continuation yields
`interrupted`. Otherwise resume the saved work under the remaining limits.

## Laws and invariants

- **Authority.** A child or restored job cannot gain rights. A saved name alone cannot authorize a replacement handler.
- **Accounting.** A wait, child or restore cannot replenish the job budget. Each program must enforce the allowance it accepts.
- **Visibility.** A checkpoint preserves private work without publishing it. Cancellation cannot undo a live commit.
- **Dispatch.** Recovery never resends an unresolved operation. This permits zero sends and does not promise exactly one external effect.
- **Progress.** A fair driver can advance a ready program. A blocked program needs a producer, a recorded completion or an explicit stop.

## Alternatives

An independent workspace per interpreter requires copying and reconciling files. A single
mandatory interpreter makes `fs()` pay its startup and memory costs. A shared kernel
keeps file identity and policy independent of each program's execution format.

## Verification

The [Zig](../../../examples/os.zig), [Rust](../../../bindings/rust/examples/os.rs) and
[TypeScript](../../../bindings/ts/examples/os.ts) examples call the same host tool and emit `42`.
The [scope tests](../../../bindings/ts/src/Os.test.ts) distinguish inheritance from an empty grant.

The five OS chapters link bounded models, Lean proofs and recovery experiments. The
[delivery experiment](../005-store/dst/order.ts) compares the next edit across native and
Wasm hosts. These checks do not establish a working filesystem or durable `Os` implementation.

```sh
# Run the SDK examples and check the proposed machine contracts.
zig build examples
zig build spec trace -Dpackets=kernel,volume,files,handoff,store -Dtla2tools="$TLA2TOOLS_JAR"
zig build proofs -Dlean="$LEAN"
```

### Nanocode adoption gates

Use [Nanocode at `3bd6e6f9`][nano] as a compatibility target. Keep its agent loop, tool
schemas, approvals, routing and remote execution in the harness. Its store and journal remain
authoritative for the live workspace. No SDK type depends on Nanocode.

Replace one component at a time. Start new jobs on the candidate only for workloads that pass
the corresponding gate. Keep each active job and its snapshots on the original implementation,
including during rollback. Never compare two implementations by sending a live effect twice.

| Order | Candidate | Required comparison with Nanocode |
| --- | --- | --- |
| 1 | [JavaScript](../../javascript/000-overview/README.md#code-mode) for Code Mode | Replace `djs-embed` behind the host. Match calls, timers, output and recovery in `cell_calls`. |
| 2 | [Live volumes](../002-volume/README.md#live-workspaces) and job scheduling | Share one worker first. Replace its scheduling only after `workspace_stack` and `workspace_crash` preserve peer writes and cancellation. |
| 3 | [Shell](../../shell/000-overview/README.md#script-inspection) and utilities | Match whole-script routes and file changes in `hand_router` and `workspace_stack`. Require `git_remote` for [network Git](../001-kernel/README.md#http-transport). |
| 4 | [Python](../../python/000-overview/README.md#compatibility-levels) | Compare supported scripts with embedded RustPython, including imports and delayed writes in the same workspace. |
| 5 | Optional packages | Match the required package workloads on each target before retiring the last interpreter that serves them. |

Pin inputs, initial files, grants, replies and seeds. Run each [simulation][sim] through the
candidate adapter as well as the reference. Compare native and Wasm transcripts, including
errors, dispatch counts and reopened files. Record deliberate differences. Never count a skipped
case, unsupported feature or run of the reference alone as agreement.

**Recovery case.** Start with `[31,11]` in `input.json` and no log. From JavaScript, request
one shell script. Run `jq -r '.[]' input.json | sort -n > numbers`, append the sum to `log`
from Python, then return `cat log`. Require `11\n31\n` in `numbers`.

Cut delivery after the journal saves `42`. Let a peer append `B`. Restore on the other target
and emit the saved answer and a fresh read. Require `42/42B` and one script dispatch.
Repeating the script produces `42B42/42B42`.

Repeat the cut after the append but before the journal saves the result. Without a matching
receipt, require `uncertain` and leave `42B` intact.

**Performance gate.** Compare matched release builds on the same machine, one at a time.
Follow [Nanocode's systems suite][systems] for cold start, warm calls and resume with 1, 10
and 50 concurrent sessions. Record p50 and p95 latency, CPU, peak memory, errors and timeouts
per workload and target. Compare paired samples with the suite's 95% bootstrap intervals.

Measure native bytes, optimized Wasm bytes and separately loaded data for each program mix.
Keep the [standalone budgets](../../../bench/budgets.zon). Block a switch on a missed budget,
a repeatable regression or a missing comparison. A faster workload cannot offset a slower one.

## References

- SDKs: [Zig](../../../src/sdk/root.zig), [Rust](../../../bindings/rust/src/os.rs) and [TypeScript](../../../bindings/ts/src/Os.ts)
- Program contracts: [JavaScript](../../javascript/000-overview/README.md), [shell](../../shell/000-overview/README.md), [Python](../../python/000-overview/README.md) and [direct commands](../001-kernel/README.md#direct-commands)

[nano]: https://github.com/nanocodexyz/nanocode/tree/3bd6e6f9e1b4343e962145e738f57ea18c12ac04
[sim]: https://github.com/nanocodexyz/nanocode/tree/3bd6e6f9e1b4343e962145e738f57ea18c12ac04/bin/nanocode-sim/src
[systems]: https://github.com/nanocodexyz/nanocode/blob/3bd6e6f9e1b4343e962145e738f57ea18c12ac04/docs/RELEASE-CHAIN.md#L71-L82

### Prior art

- [AgentOS](https://github.com/rivet-dev/agentos/blob/181205c73e9a8bd6bc6a5fc0657579861578d3b4/crates/vm-kernel/src/command_registry.rs#L46-L83) maps names to drivers. Zembed rejects collisions so registration order cannot change authority.
- [Nanocode](https://github.com/nanocodexyz/nanocode/blob/3bd6e6f9e1b4343e962145e738f57ea18c12ac04/crates/runtime/code-mode-engine/src/host.rs#L463-L513) can prioritize one blocked call. Recovery must preserve the order the guest observed.

[Specs](../../README.md)
