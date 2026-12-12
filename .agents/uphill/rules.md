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

## Style

- Keep each function to 70 physical lines or fewer, including its signature.
- Keep each line to 100 columns or fewer.
- Write each comment as a sentence that starts with a capital letter and ends with a full stop or a colon.
- Name files in `snake_case`.
- Start each GitHub workflow with `name` and `on`, then list its other top-level keys in alphabetical order.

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
- Do not use emoji in prose.

## Testing

- Write no unit tests. Test through a host: a jsdiff case, a module graph, test262, an example, or the simulation (AGENTS.md, Testing).

## Correctness

- Keep each file parseable without syntax recovery.
- Do not write a function that calls itself. Use a loop with a bound that a reader can check.
- Use explicitly sized integers in Rust and Zig, such as `u32`, not `usize`.
- Assert preconditions, postconditions, and invariants, with at least two assertions per function on average. At least 2.
- Check one condition in each assertion: `assert(a); assert(b);`, not `assert(a and b)`.

## Configuration

- Declare no runtime dependencies in a manifest.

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
