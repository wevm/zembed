# Shared workspace probe

Run `cargo test --locked -j2 -- --nocapture` here on Unix with Zig on `PATH`.
This standalone workspace pins Nanocode at `3bd6e6f9e1b4343e962145e738f57ea18c12ac04`.

The [probe](shared.rs) mounts the [adapter](../nanocode) at `/w` and opens the same
`MemStore` key at `/` in Nanocode. Nanocode runs `printf B >> /file` inside its virtual
interpreter with no host commands, environment, fetch, credentials or Git.

The probe checks the manifest and blob after each write and the stale refusal.
An open Nanocode worker caches its view. Reopen both clients over the same live store
and private receipts to compare fresh reads. This checks client reopen, not process recovery.
