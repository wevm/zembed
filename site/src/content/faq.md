# FAQ

Short answers to common questions, with a link to the page that covers each one.

**Does each agent need a process?** No. The SDK embeds the sandbox in the application. Give each task a [view](#scopes) of one sandbox, or create another sandbox for a separate lifetime.

**Can a script read the host's files?** No. Scripts see only the [virtual filesystem](#files) that the application and its scripts share. A [custom tool](#custom-tools) runs with the host's authority, so its handler must check every input.

**Which tools does a sandbox include?** `Sandbox.create()` installs JavaScript and the filesystem. The lite variant installs only the tools passed in. [Install tools](#install-tools) covers both.

**Why do scripts see both `sandbox` and `tools`?** They name the same object. `sandbox.market.price()` and `tools.market.price()` call the same action, so harnesses that expect either name work. [Call tools from code](#guest-tools) has the details.

**When should tasks share a sandbox?** Share one when tasks need the same files and tools but different permissions. Each task gets its own [view](#scopes), and revoking it leaves the others running.

**What survives a restart?** A [store](#persistence) keeps the files. A [snapshot](#snapshots) keeps a suspended run. Neither proves that an external effect finished, so the application [records each call](#recovery).

**Does a slow tool use up fuel?** No. [Fuel](#limits) counts interpreter work. Use [cancellation](#cancellation) to bound time.

> **Choosing a guide**
>
> Start with [Getting started](#install). Read [Sandbox](#sandbox) to configure access and [JavaScript](#javascript) to run code.
