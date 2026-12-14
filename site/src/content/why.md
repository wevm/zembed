# Why zembed

zembed separates the freedom to write code from the authority to run it. The agent chooses how to combine operations. The harness decides which operations are available and how much of the host’s resources each run may use.

**Embedded execution.** The sandbox runs inside the application, natively or through WebAssembly. The harness controls its lifetime without managing a separate process or service.

**Explicit permissions.** The harness chooses which programs to expose. [Scopes](#permissions) let it share a sandbox without giving every task the same access.

**Bounded work.** The sandbox enforces [computation and memory limits](#fuel) independently of the code it runs. The harness can also [cancel](#cancellation) a run from outside the program.

**Resumable execution.** A [snapshot](#snapshots) preserves a suspended computation independently of the process that started it. The harness can resume from that point without running the program again from the beginning.

> **Division of work**
>
> The application handles model calls, approvals and [external effects](#recovery). The sandbox controls which programs a guest can call.
