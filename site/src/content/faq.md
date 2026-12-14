# FAQ

**Does each agent need a process?** No. The SDK embeds the sandbox in the application. A view restricts access on that sandbox. Give separate owners to workloads that need independent shutdown or different host providers.

**Which programs can I install?** The [sandbox](#sandbox) includes JavaScript and a private filesystem by default. Lite installs only the programs the host registers. Register [custom actions](#programs) to connect scripts to the application.

**When should tasks share a sandbox?** Use views when tasks share the same programs and lifetime but need different permissions. Views can share state through custom programs. A program defines which variables persist between runs.

**Can a script read my files?** A default sandbox has no host filesystem grant. A registered action can read anything its host allows. Enforce access inside each handler, even when the caller has a scope.

**What survives a restart?** A [snapshot](#snapshots) preserves program state. The harness must [record tool outcomes](#recovery) separately. A snapshot alone cannot establish whether an external operation finished.

> **Choosing a guide**
>
> Start with the [sandbox](#sandbox) to configure the sandbox. See [JavaScript](#cells) for execution, sessions and checkpoints.
