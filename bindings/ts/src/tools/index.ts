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

/**
 * Give an action an input schema. The schema parses the guest's argument before `run` sees
 * it. A mismatch rejects the call with the schema's issues, each after its path, such as
 * `units: Invalid input: expected int, received number`. A synchronous tool needs a schema
 * that validates synchronously.
 * @example
 * ```ts
 * import { Sandbox } from 'zembed'
 * import { action, tool } from 'zembed/tools'
 * import { z } from 'zod'
 * const quote = action({ input: z.number().int(), run: (units) => units * 21 })
 * await using sandbox = await Sandbox.create({ tools: [tool({ name: 'market', actions: { quote } })] })
 * await sandbox.market.quote(2)
 * ```
 */
export function action<const schema extends StandardSchema, result extends Json>(
  options: action.Options<schema, result>,
): (input: StandardSchema.Input<schema>, context: Invocation) => result | Promise<result> {
  const { input: schema, run } = options
  const finish = (
    parsed: StandardSchema.Result<StandardSchema.Output<schema>>,
    context: Invocation,
  ) => {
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
  return (input, context) => {
    const parsed = schema['~standard'].validate(input)
    if (parsed instanceof Promise) return parsed.then((result) => finish(result, context))
    return finish(parsed, context)
  }
}

/** Typed action options. */
export declare namespace action {
  /** The input schema and the handler that receives its output. */
  type Options<schema extends StandardSchema, result extends Json> = {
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
