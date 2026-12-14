/** Require the filesystem program and guard replacements by revision. @module */
import { Mount, Os } from 'zembed/lite'
import { fs, javascript } from 'zembed/programs'

declare const workspace: Mount.Options
await using os = await Os.create({ mounts: { '/w': workspace }, programs: [fs()] })
// @ts-expect-error Only the live workspace root can register a worker.
await Os.create({ mounts: { '/w': workspace, '/x': workspace }, programs: [fs()] })
// @ts-expect-error Registration requires the filesystem program.
await Os.create({ mounts: { '/w': workspace }, programs: [javascript()] })
expectTypeOf(os.mount()).toEqualTypeOf<Promise<Mount.Session>>()
await using js = await Os.create({ programs: [javascript()] })
expectTypeOf(js).not.toHaveProperty('mount')
const session = await os.mount()
const create = { bytes: new Uint8Array(), id: 'new', op: 'create', path: '/w/a' } as const
expectTypeOf(session.execute(create)).toEqualTypeOf<Promise<Mount.Reply>>()
// @ts-expect-error Create cannot carry an observed revision.
await session.execute({ ...create, expectedRevision: 1 })
await session.execute({ bytes: new Uint8Array(), id: 'ls', op: 'list', path: '/w' })
// @ts-expect-error A blind removal could delete another writer's file.
await session.execute({ bytes: new Uint8Array(), id: 'rm', op: 'remove', path: '/w/a' })
// @ts-expect-error A blind replace could overwrite another writer.
await session.execute({ bytes: new Uint8Array(), id: 'a', op: 'replace', path: '/w/a' })
// @ts-expect-error A view cannot expand to an unbounded workspace.
os.scope({ mount: { read: true } })
