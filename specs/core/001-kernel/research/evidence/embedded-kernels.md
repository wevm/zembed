# A portable wait needs an identity and a continuation

**Keep host services replaceable and the state of a wait explicit.** The proposed kernel
can replace its driver only if it can identify both the next instruction and the reply it awaits.

```text
Kernel.tla: one reader slot, two generations

wait(1) --+-- Answer(1) --------------------> open(1)
          |
          +-- Reuse --> wait(2) --+-- Answer(2) --> open(2)
          |                       |
          |                       +-- Answer(1) --> blocked by generation
          |                            Bug = "late" --> open(2), reply = 1
          |
          +-- Cancel --> reader closed, writer stopped, no more Drive
```

| Source | Mechanism | Consequence for the design |
| --- | --- | --- |
| [Linux Kernel Library][lkl] | The host supplies threads and synchronization. | Keep the host interface. A single-threaded Wasm host cannot promise a waiting native thread. |
| [Tock][tock] | Check the process identity after a slot lookup. | Reusing a slot must not revive a late completion. |
| [seL4][sel4] | Consume the reply binding before waking the receiver. | Retire the ticket before the resumed program can issue another call. |
| [CapROS][capros] | A volatile service can lose its reply across restart. [Call counts][restart] distinguish invocations. | Save a wait identity. Report missing evidence instead of repeating an effect. |
| [Wasmtime][fuel] | A yield interval differs from a total fuel allowance. | Meter a long utility inside the command. Waking it cannot replenish its budget. |

## Three kinds of identity expire at different times

A waiter ticket answers which continuation to wake. A durable effect ID identifies a call
after the driver disappears. An owner epoch identifies who may publish. Replacing all three
with a process ID fails even when each process runs only one command.

Consider a blocked append. Cancel the waiter, reuse its slot, then deliver the original
completion. It cannot wake the new waiter. Its result can still settle the original effect.
The old driver cannot publish either job after takeover.

The [kernel model](../../tla/Kernel.tla) exercises two ticket generations. Negating correlation
in [the late-reply case](../../tla/kernel-mutation-late.cfg) distinguishes slot reuse from
cancellation alone. The [handoff model](../../../004-handoff/tla/Handoff.tla) covers takeover separately.

Neither model saves an arbitrary host stack. A thread-backed adapter would need to export
equivalent continuation state or refuse handoff at that wait.

[lkl]: https://github.com/lkl/linux/blob/642b93a78e92460fa95bb9fab0c9ed9565f3173d/arch/lkl/kernel/setup.c#L79-L110
[tock]: https://github.com/tock/tock/blob/3a7569fc41fe5ddb8138692faa035a1f46de517c/kernel/src/kernel.rs#L100-L113
[sel4]: https://github.com/seL4/seL4/blob/6afa59fbcddffdb7029ab5559c10a0cad5caaa74/src/kernel/thread.c#L130-L166
[capros]: https://github.com/capros-os/capros/blob/39a3b3e9bbd6723042e47f95193ec964346a385c/src/sys/kernel/kern_Ckpt.c#L634-L649
[restart]: https://github.com/capros-os/capros/blob/39a3b3e9bbd6723042e47f95193ec964346a385c/src/sys/kernel/kern_Activity.c#L937-L945
[fuel]: https://github.com/bytecodealliance/wasmtime/blob/b3e41b606e082e98c8de485942a5543ed6800c8c/crates/wasmtime/src/runtime/store.rs#L1122-L1157
