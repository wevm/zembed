# FAQ

Short answers to common questions, each with a link to its page.

**Does each agent need a process?** No. The runtime lives in the application. Give each task a [view](#scopes) of one runtime.

**Does Zembed replace a machine?** No. Scripts run in the runtime and can send commands to a [hand](#hands), such as builds and tests. One agent can use both.

**Can a script read the host's files?** No. Scripts see only the [virtual filesystem](#files). A [custom tool](#custom-tools) runs with the host's authority, so its handler checks every input.

**Which tools does a runtime include?** `Runtime.create()` installs JavaScript and the filesystem. The lite variant installs only the [tools](#tools) passed in.

**What survives a restart?** A [store](#persistence) keeps the files, and a [snapshot](#snapshots) keeps a suspended run. The application [records each external call](#recovery).

**Does a slow tool use up fuel?** No. [Fuel](#limits) counts interpreter work. Cancellation bounds time.

> **Choosing a guide**
>
> Start with [Getting started](#install). Read [Runtime](#runtime) to configure access and [JavaScript](#javascript) to run code.
