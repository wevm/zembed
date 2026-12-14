/** Check that only filesystem owners can publish branch reviews. @module */
import { Os } from 'zembed'
import { type Forks, Os as Lite } from 'zembed/lite'
import { fs, javascript } from 'zembed/programs'

await using empty = await Lite.create()
await using js = await Lite.create({ programs: [javascript()] })
expectTypeOf(empty).not.toHaveProperty('apply')
expectTypeOf(js).not.toHaveProperty('fork')
await using disk = await Lite.create({ programs: [fs()] })
await using os = await Os.create()
expectTypeOf(os.fork).toEqualTypeOf(disk.fork)
expectTypeOf(os.scope({})).not.toHaveProperty('fork')
await using branch = await disk.fork()
expectTypeOf(branch).toEqualTypeOf<Forks.Branch>()
expectTypeOf(branch).not.toHaveProperty('js')
expectTypeOf(branch).not.toHaveProperty('apply')
expectTypeOf(branch.scope({})).not.toHaveProperty('diff')
const result = await disk.apply({ changes: await branch.diff() })
expectTypeOf(result.status).toEqualTypeOf<'committed' | 'conflict'>()
// @ts-expect-error Only a branch issues a review.
await disk.apply({ changes: { entries: [] } })
