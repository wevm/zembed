/** Register embedded tools without starting a cell. @module */
import * as Errors from '../Errors.js'
import { type Exec, HostError, type Result } from '../Sandbox.js'
import type { CellOptions, Json } from '../Cell.js'
import type { Backend, Files } from '../Files.js'

/** One action can call other actions only while its caller remains active. */
export type Invocation = {
  /** Sequence within this invocation tree. */
  readonly id: number
  /** Scoped actions without owner or session methods. */
  readonly sandbox: {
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

/** A named set of actions. Handlers must validate guest arguments before use. */
export type Tool = {
  /** Actions share the tool's grant. */
  readonly actions: Readonly<Record<string, Handler>>
  /** Unique namespace on the sandbox. */
  readonly name: string
  /**
   * Guests call each action without `await` and read its value at once. A handler must
   * return a JSON value, not a promise. Guests need the `web` or `node` library.
   * @default false
   */
  readonly sync?: boolean | undefined
}

/**
 * Capture a tool without granting host resources to its callers.
 * @example
 * ```ts
 * import { Sandbox } from 'zembed'
 * import { tool } from 'zembed/tools'
 * const market = tool({ name: 'market', actions: { price: () => 21 } })
 * await using sandbox = await Sandbox.create({ tools: [market] })
 * await sandbox.market.price()
 * ```
 */
export function tool<const P extends Tool>(options: P): P {
  return Object.freeze({ ...options, actions: Object.freeze({ ...options.actions }) })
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

/** A handler from `action`, with the description and schema `Sandbox.declarations` reads. */
export type Action<input = Json, result extends Json = Json> = ((
  input: input,
  context: Invocation,
) => result | Promise<result>) & {
  /** The doc comment above the action's declaration. */
  readonly description?: string
  /** The schema that parses the guest's argument. */
  readonly input?: StandardSchema
}

/**
 * Give an action an input schema, a description, or both. The schema parses the guest's
 * argument before `run` sees it. A mismatch rejects the call with the schema's issues, each
 * after its path, such as `units: Invalid input: expected int, received number`. A synchronous
 * tool needs a schema that validates synchronously. `Sandbox.declarations` writes the
 * description as a doc comment and the schema's Standard JSON Schema as the input's type.
 * @example
 * ```ts
 * import { Sandbox } from 'zembed'
 * import { action, tool } from 'zembed/tools'
 * import { z } from 'zod'
 * const quote = action({
 *   description: 'Returns the price of `units` units.',
 *   input: z.number().int(),
 *   run: (units) => units * 21,
 * })
 * await using sandbox = await Sandbox.create({ tools: [tool({ name: 'market', actions: { quote } })] })
 * await sandbox.market.quote(2)
 * ```
 */
export function action<const schema extends StandardSchema, result extends Json>(
  options: action.Options<schema, result>,
): Action<StandardSchema.Input<schema>, result>
export function action<result extends Json>(options: action.Described<result>): Action<Json, result>
export function action(options: action.Options<StandardSchema, Json> | action.Described<Json>) {
  const { description } = options
  if (description !== undefined && typeof description !== 'string')
    throw new HostError('unsupported')
  const handler =
    'input' in options
      ? parsed(options)
      : (input: Json, context: Invocation) => options.run(input, context)
  return Object.freeze(
    Object.assign(handler, {
      ...(description !== undefined && { description }),
      ...('input' in options && { input: options.input }),
    }),
  )
}

function parsed(options: action.Options<StandardSchema, Json>) {
  const { input: schema, run } = options
  const finish = (parsed: StandardSchema.Result<unknown>, context: Invocation) => {
    if (parsed.issues) {
      const issues = parsed.issues.map((issue) => {
        const path = (issue.path ?? [])
          .map((part) => String(typeof part === 'object' ? part.key : part))
          .join('.')
        return path ? `${path}: ${issue.message}` : issue.message
      })
      throw new Errors.ActionError(issues.join(', '))
    }
    return run(parsed.value, context)
  }
  return (input: unknown, context: Invocation) => {
    const parsed = schema['~standard'].validate(input)
    if (parsed instanceof Promise) return parsed.then((result) => finish(result, context))
    return finish(parsed, context)
  }
}

/** Typed action options. */
export declare namespace action {
  /** A description for a handler that reads the guest's argument as JSON. */
  type Described<result extends Json> = {
    /** The doc comment above the action's declaration. */
    readonly description: string
    /** Runs with the guest's argument. */
    readonly run: (input: Json, context: Invocation) => result | Promise<result>
  }
  /** The input schema and the handler that receives its output. */
  type Options<schema extends StandardSchema, result extends Json> = {
    /** The doc comment above the action's declaration. */
    readonly description?: string
    /** Parses the guest's argument. */
    readonly input: schema
    /** Runs with the parsed input. */
    readonly run: (
      input: StandardSchema.Output<schema>,
      context: Invocation,
    ) => result | Promise<result>
  }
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
  /** Optional precompiled zembed-fs.wasm, or zembed-store.wasm with a store. */
  readonly module?: WebAssembly.Module
  /** Direct workspace namespace. */
  readonly name: 'fs'
}

/**
 * Expose private files to the harness. Guests can read and write text within their grants.
 * @example
 * ```ts
 * import { Sandbox } from 'zembed/lite'
 * import { fs } from 'zembed/tools'
 * await using sandbox = await Sandbox.create({ tools: [fs()] })
 * await sandbox.fs.writeText({ path: 'log', text: 'ready' })
 * ```
 */
export function fs(options: fs.Options = {}): Filesystem {
  if (
    !options ||
    typeof options !== 'object' ||
    Array.isArray(options) ||
    Object.keys(options).some((key) => key !== 'backend' && key !== 'module' && key !== 'root')
  )
    throw new HostError('unsupported')
  return Object.freeze({ ...options, name: 'fs' })
}

/** Filesystem registration. */
export declare namespace fs {
  /** Supply host storage or a precompiled module instead of the bundled file. */
  type Options = Pick<Filesystem, 'backend' | 'module' | 'root'>
}

/** The embedded shell and its utilities. */
export type Shell = {
  /** Shell namespace. */
  readonly name: 'sh'
}

/**
 * Install the shell and its utilities, such as `sort`, `grep`, `sed`, `awk` and `jq`. A script
 * reaches files only with `fs` in its view and never runs a host program. Creation rejects
 * `sh` with a store.
 * @example
 * ```ts
 * import { Sandbox } from 'zembed'
 * import { sh } from 'zembed/tools'
 * await using sandbox = await Sandbox.create({ tools: [sh()] })
 * await sandbox.sh.exec('printf 21 | wc -c')
 * ```
 */
export function sh(): Shell {
  return Object.freeze({ name: 'sh' })
}

/**
 * Send one HTTPS request and return its response without following redirects. The sandbox
 * builds each `Request` with `redirect: 'manual'` and `credentials: 'omit'`, so `fetch` fits.
 */
export type Transport = (request: Request) => Promise<Response>

/** Guest `fetch` through one explicit transport. */
export type Network = {
  /** Guest namespace, which `scope({ tools })` can drop. */
  readonly name: 'net'
  /** The only way a request leaves the sandbox. */
  readonly transport: Transport
}

/**
 * Let guest `fetch` reach the hosts in `permissions.net` through `transport`. The sandbox
 * checks each hop, including every redirect, before the transport sees it. Requires the
 * `web` or `node` library.
 * @example
 * ```ts
 * import { Sandbox } from 'zembed'
 * import { javascript, network } from 'zembed/tools'
 * await using sandbox = await Sandbox.create({
 *   permissions: { net: ['api.example.org'] },
 *   tools: [javascript({ lib: ['web'] }), network({ transport: fetch })],
 * })
 * await sandbox.js.exec('text(await (await fetch("https://api.example.org/price")).text())')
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
  /** Image and policy for the owner's manual cells and sessions. */
  readonly cells: CellOptions
  /** Interpreter namespace. */
  readonly name: 'js'
}

/**
 * Install the built-in JavaScript interpreter. Unsupported image options throw `Sandbox.HostError`.
 * @example
 * ```ts
 * // Run without host tools.
 * import { Sandbox } from 'zembed'
 * import { javascript } from 'zembed/tools'
 *
 * await using sandbox = await Sandbox.create({ tools: [javascript()] })
 * await sandbox.js.exec('text(6 * 7)')
 * ```
 */
export function javascript(options: javascript.Options = {}): JavaScript {
  if (
    !options ||
    typeof options !== 'object' ||
    Array.isArray(options) ||
    Object.keys(options).some(
      (key) => !['image', 'lib', 'limits', 'module', 'typescript'].includes(key),
    ) ||
    (options.typescript !== undefined && typeof options.typescript !== 'boolean')
  )
    throw new HostError('unsupported')
  return Object.freeze({ cells: { ...options }, name: 'js' })
}

/** Registration options. */
export declare namespace javascript {
  /** Select the guest image and syntax. */
  type Options = CellOptions
}
