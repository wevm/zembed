# Three encodings serve different lifetimes

**Measure the shipped module separately from the saved computation.** A build can inspect
every byte of a trusted initial heap. A snapshot writer must stop promptly and a reader
must reject malformed input. A smaller image need not make a checkpoint smaller.

Use the build step to exploit regular structure in the initial realm. Pack the linked module
separately, after the linker has fixed data addresses. Save a running cell against its base
image so a checkpoint need only describe what changed.

A common codec would remove decoder code. Prefer it only if the smaller decoder offsets
the extra payload and keeps resume work bounded. A different tool contract must still
invalidate a checkpoint even if its bytes fit the new heap.

## Evidence

| Boundary | Implementation | Required check |
| --- | --- | --- |
| Template heap | [Realm encoder](../../../../src/realm.zig) groups similar fields. | Reconstruct the exact heap bytes before embedding. |
| Linked Wasm | [Packer](../../../../tools/pack.zig) compresses active data segments. | Restore every original address before the first export runs. |
| Stopped cell | [Snapshot writer](../../../../src/snapshot.zig) records live state against a base. | Validate the base and resume on a different host. |

### The largest closure can break a small image design

The [bundle experiment][large] crossed 255 line records and then exceeded the decoder's group
limit. Keep oversized blocks verbatim and split groups at the scratch bound. `zig build test-image`
exercises a 300-line closure and a bundled import across native and WASI hosts.

In the [custom image experiment][image], a ledger resumed to `10042` in both directions.
Removing the contract stamp accepted `ledger-2` against the wrong tool contract. Equal heap
shapes do not imply that a saved call still has the same meaning.

The [library experiment][web] reduced Web Wasm from 896,213 to 889,837 bytes and Node Wasm
from 1,040,351 to 1,011,839 bytes. The base image stayed byte-identical. Keep optional
data out of the base and check [library behavior](../../000-overview/research/evidence/conformance.md)
before comparing compressed sizes.

[large]: https://github.com/wevm/zembed/commit/87680fc5e076e16476931a4c41ac94baa87b3271
[image]: https://github.com/wevm/zembed/commit/4387486ba6f0a7c72c0ea1cc494a6172127de4ef
[web]: https://github.com/wevm/zembed/commit/e63a225c981f132dd92e6eb11ea9ef90211cd802
