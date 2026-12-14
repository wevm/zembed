# Rules

Uphill writes these rules from each metric's `description`. Write code that meets them. `uphill` scores each metric against its target, and `uphill --compare HEAD --compact` lists what a change made worse.

## Cells

Cells on each JavaScript engine: startup, CPU on fixed workloads, memory, nested calls, snapshots, and the wasm a page loads.

- Start a cell process at once. Restore the realm from its image and touch no memory a cell does not use. At most 2 ms.
- Keep a later cell in an open process cheap. Reuse the process's buffers instead of rebuilding them. At most 500 µs.
- Hand a nested call to the host and resume on its answer without delay. At most 50 µs.
- Run a numeric loop at the speed of the best engine. Keep dispatch and number arithmetic off the slow path. At most 250 ms.
- Call a function at the speed of the best engine. Keep frames in the host's buffers and allocate none per call. At most 11 ms.
- Parse and stringify JSON at the speed of the best engine. At most 45 ms.
- Match and replace at the speed of the best engine. Build each result string once, never by repeated concatenation. At most 12 ms.
- Join, split, and search strings at the speed of the best engine. Build each result string once. At most 21 ms.
- Fill a Map and sort its objects at the speed of the best engine. Find a key by its hash, never by a scan. At most 370 ms.
- Settle and await promises at the speed of the best engine. At most 15 ms.
- Keep an empty cell's memory small. Reserve the heap and buffers without touching them. At most 3.5 MB.
- Keep a large heap compact. Lay out each object and Map entry in as few bytes as the best engine. At most 30 MB.
- Write a small snapshot. Leave garbage out and encode the heap as compactly as the best engine. At most 600 kB.
- Thaw a snapshot and continue the cell at once. At most 8 ms.
- Keep the cell's wasm small. Link only the builtins a cell uses, and build with `wasm-opt -Oz`. At most 275 kB.

## Private filesystem

Measure warm file operations through the Zig SDK against a memory copy.

- Keep the median cost of each file operation within its budget.

## OS programs

Measure private file tools, forks, pipelines, shell commands and Python libraries at 1, 10 and 50 sessions.

- Measure elapsed time only for workloads that return the expected output.
- Measure process CPU for each workload and session count.
- Measure resident bytes with the same host and workload on each revision.
- Report the size of each measured executable or module separately.

## Benchmarks

Compare peak RSS, wall time and execution for each script, session and snapshot on native and Wasm hosts.

- Keep native elapsed time and session CPU within each workload's budget.
- Run each workload in the shipped Wasm cell within its budget. Exclude Node startup and host waits.
- Bound native time from spawn to exit, including session waits and snapshot I/O.
- Keep the peak resident memory of each native workload small.
- Bound Wasm time from spawn to exit, including Node startup, compilation and host waits.
- Keep each Wasm workload's peak resident memory small, including its Node host.

## Wasm

Count the bytes in each optimized module before compression. Cells tracks the gzip download.

- Keep the JavaScript module within its byte budget. At most 780 kB.
- Keep the module with both parsers within its byte budget. At most 796 kB.

## Correctness

- Keep each file parseable without syntax recovery.
- Do not write a function that calls itself. Use a loop with a bound that a reader can check.
- Use explicitly sized integers in Rust and Zig, such as `u32`, not `usize`.
- Assert preconditions, postconditions, and invariants, with at least two assertions per function on average. At least 2.
- Check one condition in each assertion: `assert(a); assert(b);`, not `assert(a and b)`.
- Avoid `any`. Use a precise type, validation, or narrowing (oxlint `typescript/no-explicit-any`).
- Fix every report of the project's linter with its own configuration.
- Use `crypto.getRandomValues()`, not `Math.random()` (oxlint `eslint/no-restricted-properties`).
- Do not log through `console` in files under `src/` (oxlint `eslint/no-console`).
- Fix every finding of clippy's default and pedantic lints.
- Finish each function. Leave no `todo!` or `unimplemented!` in the code.
- Encode invariants in types instead of `unwrap`, `expect`, slicing, or `panic!`. Use `get`, pattern matching, and `let` chains.
- Suppress a lint with `#[expect(lint, reason = "...")]`, never `#[allow]`.
- Write no `unsafe` code. If an exception is necessary, document each block with `// SAFETY:`.
- Mark `#[inline(always)]` only with a measured reason in an `#[expect(clippy::inline_always, reason = "...")]`.
- Never iterate a hash map to produce output. Use a `Vec`, a `BTreeMap`, or the declared order.
- Do not build `Rc<RefCell<_>>` graphs or wrap mutexes and buffers in `Rc`.
- Set clippy's `all` and `pedantic` groups and the restriction lints the conventions list in `[workspace.lints]`.
- Allow only `module_name_repetitions`, `must_use_candidate`, `similar_names`, and `too_many_lines` workspace-wide.
- Deny `unsafe_code` in the workspace lints.
- Keep the original error. Do not discard it with `map_err(|_| ...)`.
- Do not clone a value that is not used again (clippy `redundant_clone`). Move it instead.
- Return errors as typed values, not `String`, `&str`, or `Box<dyn Error>`.
- Give each channel a capacity.

## Style

- Keep each function to 70 physical lines or fewer, including its signature.
- Keep each line to 100 columns or fewer.
- Write each comment as a sentence that starts with a capital letter and ends with a full stop or a colon.
- Start each GitHub workflow with `name` and `on`, then list its other top-level keys in alphabetical order.
- Avoid enums. Use unions or `as const` objects.
- Declare shapes with `type`, not `interface` (oxlint `typescript/consistent-type-definitions`).
- Annotate arrays as `readonly T[]`. Keep an array mutable only where code mutates the binding or a function's result.
- Name the file extension in each import, so the source stays valid under NodeNext (oxlint `import/extensions`).
- Use `import type` and `export type` for type-only imports and exports.
- Name module constants in camelCase, not UPPER_CASE.
- Default option bags in the signature (`options: fn.Options = {}`), not with `options?`.
- Name option bags `options`, not `args`, `opts`, or `params`.
- Give each function at most two positional parameters, a receiver and then an options bag (oxlint `eslint/max-params`).
- Do not destructure parameters in the signature. Take each parameter whole and destructure it in the body.
- Avoid nested ternaries. Use an IIFE with early returns (oxlint `eslint/no-nested-ternary`).
- Do not annotate local variables with inline object types. Name the type above the use.
- Put a function's types in its namespace (`create.Options`), not beside it (`CreateOptions`).
- Return values directly. Do not bind a value only to return it on the next line.
- Derive a fallible value in an IIFE, not in a `let` assigned across `try` and `catch`.
- Do not write section-divider comments, such as `// ----`.
- Write output through `std::io::Write`, not `println!`, `eprintln!`, or `dbg!`.
- Do not write decorative divider comments, such as `// -----`.
- Name the unit in each `Duration::from_*` argument, such as `timeout_secs`.
- Keep the item's own name in `use` declarations. Do not rename it with `as`.
- Record values in log macros as fields, not interpolated into the message.
- Use a struct instead of a tuple of three or more types.

## Documentation

- Keep each sentence in a paragraph to 25 words or fewer.
- Keep each paragraph to about 40 words, and never more than 50.
- Keep each paragraph to six sentences or fewer.
- Use the active voice. Avoid passive phrases such as "is processed" (write-good `passive`).
- Use the short word instead of a wordy phrase, such as "to" for "in order to" (write-good `tooWordy`).
- Avoid weasel words such as "very" (write-good `weasel`).
- Write about the code, not the reader. Avoid "you", "your", and "yourself".
- Use precise verbs such as "returns" or "reports", not get, give, hand, know, say, see, or tell.
- Use the imperative, simple present, simple past, or simple future. Do not use a progressive or perfect form.
- Write "for example" and "that is" instead of "e.g.", "i.e.", and "etc.".
- Do not use semicolons in prose. Split the sentence, or use a comma, colon, or parenthesis.
- Do not use em dashes in prose. Split the sentence, or use a comma, colon, or parenthesis.
- Start each TypeScript file with a TSDoc `@module` comment that describes its responsibility. Start each Rust file with a `//!` comment that describes the module's responsibility.
- Document every export with TSDoc. Overloads share the comment on the first signature.
- Document every property of an exported type with TSDoc.
- Document every public item (rustc `missing_docs`).
- Make sure `cargo doc` builds without warnings.

## Zig testing

- Write no unit tests. Test through a host: a jsdiff case, a module graph, test262, a public binding, an example, or the simulation (AGENTS.md, Testing).

## Testing

- Test with real implementations. Do not use `vi.mock`, `vi.fn`, fake timers, stubbed globals, or mocking packages (oxlint restricted-method and restricted-import rules).
- Keep snapshots inline. Do not commit snapshot files.
- Wait for observable conditions in tests, not with `setTimeout` or `Bun.sleep` (oxlint restricted-global and restricted-property rules).
- Write one test file per module. Do not split it into `Module.context.test.ts` files.
- Put tests in each crate's `tests/` directory. Write no unit tests in `src/`.
- Do not depend on a mocking crate, such as mockall or wiremock.
- Check one condition in each assertion. Do not join two with `&&` or `||`.
- Make tests wait for a condition, not for a fixed `sleep`.
- Check which error a test receives, not only `is_err()`.

## Configuration

- Declare no runtime dependencies in a manifest.
- Declare `sideEffects` as a boolean or a file-pattern list in each named, non-private package.
- Reference dependency versions with `catalog:` in each package.json of a pnpm workspace.
- Run TypeScript scripts directly, not through `tsx` or `ts-node`.
- Keep the dependencies and scripts of each package.json in alphabetical order.
- Use edition 2024 in each package.
- Inherit the workspace's lints in each workspace member (`lints.workspace = true`).
- Take dependency versions from `[workspace.dependencies]` in each workspace member.
- Pin a version in rust-toolchain.toml, not a channel such as `stable`.
- Declare `rust-version` in the workspace.
- Set `opt-level = 3`, `lto = "fat"`, `codegen-units = 1`, and `strip = "symbols"` in the release profile.
- Add a dependency only with a stated reason. The baseline records the count without a target, so each change shows in review.

## Commits

- Start each commit header with a conventional type, such as `feat:` or `fix:`, and a subject (commitlint `type-enum`, `type-case`, `type-empty`, and `subject-empty`).
- Start each subject in lowercase (commitlint `subject-case`).
- End each subject without a period (commitlint `subject-full-stop`).
- Keep each commit header to 100 characters or fewer (commitlint `header-max-length`).
- Put a blank line before the body and the footer, and wrap them at 100 characters (commitlint `body-leading-blank`, `body-max-line-length`, and the matching footer rules).
- State the change in the subject, not the reason. Leave out "because", "so that", and "in order to".
- Open each subject with a verb in its base form, such as "add", not "adds" or "added".
- Add or edit a test source file in each `fix:` commit.
- Write each changeset as one sentence that opens with a past-tense verb, such as "Added".
- Do not commit build output, installed packages, or `.env` files.

## Architecture

- Do not let sibling modules use each other in a circle.
- Do not let the types of two modules know each other in a circle. Keep each circle of types to seven types or fewer.
- Keep a type's fields private to its module. Code outside may read a value, but not write, index, or call a method on a field.
- Give each module a narrow interface. Show seven functions or fewer, or hide more than the module shows.
- Avoid import cycles. No module may import itself through other modules (oxlint `import/no-cycle`).
- Import module-shaped files, such as `./Store.js`, as namespaces (`import * as Store`). Types and components may use named imports.
- Import Node built-ins as namespaces (`import * as fs from 'node:fs'`).
- Re-export modules as namespaces (`export * as Store`). Do not flatten them into a barrel with `export *` or `export { … } from`.
- Use static imports. Use a dynamic import only at a real runtime or bundle boundary.
- Do not import modules for their side effects, such as `import './register.js'` (oxlint `import/no-unassigned-import`).
- Use functions and plain data. Limit classes to errors and framework entrypoints.
- Set a namespaced `name` on each error class, such as `'Config.InvalidError'`.
- Use `this` only in classes. Make factories close over their state.
- Keep only constants at module scope. Do not use a module-scope `let` or an empty `Map` or `Set` cache.
- Mark items that another crate cannot reach `pub(crate)` (rustc `unreachable_pub`).
- Make sure a workspace target, compiler input, or rustfmt traversal reaches each Rust file. Delete files that nothing reaches.
