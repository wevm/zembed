# Using the line protocol

Run `zig build` from the source root, then start `zig-out/bin/zembed-cell`. Write one JSON object per line. A string ID selects the cell. A numeric ID selects a call within that cell.

Send the first line below. Read the reply before sending the second. For this input the process reports a pending call with ID 1.

```json
{"id":"a","source":"text(await tools.lookup(7))"}
{"id":"a","call":1,"value":42,"failed":false}
```

Status `0` means waiting. Status `1` means done. Status `2` reports a failure. The first reply carries a `lookup` call with input `"7"` as JSON text. The second carries a text item with `42`.

Keep the compact `,"value":` and `,"failed":` delimiters in that order. The process reads the bytes between them. A pretty-printer can change their meaning. Send `{"drop":"a"}` to release a waiting cell without a reply.

Add `"snapshot":true` to a start or settlement to request a snapshot at a wait. Check that the reply contains it. Send the base64 string as `thaw` alongside a new ID to resume. End of input closes the process.

> **Wire limits**
>
> Each input line may occupy up to 16 MiB. The process omits snapshots larger than 8 MiB before base64 encoding. [Process protocol](https://github.com/wevm/zembed/tree/db4d4e0e178db77e0958185eec975274787f7b3d/specs/018-cells)
