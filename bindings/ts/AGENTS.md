# TypeScript host

Follow the [host contract](../../AGENTS.md#host-apis) and the [Uphill rules](../../.agents/uphill/rules.md). These rules cover the package, scripts, tests and examples, not the guest programs the cell runs.

## Runtime

- **Boundary.** Keep the wasm bridge under `src/internal/`. Copy inputs, call exports, check statuses and copy outputs before another call can invalidate them. Refresh views after memory growth. Never reenter wasm from an import.
- **Ownership.** Create the runtime with `Runtime.create`. Keep handles, listeners, caches and mutable state private to their owner. Release handles on success, error and cancellation. In Wasm imports, read exports through the owner. Capturing exports directly can keep linear memory alive after `close`. Test two cells on one runtime.
- **Capabilities.** Use web platform types and narrow host contracts. Inject tools, modules and host policy through options. Keep application tools and UI text out of the library. Derive limits from the engine or host options.
- **Portability.** Keep Node imports out of the portable entrypoint. Resolve bundled wasm relative to `import.meta.url`. Isolate filesystem access behind a host check and support a host-supplied module. Keep imports free of registration and I/O.
- **Effects.** Await or return every promise. Explain any deliberate `void` at the call. Use `Promise.all` for independent work only. Preserve event order, call ids and cancellation reasons. Never expose secrets in errors or events.

## Public surface

- **Modules.** Give each concept a PascalCase module under `src/`. Export modules as namespaces from `src/index.ts`. Keep internal helpers private. Use named imports for types and leaf helpers. Use `.js` for relative NodeNext library imports.
- **Actions.** Use functions and plain data. Bind actions to instances with closures, not `this`. Put shared behavior in one function with the instance first. Use `options` for the remaining inputs. Preserve positional signatures only where the external protocol requires them.
- **Types.** Group overloads with a type-only `declare namespace` for `Options`, `ReturnType` and `ErrorType` as needed. Keep shared domain types with their owner. Use `const` generics to preserve literals and tuples through public callbacks.
- **Narrowing.** Model lifecycle states as discriminated unions. Validate external values before narrowing. Check indexed reads. Add `| undefined` to optional fields only when explicit `undefined` is valid. Keep strict, erasable TypeScript.
- **Errors.** Keep typed errors beside the code that throws them. Name each class for its module, for example `Runtime.HostError`. Distinguish a guest exception from a host failure. Preserve causes.
- **Names.** Use camelCase for public fields and kebab-case for string variants. Preserve identifiers and protocol spellings on the wire. Translate at the boundary.
- **Order.** Alphabetize imports, exports, type fields, unordered properties and independent declarations. Preserve execution, tuple and wire order. Separate setup, guards, derivation, effects and returns with one blank line.
- **TSDoc.** Document inputs, outputs, effects, defaults with `@default`, and errors on the owning declaration. Give each exported function a runnable `ts` example through `zembed`. Keep documentation with declarations during sorting.

## Checks

- **Build.** Build all three libraries with the [host commands](../../AGENTS.md#host-apis). `pnpm build:wasm` stages the eighteen runtime core modules that `blood/tools/host.sh` builds, or those of the folder in `ZEMBED_CORE_WASM`.
- **Tests.** Drive real wasm through `zembed`, never private helpers or stubs. Group complete flows by public action in `src/Module.test.ts` with Vitest globals. Use `toStrictEqual` on the whole result or reviewed inline snapshots. Bound waits by observable events and clean up real resources on failure.
- **Inference.** Add `src/Module.test-d.ts` beside a changed public generic or narrowing contract. Import public entrypoints and check positive cases with `expectTypeOf` and negative cases with `@ts-expect-error`.
- **Gate.** Run `pnpm check`, `pnpm check:types`, `pnpm test:coverage`, `pnpm build` and `pnpm example`. Use Vite Plus for formatting and lint, not Prettier. Keep scripts in TypeScript and run them directly with Node.
- **Package.** Keep zero runtime dependencies. Put dev versions in `pnpm-workspace.yaml`. For distribution changes, inspect `pnpm pack` and run the public examples against the tarball. Include all Wasm assets and declarations. Exclude tests, type fixtures and generated coverage.
