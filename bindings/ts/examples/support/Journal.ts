/** A coding agent's authenticated outbox and its providers' separate receipts. @module */
import * as crypto from 'node:crypto'
import { type Json, type Recovery, type Result, Runtime } from 'zembed'

type Answer = { message: string } | { value: Json }
type Request = { input: Json; operationId: string }
type Receipt = { answer: Answer; operationId: string }
type Service = {
  execute(request: Request): Promise<Receipt>
  lookup(request: Request): Promise<Receipt | null>
}

/** Supply source only when creating a run. Resume by identity, even after a lost commit reply. */
export type Run = {
  /** Immutable repository revision. */
  base: string
  /** Unique within the tenant. Never recycle a run ID. */
  id: string
  /** Separate authenticated connections to the model and test runner. */
  services: Record<'ci.test' | 'model.edit', Service>
  /** Initial contents of the file under repair. */
  source?: string
  /** Built-in SQLite store with a tenant key outside the database. */
  store: Runtime.Store
  /** Authenticated tenant identity. */
  tenant: string
}

type Wait = { checkpoint: string; id: number; name: keyof Run['services']; request: Request }
type Stop =
  | { checkpoint: Uint8Array; id: number; input: Json; name: Wait['name'] }
  | { result: Result }
type State = { base: string } & (
  | { wait: Wait; phase: 'ready' | 'claimed' }
  | { wait: Wait; phase: 'answered'; answer: Answer }
  | { result: Result }
)

// A disconnect can follow a successful commit or send. Never turn it into a guest refusal.
function uncertain(cause: unknown): never {
  if (cause instanceof Runtime.HostError) throw cause
  throw Object.assign(new Runtime.HostError('uncertain'), { cause })
}

// Only the token returned by a new exchange authorizes a send. A replayed proposal
// might belong to a concurrent worker, even when every byte matches.
async function open<T>(store: Runtime.Store, scope: readonly string[]) {
  if (store.key.length !== 32 || scope.some((name) => !name)) throw new Runtime.HostError('denied')
  const id = JSON.stringify(['repair', ...scope])
  // The SQLite adapter increments the token by one per commit. A valid old head under a
  // newer token must not authorize a second send. Protect the database from whole-file rollback.
  const mac = (digest: Uint8Array, generation: string) =>
    crypto
      .createHmac('sha256', store.key)
      .update(JSON.stringify(['v1', id, generation]))
      .update(digest)
      .digest()
  const current = await store.load(id)
  let token = current?.token ?? null

  async function read(): Promise<T | undefined> {
    if (!current) return undefined
    const { head } = current
    const digest = head.subarray(0, 32)
    if (
      head.length !== 64 ||
      !crypto.timingSafeEqual(mac(digest, current.token), head.subarray(32))
    )
      throw new Runtime.HostError('corrupt')
    const data = await store.readBlock({ digest, id })
    if (!crypto.timingSafeEqual(digest, crypto.createHash('sha256').update(data).digest()))
      throw new Runtime.HostError('corrupt')
    return JSON.parse(Buffer.from(data).toString('utf8')) as T
  }

  async function commit(value: T) {
    const data = Buffer.from(JSON.stringify(value))
    if (data.length > 32 << 20) throw new Runtime.HostError('limit')
    const digest = crypto.createHash('sha256').update(data).digest()
    const generation = String(Number(token) + 1)
    const head = Buffer.concat([digest, mac(digest, generation)])
    const result = await store
      .compareExchange({
        blocks: [{ data, digest }],
        expected: token,
        head,
        id,
      })
      .catch(uncertain)
    if (result.status === 'uncertain') throw new Runtime.HostError('uncertain')
    if (result.status !== 'stored') throw new Runtime.HostError('ownership-lost')
    if (result.token !== generation) throw new Runtime.HostError('unsupported')
    token = result.token
  }

  return { commit, id, value: await read() }
}

/** Run on the provider with its own store. A lost outcome never permits another execution. */
export function service(
  store: Runtime.Store,
  perform: (request: Request) => Promise<Answer>,
): Service {
  async function receipt(request: Request) {
    const record = await open<{ input: Json; answer?: Answer }>(store, [
      'provider',
      request.operationId,
    ])
    if (record.value && JSON.stringify(record.value.input) !== JSON.stringify(request.input))
      throw new Runtime.HostError('mismatch')
    return record
  }
  return {
    async execute(request) {
      const { operationId } = request
      const record = await receipt(request)
      if (record.value?.answer) return { answer: record.value.answer, operationId }
      if (record.value) throw new Runtime.HostError('uncertain')
      const input = structuredClone(request.input)
      await record.commit({ input })
      const answer = await perform(request)
      await record.commit({ answer, input })
      return { answer, operationId }
    },
    async lookup(request) {
      const { value } = await receipt(request)
      return value?.answer ? { answer: value.answer, operationId: request.operationId } : null
    },
  }
}

/** Publish each wait before claiming it, each reply before delivery and the result before return. */
export async function drive(
  run: Run,
  advance: (saved?: Recovery) => Promise<Stop>,
): Promise<Result> {
  const record = await open<State>(run.store, ['brain', run.tenant, run.id])
  let state = record.value
  if (!state && run.source === undefined) throw new Runtime.HostError('not-found')
  if (state && run.source !== undefined) throw new Runtime.HostError('already-exists')
  // The base is part of the signed job, not a second namespace that can restart the same ID.
  if (state && state.base !== run.base) throw new Runtime.HostError('mismatch')
  // One initial test, three proposals and three retests precede the terminal result.
  for (let pass = 0; pass < 8; pass++) {
    if (state && 'result' in state) return state.result
    if (!state || state.phase === 'answered') {
      const stop = await advance(
        state && {
          checkpoint: Buffer.from(state.wait.checkpoint, 'base64'),
          replies: [{ ...state.answer, id: state.wait.id }],
        },
      )
      if ('result' in stop) {
        await record.commit({ base: run.base, result: stop.result })
        return stop.result
      }
      const { id, input, name } = stop
      const operationId = crypto
        .createHmac('sha256', run.store.key)
        .update(JSON.stringify([record.id, run.base, id, name, input]))
        .digest('hex')
      const checkpoint = Buffer.from(stop.checkpoint).toString('base64')
      const wait = { checkpoint, id, name, request: { input, operationId } }
      state = { base: run.base, phase: 'ready', wait }
      await record.commit(state)
    }
    const wait: Wait = state.wait
    const provider = run.services[wait.name]
    const send = state.phase === 'ready'
    if (send) await record.commit({ base: run.base, phase: 'claimed', wait })
    const request = structuredClone(wait.request)
    const reply = await (send ? provider.execute(request) : provider.lookup(request)).catch(
      uncertain,
    )
    if (!reply) throw new Runtime.HostError('uncertain')
    if (reply.operationId !== wait.request.operationId) throw new Runtime.HostError('mismatch')
    const { answer } = reply
    if (
      !answer ||
      typeof answer !== 'object' ||
      Object.keys(answer).length !== 1 ||
      !(
        ('value' in answer && answer.value !== undefined) ||
        ('message' in answer && typeof answer.message === 'string')
      )
    )
      throw new Runtime.HostError('mismatch')
    state = { answer, base: run.base, phase: 'answered', wait }
    await record.commit(state)
  }
  throw new Runtime.HostError('limit')
}
