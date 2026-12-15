# Cell process

`zembed-cell` runs cells in a separate process and speaks JSON lines over standard input and output. A harness in any language can drive manual cells through it without linking an SDK.

Run `zig build` from the source root to produce `zig-out/bin/zembed-cell`. Write one JSON object per line on standard input. The process writes one line per operation on standard output, as `{"status":N,"report":{...}}`, and exits at the end of input.

|Request|Effect|
|---|---|
|`{"id":"a","source":"..."}`|Start cell `a`. Add `"language":"ts"` to erase TypeScript types.|
|`{"id":"a","call":1,"value":42,"failed":false}`|Settle call `1` of cell `a` with a JSON value. With `"failed":true`, the value becomes the rejection message.|
|`{"drop":"a"}`|Release a waiting cell without settling it. The process writes no reply.|
|`{"id":"b","thaw":"<base64>"}`|Open cell `b` from a snapshot and list every call it waits on.|

A string ID selects the cell, and a numeric `call` selects a call within it. Status `0` means the cell waits on the calls in `report.calls`. Status `1` means it finished, and status `2` reports an error in `report.error`.

Each call in a report carries its `id`, its `tool` name and its `input` as JSON text. A flat call such as `tools.lookup(7)` names `lookup`, and `sandbox.market.price()` names `market.price`. The process runs no tools itself, so the host answers every call.

Keep the compact `,"value":` and `,"failed":` delimiters in that order. The process reads the raw bytes between them as the value, so a pretty-printer can change their meaning.

Add `"snapshot":true` to a start or a settlement to request a snapshot at the next wait. The reply then carries a base64 `snapshot` field. Send it back as `thaw` under a new ID to resume, and settle the listed calls as before.

**Example: answer one lookup and drop a second cell.** The host sends each line after it reads the reply to the previous one.

```json
{"id":"a","source":"text(await tools.lookup(7))"}
{"id":"a","call":1,"value":42,"failed":false}
{"id":"b","source":"text(await tools.lookup(8))"}
{"drop":"b"}
```

The process writes three lines. The drop writes none.

```json
{"status":0,"report":{"calls":[{"id":1,"input":"7","tool":"lookup"}],"output":[]}}
{"status":1,"report":{"calls":[],"output":[{"text":"42","type":"text"}]}}
{"status":0,"report":{"calls":[{"id":1,"input":"8","tool":"lookup"}],"output":[]}}
```

Cell `a` waits on `lookup` with input `7`, then prints `42` after the reply. Cell `b` waits until the drop releases it.

> **Wire limits**
>
> A request line holds up to 16 MiB. The process omits a snapshot larger than 8 MiB before base64 encoding. `--memory-bytes N` and `--max-checks N` set each cell's limits.
