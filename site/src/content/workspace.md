# Connecting a workspace

In a Node image, supply `sandbox.fs.provider` for synchronous file requests. Define `read` and `write` separately as lists of absolute guest paths. Keep the provider bound to the intended workspace.

|Operation|Provider request|
|---|---|
|Read or list|`read` or `list` with `path`. File payloads use base64.|
|Change contents|`write` or `append` with `path` and `data`.|
|Change the tree|`mkdir` or `remove` with `path`. A `rename` carries `from` and `to`.|

Check resolved targets, including symlinks and both ends of a rename. Finish a mutation before returning. The guest’s private files do not grant access to files on the host.

For simple HTTPS GET requests, choose a Web or Node image. Put exact hostnames in `sandbox.net.allow`. The TypeScript driver checks each redirect against the list. It does not pass ambient credentials.

> **Environment**
>
> In the TypeScript Node image, `sandbox.env` names the host variables to copy at start. Keep the list narrow. The [SDK integration examples](https://github.com/wevm/zembed/tree/db4d4e0e178db77e0958185eec975274787f7b3d/bindings/ts/src/Runtime.test.ts) include real workspace operations.
