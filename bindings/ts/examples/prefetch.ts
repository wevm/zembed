/** Compile a runtime's module before the first request. Later runtimes reuse it. @module */
import { Runtime } from 'zembed'
import { javascript } from 'zembed/tools'

// The module loads once, ahead of the first runtime.
await Runtime.prefetch({ tools: [javascript({ lib: ['web'] })] })

await using runtime = await Runtime.create({ tools: [javascript({ lib: ['web'] })] })
const result = await runtime.js.exec('text(new URL("/docs", "https://zembed.sh").href)')
console.log(result.output) // [{ type: 'text', text: 'https://zembed.sh/docs' }]
