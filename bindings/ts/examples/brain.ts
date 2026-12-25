/** Keep the runtime on the Brain. Journal both the model and the test runner. @module */
import { Runtime } from 'zembed'
import * as Journal from './support/Journal.js'

/** Supply source to start. Omit it to resume the same run after a restart. */
export function repair(run: Journal.Run) {
  return Journal.drive(run, async (saved) => {
    const files = saved ? {} : { '/work/src/port.ts': run.source! }
    await using box = await Runtime.create({ files })
    using cell = saved ? box.js.restore(saved) : box.js.spawn(program)

    for await (const { pending } of cell) {
      const [call] = pending
      if (pending.length !== 1 || call?.type !== 'tool') throw new Error('Expected one request')
      const { id, name } = call
      if (name !== 'ci.test' && name !== 'model.edit') throw new Error('Unexpected tool')
      const input =
        name === 'ci.test'
          ? { base: run.base, source: await box.fs.readFile('src/port.ts', 'utf8') }
          : call.input
      return { checkpoint: await cell.checkpoint(), id, input, name }
    }
    return { result: cell.result! }
  })
}

const program = `
  const path = 'src/port.ts'
  let test = await tools.ci.test()
  for (let attempt = 1; !test.passed && attempt <= 3; attempt++) {
    const { file, text } = await tools.fs.readText(path)
    const patch = await tools.model.edit({ attempt, log: test.log, text })
    const edit = await tools.fs.edit(file, patch)
    if (edit.status !== 'committed') throw new Error(edit.status)
    test = await tools.ci.test()
  }
  if (!test.passed) throw new Error(test.log)
  return await tools.fs.readFile(path, 'utf8')`
