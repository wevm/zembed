# FAQ

Short answers to common questions, each with a link to its page.

**Does each agent need a process?** No. The sandbox lives in the application. Give each task a [view](#scopes) of one sandbox.

**Can a script read the host's files?** No. Scripts see only the [virtual filesystem](#files). A [custom tool](#custom-tools) runs with the host's authority, so its handler checks every input.

**Which tools does a sandbox include?** `Sandbox.create()` installs JavaScript and the filesystem. The lite variant installs only the [tools](#tools) passed in.

**Why do scripts see both `sandbox` and `tools`?** Both name the same object, so `sandbox.market.price()` and `tools.market.price()` call one [action](#guest-tools).

**What survives a restart?** A [store](#persistence) keeps the files, and a [snapshot](#snapshots) keeps a suspended run. The application [records each external call](#recovery).

**Does a slow tool use up fuel?** No. [Fuel](#limits) counts interpreter work. Cancellation bounds time.

> **Choosing a guide**
>
> Start with [Getting started](#install). Read [Sandbox](#sandbox) to configure access and [JavaScript](#javascript) to run code.
