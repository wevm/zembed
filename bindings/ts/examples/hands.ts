/** Send a command the runtime has to a hand, and keep the rest of the pipeline here. @module */
import { Runtime } from 'zembed'
import { sh } from 'zembed/tools'

await using runtime = await Runtime.create({ tools: [sh()] })
using script = runtime.sh.spawn('grep -r TODO src | wc -l', {
  hostCommands: ['grep'],
})

// A real harness runs `argv` on its hand.
for await (const state of script)
  for (const call of state.pending)
    if (call.type === 'tool') {
      console.log(call.input) // { argv: ['grep', …], … }
      const stdout = 'src/a.ts:TODO\nsrc/b.ts:TODO\n'
      script.resolve({ id: call.id, value: { status: 0, stdout } })
    }

if (script.result?.status === 'ok') console.log(script.result.value?.stdout) // 2
