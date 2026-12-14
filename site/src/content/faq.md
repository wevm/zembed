# Frequently asked questions

**Does each agent need a process?** No. The SDK embeds the machine in the application. A view restricts access on that machine. Give separate owners to workloads that need independent shutdown or different host providers.

**Which programs can I install?** Today the SDK accepts one `javascript()` program. Its optional TypeScript parser handles typed cells and session turns. Shell, Python and a shared filesystem belong to the [proposed design](#machine).

**When should tasks share a machine?** Use views when tasks share the same programs and lifetime but need different permissions. Views can share state through host tools. A program defines which variables persist between runs.

**Can a script read my files?** A default machine has no host filesystem grant. An installed callback can read anything its host allows. Enforce access inside each handler, even when the caller has a scope.

**What survives a restart?** A [snapshot](#snapshots) preserves program state. The harness must [record tool outcomes](#recovery) separately. A snapshot alone cannot establish whether an external operation finished.

> **Choosing a guide**
>
> Start with the [OS](#os) to configure the machine. See [JavaScript](#cells) for execution, sessions and checkpoints.
