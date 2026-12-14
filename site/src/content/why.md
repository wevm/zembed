# Why zembed

An agent investigating a failed build can write a short program to group errors by file. The program reads the build log through a host tool and sends only the failing files back to the model. It needs no shell or access to the rest of the workspace.

The OS separates three decisions that often end up in the same tool handler.

|Decision|Where it belongs|
|---|---|
|What may the agent run?|The owner installs a program and names its host tools. A [scope](#permissions) can remove access.|
|How long may it run?|The machine meters [fuel and memory](#fuel). The host can cancel a slow request.|
|What happens while it waits?|The host can save a [cell](#snapshots), release the worker and resume after approval.|

If the application always needs the same report, a host function is enough. Use zembed when the agent decides what to compute, which tools to combine or where to pause for approval.

> **Division of work**
>
> The [machine specification](https://github.com/wevm/zembed/tree/f602298/specs/core/000-overview) leaves model calls, approvals and tool schemas with the agent harness.
