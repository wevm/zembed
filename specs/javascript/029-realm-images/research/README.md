# Compression of realm images, linked Wasm modules and cell snapshots

A realm image, a Wasm module and a snapshot can all contain bytes from the same JavaScript
heap. Each decoder must reconstruct something different: the initial objects, their linked
addresses or a computation that has changed those objects.

Follow one builtin from the build to a host that resumes a paused cell.

```text
BUILD        install builtins once -> initial heap and entry points
                                              |
                       +----------------------+----------------+
                       |                                       |
                Native: stored bytes                  Wasm: realm image
                       |                                       |
                       |                              pack linked segments
                       |                                       |
START             map or copy                        unpack, then decode
                       |                                       |
                       +-------- same base heap and offsets ---+
                                              |
RUN                              edit a builtin, then pause
                                              |
RESUME       matching base + changed bytes + saved execution position
                                              |
                               continue with the edit visible
```

The build groups similar fields in the initial heap. After linking, a separate packer
compresses data segments whose addresses must stay fixed. At a stop, the snapshot writer
can refer to the base image instead of storing another copy of unchanged data.

A common codec would remove decoder code. Prefer it only if the smaller decoder offsets
the extra payload and keeps resume work bounded. A different tool contract must still
invalidate a checkpoint even if its bytes fit the new heap.

## Evidence

| Boundary | Implementation | Required check |
| --- | --- | --- |
| Template heap | [Realm encoder](https://github.com/wevm/zembed/blob/v0.46.1/src/realm.zig) groups similar fields. | Reconstruct the exact heap bytes before embedding. |
| Linked Wasm | [Packer](https://github.com/wevm/zembed/blob/v0.46.1/tools/pack.zig) compresses active data segments. | Restore every original address before the first export runs. |
| Stopped cell | [Snapshot writer](https://github.com/wevm/zembed/blob/v0.46.1/src/snapshot.zig) records live state against a base. | Validate the base and resume on a different host. |

### Large closures exposed two decoder limits

The [bundle experiment][large] crossed 255 line records and then exceeded the decoder's group
limit. Keep oversized blocks verbatim and split groups at the scratch bound. `zig build test-image`
exercises a 300-line closure and a bundled import across native and WASI hosts.

### Equal heap layouts can hide a change in tool contracts

In the [custom image experiment][image], a ledger resumed to `10042` in both directions.
Removing the contract stamp accepted `ledger-2` against the wrong tool contract. Equal heap
shapes do not imply that a saved call still has the same meaning.

### Smaller library modules left the base image unchanged

The [library experiment][web] reduced Web Wasm from 896,213 to 889,837 bytes and Node Wasm
from 1,040,351 to 1,011,839 bytes. The base image stayed byte-identical. Keep optional
data out of the base and check [library behavior](../../000-overview/research/evidence/conformance.md)
before comparing compressed sizes.

### A smaller image can omit work the application needs

In the Nanocode integration pilot, 100 native cells took 5.59 ms with a minimal image and
7.44 ms with the compatibility libraries. Removing the libraries would have changed which
programs could run. That comparison estimates the cost of the extra surface, not a speedup
available to a host that requires it.

A separate 24-round study compared [large bundles][large] with the [native hash build][hash].
The cell workload moved from 7.54 to 6.71 ms, URL work from 37.13 to 23.40 ms and SHA-256
from 39.32 to 9.77 ms. Setup and URL handling changed too. These results describe the
integration builds, not the base module or an isolated hash function.

The native helper must hash only the bytes of the supplied view. A test that passes the
entire backing buffer cannot distinguish that contract. The [sliced input after restore][hash]
checks both the offset and the lifetime of the view.

[hash]: https://github.com/wevm/zembed/commit/87cb7d49ad869236777e243d1602392989855a89
[large]: https://github.com/wevm/zembed/commit/87680fc5e076e16476931a4c41ac94baa87b3271
[image]: https://github.com/wevm/zembed/commit/4387486ba6f0a7c72c0ea1cc494a6172127de4ef
[web]: https://github.com/wevm/zembed/commit/e63a225c981f132dd92e6eb11ea9ef90211cd802
