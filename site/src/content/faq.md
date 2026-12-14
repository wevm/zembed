# Frequently asked questions

**Does each agent need a process?** No. The SDK embeds the machine in the application. A view restricts access on that machine. Give separate owners to workloads that need independent shutdown or different host providers.

**Which programs can I install?** Today the SDK accepts one `javascript()` program. Its optional TypeScript parser handles typed cells and session turns. Shell, Python and a shared filesystem belong to the [proposed design](#machine).

**Can one run see another run’s variables?** Each `os.js.exec` starts fresh. Use a [session](#sessions) for a notebook or an agent that builds on earlier results. Host tools can still share application state.

**Can a script read my files?** A default machine has no host filesystem grant. An installed callback can read anything its host allows. Enforce access inside each handler, even when the caller has a scope.

**Is a snapshot enough to retry a payment?** No. A pending call means the guest still needs an answer. Check the payment service or a [durable record](#recovery) before sending another request.

> **Choosing an API**
>
> Use [exec](#cells) for a final answer, [session.exec](#events) to observe effects and [spawn](#states) to decide when a computation advances.
