/**
 * Keep network receipts in the sandbox's store beside its private files. A hop is claimed
 * before the transport sends it and finished after the reply arrives. The Zig and Rust hosts
 * read and write the same records.
 * @module
 */
import * as Errors from '../Errors.js'
import type { Block, Store } from '../Sandbox.js'

/** The head holds 32 hash chains, so 32 SHA-256 roots fit in a 4 KiB head. */
const buckets = 32
/** Each machine journals at most this many hops. */
export const ceiling = 4096

type Head = { buckets: (string | null)[]; ceiling: number; id: string; used: number }
type Entry = { key: string; outcome: string | null; plan: string; previous: string | null }

/** One hop's saved reply. */
export type Outcome = { body: Uint8Array; location: string | null; status: number }

/** A claim either lets the hop go out once, returns the saved reply or refuses the hop. */
export type Claim =
  | { status: 'fresh' }
  | { outcome: Outcome; status: 'saved' }
  | { status: 'conflict' | 'limit' | 'uncertain' }

/** The effect a hop belongs to: the run's name, its fetch call and its hop. */
export type Effect = { hop: number; run: string; sequence: number; url: string }

/** Claim and finish hops for one machine. */
export type Journal = {
  claim(effect: Effect): Promise<Claim>
  finish(effect: Effect, outcome: Outcome): Promise<void>
}

const decoder = new TextDecoder('utf-8', { fatal: true })
const encoder = new TextEncoder()

function hex(bytes: Uint8Array) {
  return Array.from(bytes, (byte) => byte.toString(16).padStart(2, '0')).join('')
}

function binary(text: string) {
  if (text.length % 2 || /[^0-9a-f]/.test(text)) throw new Errors.ActionError('Uncertain')
  return Uint8Array.from({ length: text.length / 2 }, (_, i) =>
    Number.parseInt(text.slice(2 * i, 2 * i + 2), 16),
  )
}

async function digest(data: Uint8Array) {
  return new Uint8Array(await crypto.subtle.digest('SHA-256', new Uint8Array(data)))
}

async function block(value: unknown): Promise<Block> {
  const data = encoder.encode(JSON.stringify(value))
  return { data, digest: await digest(data) }
}

/** Run names exclude control characters, so the key text has one reading. */
export function valid(run: unknown): run is string {
  return (
    typeof run === 'string' &&
    run.length > 0 &&
    encoder.encode(run).length <= 255 &&
    run.isWellFormed() &&
    !/\p{Cc}/u.test(run)
  )
}

/** Bind a journal to one machine of a store. */
export function open(store: Store, machine: string): Journal {
  const ledger = Promise.all([
    digest(encoder.encode(machine)),
    crypto.subtle.importKey(
      'raw',
      new Uint8Array(store.key),
      { hash: 'SHA-256', name: 'HMAC' },
      false,
      ['sign', 'verify'],
    ),
  ]).then(([owner, key]) => ({ id: `\0net:${hex(owner)}`, key }))

  // The MAC binds the count and the chain roots to this machine. Blocks verify by digest.
  async function load() {
    const { id, key } = await ledger
    const prior = await store.load(id)
    if (!prior)
      return { prior, state: { buckets: Array(buckets).fill(null), ceiling, id, used: 0 } }
    const bytes = new Uint8Array(prior.head)
    const data = bytes.subarray(32)
    if (bytes.length > 4096 || bytes.length <= 32) throw new Errors.ActionError('Uncertain')
    if (!(await crypto.subtle.verify('HMAC', key, bytes.subarray(0, 32), data)))
      throw new Errors.ActionError('Uncertain')
    const state: Head = JSON.parse(decoder.decode(data))
    if (state.id !== id || state.buckets.length !== buckets || state.used > state.ceiling)
      throw new Errors.ActionError('Uncertain')
    return { prior, state }
  }

  async function read(name: string) {
    const { id } = await ledger
    const data = new Uint8Array(await store.readBlock({ digest: binary(name), id }))
    // One MiB of body in hex, plus room for the status and location.
    if (data.length > (2 << 20) + (64 << 10) || hex(await digest(data)) !== name)
      throw new Errors.ActionError('Uncertain')
    return JSON.parse(decoder.decode(data))
  }

  async function update(effect: Effect, outcome?: Block): Promise<Claim> {
    const { id, key } = await ledger
    const identity = await digest(
      encoder.encode(`${effect.run}\n${effect.sequence}\n${effect.hop}`),
    )
    const name = hex(identity)
    const plan = hex(await digest(encoder.encode(effect.url)))
    const index = identity[0]! % buckets
    // A conflict means another writer advanced the head. Each writer adds at most two rows.
    for (let attempt = 0; attempt <= 2 * ceiling; attempt++) {
      const { prior, state } = await load()
      const previous = state.buckets[index] ?? null
      let cursor = previous
      let claimed = false
      for (let left = 2 * state.used; cursor !== null; left--) {
        if (!left) throw new Errors.ActionError('Uncertain')
        const row: Entry = await read(cursor)
        if (row.key === name) {
          if (row.plan !== plan) return { status: 'conflict' }
          if (row.outcome) {
            const saved = await read(row.outcome)
            const body = binary(saved.body)
            return {
              outcome: { body, location: saved.location, status: saved.status },
              status: 'saved',
            }
          }
          claimed = true
          break
        }
        cursor = row.previous
      }
      // A claim without a reply means the hop may have gone out. Never send it again.
      if (claimed !== !!outcome) return { status: 'uncertain' }
      if (!outcome) {
        if (state.used >= Math.min(ceiling, state.ceiling)) return { status: 'limit' }
        state.used++
      }
      const entry = await block({
        key: name,
        outcome: outcome ? hex(outcome.digest) : null,
        plan,
        previous,
      })
      state.buckets[index] = hex(entry.digest)
      const data = encoder.encode(JSON.stringify(state))
      const head = new Uint8Array(data.length + 32)
      head.set(new Uint8Array(await crypto.subtle.sign('HMAC', key, data)))
      head.set(data, 32)
      const result = await store.compareExchange({
        blocks: outcome ? [entry, outcome] : [entry],
        expected: prior?.token ?? null,
        head,
        id,
      })
      // Even an identical replay belongs to the original writer. Only a new commit may send.
      if (result.status === 'stored') return { status: 'fresh' }
      if (result.status !== 'conflict') return { status: 'uncertain' }
    }
    return { status: 'uncertain' }
  }

  return {
    claim: (effect) => update(effect),
    async finish(effect, outcome) {
      const saved = await block({
        body: hex(outcome.body),
        location: outcome.location,
        status: outcome.status,
      })
      const result = await update(effect, saved)
      if (result.status !== 'fresh') throw new Errors.ActionError('Uncertain')
    },
  }
}
