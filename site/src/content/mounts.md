# Live workspace mounts

Use `/work` for a private tree and `/w` for one live workspace. `fs()` alone opens no host files. A mount needs an authenticated worker, the expected binding and explicit grants. No machine store or JavaScript image is necessary.

**Example: claim a workspace.**

The [TypeScript example](https://github.com/wevm/zembed/blob/main/bindings/ts/examples/mount.ts) uses a SQLite worker. The [Zig](https://github.com/wevm/zembed/blob/main/examples/mounts.zig) and [Rust](https://github.com/wevm/zembed/blob/main/bindings/rust/examples/mounts.rs) examples keep the worker in memory. All three print `saved AB, current ABC, fenced, denied`.

```sh
# Run the three examples from the checkout with Zig, Node, pnpm and Cargo.
zig build mounts wasm
./zig-out/bin/example-mounts
cargo run --locked --example mounts
pnpm --dir bindings/ts install --frozen-lockfile
cp zig-out/bin/zembed-{fs,mount}.wasm bindings/ts/src/internal/
node --import ./bindings/ts/scripts/resolve.ts bindings/ts/examples/mount.ts
```

Each `os.mount()` claims a new epoch. Retain the session for subsequent calls. A claim from another view, even a read-only view, fences that session. Removing `fs` removes access to the mount. Private file permissions and mount grants are separate.

`execute` takes an effect ID and a canonical path such as `/w/log`. Read returns bytes and a revision. Replace requires that revision. Append extends the latest file. All mutations need read and write. `maxBytes` bounds each input and reply, up to 16 MiB.

`ls /w` also needs `list`. The worker returns visible direct names in UTF-8 byte order, one per line. Listings above `maxBytes` or 64 KiB fail without partial output.

`rm -f /w/log` also needs `remove`. The worker checks the revision before removal and returns empty bytes on success. Only the initial lookup may treat a missing file as success. The shell checks grants for the whole list before any command runs.

Create takes whole file bytes without a revision. A worker must opt in with `supportsCreate` (`supports_create` in Zig and Rust) or the SDK rejects create as `unsupported`. Check absence atomically at publication. An existing path, even an empty file, causes `conflict`. Replay the saved outcome before checking presence.

### Recover a reply

1. Save the original tenant, provider, workspace and incarnation outside the live volume. Authenticate all four before any claim. Do not derive the expected identity from the replacement connection.
2. Reopen the same worker journal with grants no wider than the saved authority and current policy. Claim a fresh epoch. A new revision alone does not change the binding.
3. Submit the same ID, operation, path, bytes and expected revision. The worker returns the original reply, even after a peer changes the file. Use a new ID for a current read.
4. For `bulk`, keep the original ordered requests and IDs. The worker returns the confirmed prefix before any new write. Stop at `uncertain`. Never assign a fresh ID to bypass an unresolved operation.

### Enforce the host boundary

Authenticate the worker independently of guest input. Confine resolved paths and links. Check grants and epoch inside the transaction that admits each effect or returns its receipt. Reserve space for the intent and outcome. Block conflicting work until reconciliation rules out late writes.

Keep network access, process environment, credentials and external callbacks outside the mount. A host that supplies any such capability must authorize it separately. No guest, fork or restored cell inherits a mount session. Hosts must persist ceilings and charge aggregate work across their jobs.

Only an authorized host view can call `mount()`. A fork copies the private tree and resource ceilings without the worker. A command cannot route `/w` through its file requests. Neither job admission nor restore claims a workspace.

For a separate host takeover, compare the original binding first. Intersect the saved and current read and write rights. Use the smaller byte cap. If either policy or the original identity is missing, deny the claim. Never serialize the worker or reuse an epoch.

Use conditional publication at the lookup revision. If an append loses that race, read the latest bytes before retry. Never retry an ambiguous send. Return `unsupported` for operations that require atomic edits across files or pinned handles without provider support.

The [native adapter](https://github.com/wevm/zembed/tree/main/adapters/nanocode) requires one private journal directory across owners. A machine checkpoint cannot replace that journal. The example workers illustrate local recovery, not distributed failover or recovery after database loss.

> **Keep the session.**
>
> A second claim fences the first. Neither a [private branch](#forks) nor a [portable checkpoint](#durable-jobs) carries a live claim.
