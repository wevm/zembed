# Connecting a workspace

Set `sandbox` on `javascript()` for manual cells and sessions. They inherit these grants unless the host supplies a narrower sandbox. Pass `{}` at creation to remove external access from one session. A fresh `os.js.exec` does not inherit these grants.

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
> In the TypeScript Node image, `sandbox.env` names the host variables to copy at start. Keep the list narrow. The [SDK integration examples](https://github.com/wevm/zembed/tree/f602298/bindings/ts/src/Cell.test.ts) include real workspace operations.
