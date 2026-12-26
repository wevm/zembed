/** Register embedded tools without starting a cell. @module */
import { type Exec, HostError, type Result } from '../Runtime.js'
import type { CellOptions, Json } from '../Cell.js'
import type { Backend, Files } from '../Files.js'

/** One action can call other actions only while its caller remains active. */
export type Invocation = {
  /** Sequence within this invocation tree. */
  readonly id: number
  /**
   * The stable operation ID: the run's `id`, the call number of each enclosing call from the
   * root, then this call's number, joined by `/`. A replay, a restored checkpoint and a takeover
   * issue the same ID, so an effect keyed by it runs once. The action's own calls extend it.
   * Empty for a direct host call.
   */
  readonly operationId: string
  /** Scoped actions without owner or session methods. */
  readonly runtime: {
    /** Run a fresh guest within the caller's grants, limits and lifetime. */
    readonly js: {
      /** Return a fresh execution receipt without exposing session controls. */
      exec(source: string, options?: Exec): Promise<Result>
    }
    /** Scoped operations on the caller's private volume. */
    readonly fs: Files
  } & Readonly<Record<string, Readonly<Record<string, (input?: Json) => Promise<Json>>>>>
  /** Aborts when the caller stops or the action returns. */
  readonly signal: AbortSignal
}

type Handler = { run(input: Json, context: Invocation): Json | Promise<Json> }['run']

/**
 * One action: a handler, or a handler with its description and input schema. The schema
 * parses the guest's argument before `run` sees it.
 */
export type Action = Handler | Definition

/** An action with the description and schema that `Runtime.declarations` reads. */
export type Definition = {
  /** The doc comment above the action's declaration. */
  readonly description?: string | undefined
  /** Parses the guest's argument. A synchronous tool needs a synchronous schema. */
  readonly input?: StandardSchema | undefined
  /** Runs with the parsed input. */
  readonly run: Handler
}

/** A named set of actions. Handlers must validate guest arguments before use. */
export type Tool = {
  /** Actions share the tool's grant. */
  readonly actions: Readonly<Record<string, Action>>
  /** Unique namespace on the runtime. */
  readonly name: string
  /**
   * Guests call each action without `await` and read its value at once. A handler must
   * return a JSON value, not a promise. Guests need the `web` or `node` library.
   * @default false
   */
  readonly sync?: boolean | undefined
}

/**
 * Capture a tool without granting host resources to its callers. Each action is a handler or
 * a `{ description, input, run }` object. `run` receives the output of its `input` schema. A
 * mismatch rejects the call with the schema's issues, each after its path, such as
 * `units: Invalid input: expected int, received number`. `Runtime.declarations` writes the
 * description as a doc comment and the schema's Standard JSON Schema as the input's type.
 * @example
 * ```ts
 * import { Runtime } from 'zembed'
 * import { tool } from 'zembed/tools'
 * import { z } from 'zod'
 * const market = tool({
 *   name: 'market',
 *   actions: {
 *     price: () => 21,
 *     quote: {
 *       description: 'Returns the price of `units` units.',
 *       input: z.number().int(),
 *       run: (units) => units * 21,
 *     },
 *   },
 * })
 * await using runtime = await Runtime.create({ tools: [market] })
 * await runtime.market.quote(2)
 * ```
 */
export function tool<const name extends string, const schemas, const shapes>(
  options: tool.Options<name, schemas, shapes>,
): tool.ReturnType<name, shapes> {
  return Object.freeze({ ...options, actions: Object.freeze({ ...options.actions }) })
}

/** Typed tool options. */
export declare namespace tool {
  /**
   * Each action's schema types its `run` input, and each action keeps its own type for the
   * runtime's methods. Both maps share the action names.
   */
  type Actions<schemas, shapes> = {
    readonly [key in keyof schemas]:
      | { run(input: Json, context: Invocation): unknown }['run']
      | {
          readonly description?: string | undefined
          readonly input?: schemas[key]
          readonly run: (
            input: schemas[key] extends StandardSchema ? StandardSchema.Output<schemas[key]> : Json,
            context: Invocation,
          ) => unknown
        }
  } & { readonly [key in keyof shapes]: shapes[key] }
  /** A tool's name, actions and mode. */
  type Options<name extends string, schemas, shapes> = {
    /** Actions share the tool's grant. */
    readonly actions: Actions<schemas, shapes>
    /** Unique namespace on the runtime. */
    readonly name: name
    /** Guests call each action without `await`. @default false */
    readonly sync?: boolean | undefined
  }
  /** The tool with each action as written. */
  type ReturnType<name extends string, shapes> = {
    /** Actions share the tool's grant. */
    readonly actions: shapes
    /** Unique namespace on the runtime. */
    readonly name: name
    /** Guests call each action without `await`. */
    readonly sync?: boolean | undefined
  }
}

/**
 * A Standard Schema, such as a Zod, Valibot or ArkType schema. See https://standardschema.dev.
 */
export type StandardSchema<input = unknown, output = input> = {
  /** The Standard Schema interface, version 1. */
  readonly '~standard': {
    /**
     * Standard JSON Schema, which Zod 4.2+, ArkType and Valibot implement. `declarations`
     * renders the input's JSON Schema as its type.
     */
    readonly jsonSchema?:
      | {
          /** The JSON Schema of the type the schema accepts. */
          readonly input: (options: { readonly target: string }) => Record<string, unknown>
        }
      | undefined
    /** Inferred types. Only the type checker reads them. */
    readonly types?: { readonly input: input; readonly output: output } | undefined
    /** Validate a value and return its output or its issues. */
    readonly validate: (
      value: unknown,
    ) => StandardSchema.Result<output> | Promise<StandardSchema.Result<output>>
    /** Library name. */
    readonly vendor: string
    /** Interface version. */
    readonly version: 1
  }
}

/** Standard Schema results. */
export declare namespace StandardSchema {
  /** A parsed value, or the issues that rejected it. */
  type Result<output> =
    | { readonly issues?: undefined; readonly value: output }
    | {
        readonly issues: readonly {
          readonly message: string
          readonly path?: readonly (PropertyKey | { readonly key: PropertyKey })[] | undefined
        }[]
      }
  /** The type a schema accepts. */
  type Input<schema extends StandardSchema> = NonNullable<schema['~standard']['types']>['input']
  /** The type a schema returns. */
  type Output<schema extends StandardSchema> = NonNullable<schema['~standard']['types']>['output']
}

/** The private filesystem requires no interpreter. */
export type Filesystem = {
  /**
   * Host storage in place of the private tree. Creation rejects a backend with a store,
   * since edits through a backend keep no receipts.
   */
  readonly backend?: Backend | undefined
  /** Absolute guest path where the backend appears. Requires `backend`. @default '/work' */
  readonly root?: string | undefined
  /**
   * Backends by absolute guest path, beside the private `/work` tree. A path reaches the
   * mount whose path is its longest whole-segment prefix, so `/repo` never serves `/repo2`.
   * A rename or link across mounts fails with `EXDEV`, and removing or moving a mount point
   * fails with `EBUSY`. Creation rejects `mounts` with `backend` or a store.
   */
  readonly mounts?: Readonly<Record<string, Backend>> | undefined
  /** Optional precompiled core module for a runtime without JavaScript. */
  readonly module?: WebAssembly.Module
  /** Direct workspace namespace. */
  readonly name: 'fs'
}

/**
 * Expose private files to the harness. Guests can read and write text within their grants.
 * @example
 * ```ts
 * import { Runtime } from 'zembed/lite'
 * import { fs } from 'zembed/tools'
 * await using runtime = await Runtime.create({ tools: [fs()] })
 * await runtime.fs.writeText({ path: 'log', text: 'ready' })
 * ```
 */
export function fs(options: fs.Options = {}): Filesystem {
  if (
    !options ||
    typeof options !== 'object' ||
    Array.isArray(options) ||
    Object.keys(options).some(
      (key) => key !== 'backend' && key !== 'module' && key !== 'mounts' && key !== 'root',
    )
  )
    throw new HostError('unsupported')
  return Object.freeze({ ...options, name: 'fs' })
}

/** Filesystem registration. */
export declare namespace fs {
  /** Supply host storage or a precompiled module instead of the bundled file. */
  type Options = Pick<Filesystem, 'backend' | 'module' | 'mounts' | 'root'>
}

/** The embedded shell and its utilities. */
export type Shell = {
  /** Shell namespace. */
  readonly name: 'sh'
}

/**
 * Install the shell and its utilities, such as `sort`, `grep`, `sed`, `awk` and `jq`. A script
 * reaches files with `fs` in its view, runs `python3` with `python()`, calls a custom tool by its
 * name, as `market.price ACME`, and fetches with `curl` under `network()`. With a store, a
 * script's edits commit in one swap before its result or wait reaches the host.
 * @example
 * ```ts
 * import { Runtime } from 'zembed'
 * import { sh } from 'zembed/tools'
 * await using runtime = await Runtime.create({ tools: [sh()] })
 * await runtime.sh.exec('printf 21 | wc -c')
 * ```
 */
export function sh(): Shell {
  return Object.freeze({ name: 'sh' })
}

/** The embedded Python interpreter. */
export type Python = {
  /** Python namespace. */
  readonly name: 'py'
}

/**
 * Install Python. `open` and `os` reach files with `fs` in its view, through the files the
 * host, JavaScript and the shell see. A source calls a custom tool as `tools.market.price("ACME")`
 * and fetches with `urllib.request` under `network()`. Guests run it through `tools.py.exec`.
 * With a store, a source's edits commit as the shell's do.
 * @example
 * ```ts
 * import { Runtime } from 'zembed'
 * import { python } from 'zembed/tools'
 * await using runtime = await Runtime.create({ tools: [python()] })
 * await runtime.py.exec('print(6 * 7)')
 * ```
 */
export function python(): Python {
  return Object.freeze({ name: 'py' })
}

/** The guest's `search` over the custom tools of each run's view. */
export type Search = {
  /** Guest name, which `scope({ tools })` can drop. */
  readonly name: 'search'
}

/**
 * Give guests `search`, which ranks the custom tool actions of a run's view for a query, as
 * OpenCode's Code Mode searches its catalog. A harness can declare a few tools to its model and
 * let scripts find the rest. A custom tool named `search` beside it throws `unsupported`.
 * @example
 * ```ts
 * import { Runtime } from 'zembed'
 * import { search, tool } from 'zembed/tools'
 * await using runtime = await Runtime.create({
 *   tools: [tool({ actions: { post: () => 'sent' }, name: 'slack' }), search()],
 * })
 * await runtime.js.exec('return (await search("post")).items[0].path')
 * ```
 */
export function search(): Search {
  return Object.freeze({ name: 'search' })
}

/**
 * Send one HTTPS request and return its response without following redirects. The runtime
 * builds each `Request` with `redirect: 'manual'` and `credentials: 'omit'`, so `fetch` fits.
 */
export type Transport = (request: Request) => Promise<Response>

/** Guest `fetch` through one explicit transport. */
export type Network = {
  /** Guest namespace, which `scope({ tools })` can drop. */
  readonly name: 'net'
  /** The only way a request leaves the runtime. */
  readonly transport: Transport
}

/**
 * Let guests reach the hosts in `permissions.net` through `transport`: JavaScript's `fetch`,
 * the shell's `curl` and Python's `urllib.request`. The runtime checks each hop, including every
 * redirect, before the transport sees it. `fetch` requires the `web` or `node` library.
 * @example
 * ```ts
 * import { Runtime } from 'zembed'
 * import { javascript, network } from 'zembed/tools'
 * await using runtime = await Runtime.create({
 *   permissions: { net: ['api.example.org'] },
 *   tools: [javascript({ lib: ['web'] }), network({ transport: fetch })],
 * })
 * await runtime.js.exec('text(await (await fetch("https://api.example.org/price")).text())')
 * ```
 */
export function network(options: network.Options): Network {
  if (
    !options ||
    typeof options !== 'object' ||
    Object.keys(options).some((key) => key !== 'transport') ||
    typeof options.transport !== 'function'
  )
    throw new HostError('unsupported')
  return Object.freeze({ name: 'net', transport: options.transport })
}

/** Network registration. */
export declare namespace network {
  /** The transport that sends each checked hop. */
  type Options = Pick<Network, 'transport'>
}

/** A JavaScript image and its cell policy. */
export type JavaScript = {
  /** Image, locales and policy for the owner's manual cells and sessions. */
  readonly cells: javascript.Options
  /** Interpreter namespace. */
  readonly name: 'js'
}

/**
 * Install the built-in JavaScript interpreter. Unsupported image options throw `Runtime.HostError`.
 * @example
 * ```ts
 * // Run without host tools.
 * import { Runtime } from 'zembed'
 * import { javascript } from 'zembed/tools'
 *
 * await using runtime = await Runtime.create({ tools: [javascript()] })
 * await runtime.js.exec('text(6 * 7)')
 * ```
 */
export function javascript(options: javascript.Options = {}): JavaScript {
  if (
    !options ||
    typeof options !== 'object' ||
    Array.isArray(options) ||
    Object.keys(options).some(
      (key) => !['image', 'lib', 'limits', 'locales', 'module', 'typescript'].includes(key),
    ) ||
    (options.typescript !== undefined && typeof options.typescript !== 'boolean') ||
    !locales(options.locales)
  )
    throw new HostError('unsupported')
  return Object.freeze({ cells: { ...options }, name: 'js' })
}

/** Whether `input` is absent or a plain record of non-empty tags to bytes. */
function locales(input: unknown) {
  if (input === undefined) return true
  if (!input || typeof input !== 'object' || Array.isArray(input)) return false
  return Object.entries(input).every(([tag, data]) => tag && data instanceof Uint8Array)
}

/** Registration options. */
export declare namespace javascript {
  /** Select the guest image, syntax and locales. */
  type Options = CellOptions & {
    /**
     * Intl locale files beyond English, keyed by the tag each file's header names, such as
     * `{ de: await readFile(new URL(import.meta.resolve('zembed/intl/de.zint'))) }`. The
     * runtime copies each file into its module's memory once. A locale without a file formats
     * in English. `Runtime.create` throws `invalid-locale` for a damaged file, a file of
     * another tag or a tag given twice. Snapshots bind each tag and SHA-256, so a restore with
     * other, missing or extra files throws `stale-snapshot`, whose message names the tag,
     * such as `locale de differs`. Only `lib: ['esnext.intl']` formats with them. The native
     * SDKs also name every embedded locale at once (`locales.builtin`). The Wasm modules embed
     * English alone, so this package takes files only, and a snapshot taken with the native
     * shortcut restores here once all 59 files are supplied.
     */
    locales?: Readonly<Record<string, Uint8Array>>
  }
}
