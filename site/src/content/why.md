# Why zembed

An agent can compare a hundred quotes without sending a hundred prices back to the model. Give it a lookup and let a short program return just the cheapest offer. The application still decides which accounts the lookup may read.

The OS separates three decisions that often end up in the same tool handler.

|Decision|Where it belongs|
|---|---|
|What may the agent run?|The owner installs a program and names its host tools. A [scope](#permissions) can remove access.|
|How long may it run?|The machine meters [fuel and memory](#fuel). The host can cancel a slow request.|
|What happens while it waits?|The host can save a [cell](#snapshots), release the worker and resume after approval.|

For a fixed calculation, a host function may suffice. Use zembed when the agent chooses the calculation, combines several operations or needs to stop between them.

> **Division of work**
>
> The [machine specification](https://github.com/wevm/zembed/tree/f602298/specs/core/000-overview) leaves model calls, approvals and tool schemas with the agent harness.
