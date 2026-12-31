# Rust host

Follow the [host contract](../../AGENTS.md#host-apis) and the [Rust pack rules](../../.agents/uphill/rules.md).

- **Boundary.** Keep raw handles and foreign calls in `src/native.rs` behind safe operations. Match `include/zembed.h` widths, ownership and status codes. Document each necessary unsafe block with `// SAFETY:` and the lifetime, bounds and aliasing guarantees that justify it.
- **Ownership.** Give each native handle one owner and release it through `Drop`. Tie borrowed reports to the cell borrow. Copy snapshots into independent storage. Check lengths before conversion. Return typed errors on invalid input.
- **Layout.** Keep each module's integration tests beside it in `src/<module>.test.rs`, as TypeScript keeps `Runtime.test.ts`. Register each file as a `[[test]]` crate in `Cargo.toml`. Use only the public crate, never a `mod` in `lib.rs` or `#[cfg(test)]`. Share helpers through `src/support.test.rs`.
- **Tests.** Drive real native cells through the public crate. Compare the complete result with `assert_eq!` or reviewed inline snapshots. Match specific error variants. Include restoration with outstanding calls.
- **Coverage.** Run `cargo llvm-cov --locked --all-targets --features node --summary-only --ignore-filename-regex '\.test\.rs$'` from the root. Keep regions, functions and lines above 91%.
- **Checks.** Put `blood`, Zig 0.17.1 and LLVM 22 on `PATH`, since `build.rs` runs `blood/tools/host.sh`. From `bindings/rust`, run `cargo fmt --check`, `cargo clippy --all-targets -- -D warnings`, `cargo test --all-targets` and `cargo doc --no-deps`. Run each changed example with `cargo run --example NAME`.
