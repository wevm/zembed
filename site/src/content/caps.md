# Limits in detail

The heap grows in steps, every run has fixed caps, and cells round their fuel.

```mermaid
flowchart LR
  first["First size"] --> step["Each step<br/>+ half or more"]
  step --> ceiling["memoryBytes"]
  ceiling -->|"needs more"| limited["limited"]
```

A native host reserves the whole heap and commits pages as the heap touches them. WebAssembly linear memory never shrinks, so the heap starts small and grows on demand.

|WebAssembly heap|Size|
|---|---|
|First size|The realm, two collection windows of 896 KiB and a 64 KiB reserve|
|Each step|At least half the heap's own bytes, in whole 64 KiB pages|
|Ceiling|`memoryBytes`, 64 MiB by default|

**Growth.** Below its collection budget, the heap grows in place of a collection. Past the budget it collects first and grows only for what stays live. A step can move the heap, which then briefly holds its old and new bytes.

**Nested runs.** A nested run draws on its parent's memory. Realms share their image's frozen code and strings, so those count once.

**Fixed caps.** A run and everything it starts make at most 256 action calls, nest 16 levels and exchange 64 MiB of JSON. A run emits at most 16 MiB of output. Reaching a cap stops the run with `limited` and names `operations` or `outputBytes`.

**Cell fuel.** Fresh runs take an exact positive fuel count. Manual cells and sessions need at least 20,000 fuel and round the ceiling down to whole 10,000-unit intervals. A [slice](#slices) decides when the host regains control.

**Restore.** A checkpoint restores only under the grants that saved it, fuel included. A checkpoint saved under the former default needs 10 billion units.

> **Restore**
>
> A restored cell keeps the fuel it already spent. The [fuel research](https://github.com/wevm/zembed/tree/934955c/specs/javascript/032-sandbox/research) explains the arithmetic.
