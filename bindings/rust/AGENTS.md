# Rust host

Follow the [host contract](../../AGENTS.md#host-apis) and the [Rust pack rules](../../.agents/uphill/rules.md).

- **Boundary.** Keep raw handles and foreign calls in `src/native.rs` behind safe operations. Match `bridge.zig` widths, ownership and status codes. Document each necessary unsafe block with `// SAFETY:` and the lifetime, bounds and aliasing guarantees that justify it.
- **Ownership.** Give each native handle one owner and release it through `Drop`. Tie borrowed reports to the cell borrow. Copy snapshots into independent storage. Check lengths before conversion. Return typed errors on invalid input.
- **Tests.** Drive real native cells from `tests/` through the public crate. Compare the complete result with `assert_eq!` or reviewed inline snapshots. Match specific error variants. Include restoration with outstanding calls.
- **Checks.** Put Zig 0.17.1 on `PATH` for `build.rs`. From `bindings/rust`, run `cargo fmt --check`, `cargo clippy --all-targets -- -D warnings`, `cargo test --all-targets` and `cargo doc --no-deps`. Run each changed example with `cargo run --example NAME`.
