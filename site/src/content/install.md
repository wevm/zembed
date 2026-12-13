# Installing zembed

zembed runs JavaScript inside another application. The application, or host, decides which operations a script may request and how much work it may do. The script runs in a cell.

Choose the SDK for the host language. All three can run JavaScript and TypeScript. The walkthrough uses the published TypeScript package on Node.js.

```sh
# Install the version used in this manual.
npm install zembed@0.5.0
```

Save the first example as `manual.mjs` beside the installed package. Run it with `node manual.mjs`. Append later JavaScript examples to that file in order. The strings inside `source` run in the cell. Everything outside them runs in Node.

For a native host, start with [Zig](#zig) or [Rust](#rust). For a process boundary, use the [command line](#cli).

> **Edition**
>
> Node.js 23.6 or later. The [package](https://www.npmjs.com/package/zembed/v/0.5.0) includes the WebAssembly modules. The native examples use [zembed db4d4e0](https://github.com/wevm/zembed/tree/db4d4e0e178db77e0958185eec975274787f7b3d) and Zig 0.17.1.
