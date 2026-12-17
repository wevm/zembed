/** Exercise live mounts through the public Wasm SDK. @module */
import { Live } from 'zembed'
import { live } from 'zembed/backends'
import { Sandbox } from 'zembed/lite'
import { fs, javascript, sh } from 'zembed/tools'

const binding = { incarnation: 'one', provider: 'local', tenant: 'team', workspace: 'project' }
const encoder = new TextEncoder()
const decoder = new TextDecoder()

type Entry = { request: Live.Request; reply: Live.Reply; saved: boolean }

// One serialized worker over one file, which applies the core's decision to each effect.
function journal(options: { later?: boolean } = {}) {
  const state = {
    actual: { ...binding },
    calls: [] as string[],
    entries: new Map<string, Entry>(),
    epoch: 0,
    file: { bytes: encoder.encode('A'), revision: 1 },
  }
  const answer = async <value>(value: () => value | Promise<value>) => {
    if (options.later) await new Promise((resolve) => setTimeout(resolve, 1))
    return value()
  }
  const worker: Live.Worker = {
    binding: () => answer(() => state.actual),
    claim: (expected, grants) =>
      answer(() => {
        state.calls.push(`claim ${grants.read} ${grants.write} ${grants.maxBytes}`)
        if (JSON.stringify(expected) !== JSON.stringify(state.actual))
          throw new Sandbox.HostError('denied')
        return ++state.epoch
      }),
    execute: (epoch, request) =>
      answer(async () => {
        state.calls.push(`${request.op} ${request.id} ${request.path}`)
        const prior = state.entries.get(request.id)
        const exact =
          !!prior &&
          prior.request.op === request.op &&
          decoder.decode(prior.request.bytes) === decoder.decode(request.bytes)
        const action = await Live.decide({
          append: request.op === 'append',
          binding: true,
          epoch: epoch === state.epoch,
          exact,
          record: prior ? (prior.saved ? 'saved' : 'intent') : 'vacant',
          revision: (request.expectedRevision ?? state.file.revision) === state.file.revision,
        })
        if (action === 'replay') return prior!.reply
        if (action !== 'commit') throw new Sandbox.HostError(action as 'conflict')
        const base = request.op === 'replace' ? new Uint8Array() : state.file.bytes
        const bytes = new Uint8Array([...base, ...request.bytes])
        const revision = state.file.revision + Number(request.op !== 'read')
        state.file = { bytes, revision }
        state.entries.set(request.id, { reply: state.file, request, saved: true })
        return state.file
      }),
  }
  return { state, worker }
}

const append = { bytes: encoder.encode('B'), id: 'b', op: 'append', path: '/w/log' } as const
const read = { bytes: new Uint8Array(), id: 'read', op: 'read', path: '/w/log' } as const
const decided = { append: false, binding: true, epoch: true, exact: false, revision: true }

describe('claim', () => {
  test('refuses checkpoints and script replay without claiming a live mount', async () => {
    const { state, worker } = journal()
    await using box = await Sandbox.create({
      tools: [
        fs({ mounts: { '/w': live({ binding, maxBytes: 16, worker }) } }),
        javascript(),
        sh(),
      ],
    })
    using cell = box.js.spawn('await tools.approve()')
    expect((await cell.next())?.pending).toHaveLength(1)
    await expect(cell.checkpoint()).rejects.toMatchObject({ code: 'unsupported' })
    expect(() => box.sh.spawn('echo P >> /w/log; test-runner')).toThrow(
      expect.objectContaining({ code: 'unsupported' }),
    )
    expect(state.calls).toStrictEqual([])
  })

  test('fences older claims and replays a saved reply after a peer writes', async () => {
    const { state, worker } = journal()
    await using box = await Sandbox.create({
      tools: [fs({ mounts: { '/w': live({ binding, maxBytes: 16, worker }) } }), javascript()],
    })
    // Guest calls never reach the worker, and creation claims nothing.
    const guest = await box.js.exec(
      "try { await tools.fs.readFile('/w/log', 'utf8') } catch (e) { text(e.message) }",
    )
    expect(guest.output).toStrictEqual([{ text: 'Denied', type: 'text' }])
    expect(state.epoch).toBe(0)
    const first = await box.fs.claim('/w')
    expect(decoder.decode((await first.execute(append)).bytes)).toBe('AB')
    await expect(
      first.execute({ ...append, expectedRevision: 1, id: 'stale', op: 'replace' }),
    ).rejects.toMatchObject({ code: 'conflict' })
    const second = await box.fs.claim('/w')
    await expect(first.execute(append)).rejects.toMatchObject({ code: 'fenced' })
    await second.execute({ ...append, bytes: encoder.encode('C'), id: 'c' })
    const [saved, current] = await second.bulk([append, read])
    expect([saved!.revision, decoder.decode(saved!.bytes)]).toStrictEqual([2, 'AB'])
    expect([current!.revision, decoder.decode(current!.bytes)]).toStrictEqual([3, 'ABC'])
    await expect(second.execute({ ...append, bytes: encoder.encode('D') })).rejects.toMatchObject({
      code: 'conflict',
    })
    // A worker that reports another binding never delivers its reply.
    state.actual = { ...binding, workspace: 'other' }
    await expect(second.execute(read)).rejects.toMatchObject({ code: 'denied' })
    await expect(box.fs.claim('/w')).rejects.toMatchObject({ code: 'denied' })
    state.actual = { ...binding }
    expect(state.calls).toStrictEqual([
      'claim true true 16',
      'append b /log',
      'replace stale /log',
      'claim true true 16',
      'append b /log',
      'append c /log',
      'append b /log',
      'read read /log',
      'append b /log',
    ])
    await box.close()
    await expect(second.execute(read)).rejects.toMatchObject({ code: 'closed' })
    // Closing a session after its sandbox closed releases nothing twice.
    second.close()
  })

  test('bounds a claim by the view, the path and the cap before the worker runs', async () => {
    const { state, worker } = journal()
    await using box = await Sandbox.create({
      tools: [fs({ mounts: { '/w': live({ binding, maxBytes: 4, worker }) } })],
    })
    const reader = box.scope({ permissions: { read: ['/w'], write: [] } })
    const session = await reader.fs.claim('/w')
    await expect(session.execute(append)).rejects.toMatchObject({ code: 'denied' })
    await expect(session.execute({ ...read, path: '/w/../log' })).rejects.toMatchObject({
      code: 'invalid',
    })
    await expect(session.execute({ ...read, path: '/work/log' })).rejects.toMatchObject({
      code: 'denied',
    })
    const writer = await box.fs.claim('/w')
    await expect(
      writer.execute({ ...append, bytes: encoder.encode('12345') }),
    ).rejects.toMatchObject({ code: 'limit' })
    await expect(box.fs.claim('/work')).rejects.toMatchObject({ code: 'not-found' })
    await expect(box.scope({ tools: [] }).fs.claim('/w')).rejects.toMatchObject({
      code: 'denied',
    })
    // A rename into the mount fails before either side changes, as across any two mounts.
    await box.fs.writeFile('/work/a', 'A')
    await expect(box.fs.rename('/work/a', '/w/a')).rejects.toMatchObject({ code: 'cross-device' })
    expect(state.calls).toStrictEqual(['claim true false 4', 'claim true true 4'])
    session.close()
    await expect(session.execute(read)).rejects.toMatchObject({ code: 'closed' })
  })

  test('awaits a worker that answers later and runs each effect once', async () => {
    const { state, worker } = journal({ later: true })
    await using box = await Sandbox.create({
      tools: [fs({ mounts: { '/w': live({ binding, maxBytes: 16, worker }) } })],
    })
    const session = await box.fs.claim('/w')
    const [first, again] = await session.bulk([append, append])
    expect(decoder.decode(first!.bytes)).toBe('AB')
    expect(again).toStrictEqual(first)
    await expect(session.execute({ ...append, bytes: encoder.encode('X') })).rejects.toMatchObject({
      code: 'conflict',
    })
    expect(state.calls).toStrictEqual([
      'claim true true 16',
      'append b /log',
      'append b /log',
      'append b /log',
    ])
  })

  test('maps worker refusals, malformed replies and malformed requests', async () => {
    expect(() => live({ binding, maxBytes: 0, worker: journal().worker })).toThrow(TypeError)
    expect(() => live({ binding: null!, maxBytes: 4, worker: journal().worker })).toThrow(TypeError)
    let fault: () => Live.Reply = () => ({ bytes: encoder.encode('A'), revision: 1 })
    const worker: Live.Worker = { binding: () => binding, claim: () => 1, execute: () => fault() }
    await using box = await Sandbox.create({
      tools: [fs({ mounts: { '/w': live({ binding, maxBytes: 16, worker }) } })],
    })
    const session = await box.fs.claim('/w')
    fault = () => {
      throw Object.assign(new Error('lost'), { code: 'uncertain' })
    }
    await expect(session.execute(read)).rejects.toMatchObject({ code: 'uncertain' })
    fault = () => {
      throw new Error('socket closed')
    }
    await expect(session.execute(read)).rejects.toMatchObject({ code: 'unavailable' })
    fault = () => ({ bytes: 'A' as never, revision: 1 })
    await expect(session.execute(read)).rejects.toMatchObject({ code: 'unavailable' })
    await expect(session.execute({ ...read, bytes: 'A' as never })).rejects.toMatchObject({
      code: 'invalid',
    })
    session.close()
    session.close()
    await expect(session.bulk([read])).rejects.toMatchObject({ code: 'closed' })
    await expect(Live.decide({ ...decided, record: 'gone' as never })).rejects.toThrow(TypeError)
  })

  test('issues epochs and fences in the core for a worker with only execute', async () => {
    const epochs: number[] = []
    const worker: Live.Worker = {
      execute: (epoch) => (epochs.push(epoch), { bytes: encoder.encode('A'), revision: 1 }),
    }
    await using box = await Sandbox.create({
      tools: [fs({ mounts: { '/w': live({ binding, maxBytes: 16, worker }) } })],
    })
    const old = await box.fs.claim('/w')
    const current = await box.fs.claim('/w')
    await expect(old.execute(read)).rejects.toMatchObject({ code: 'fenced' })
    expect(epochs).toStrictEqual([])
    await current.execute(read)
    await (await box.fs.claim('/w')).execute(read)
    expect(epochs).toStrictEqual([2, 3])
  })
})

describe('decide', () => {
  test('returns the core decision for each journal entry', async () => {
    const fresh = { append: false, binding: true, epoch: true, exact: false, revision: true }
    expect(await Live.decide({ ...fresh, record: 'vacant' })).toBe('commit')
    expect(await Live.decide({ ...fresh, append: true, record: 'vacant', revision: false })).toBe(
      'retry',
    )
    expect(await Live.decide({ ...fresh, record: 'vacant', revision: false })).toBe('conflict')
    expect(await Live.decide({ ...fresh, exact: true, record: 'intent' })).toBe('uncertain')
    expect(await Live.decide({ ...fresh, epoch: false, exact: true, record: 'saved' })).toBe(
      'fenced',
    )
    expect(await Live.decide({ ...fresh, binding: false, record: 'saved' })).toBe('reject-binding')
  })
})
