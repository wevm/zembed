/** Compile a sandbox's module before the first request and reuse it for each sandbox. @module */
import { Sandbox } from 'zembed'
import { javascript } from 'zembed/tools'

// The module loads once, ahead of the first sandbox.
const module = await Sandbox.prefetch({ tools: [javascript({ lib: ['web'] })] })

await using sandbox = await Sandbox.create({ tools: [javascript({ lib: ['web'], module })] })
const result = await sandbox.js.exec('text(new URL("/docs", "https://zembed.sh").href)')
console.log(result.output) // [{ type: 'text', text: 'https://zembed.sh/docs' }]
