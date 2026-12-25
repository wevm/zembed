/**
 * Declare a runtime's tools in TypeScript for a model or a host's type checker.
 * @module
 */
import { Runtime } from 'zembed/lite'
import { tool } from 'zembed/tools'
import { z } from 'zod'

await using runtime = await Runtime.create({
  tools: [
    tool({
      actions: {
        quote: {
          description: 'Returns the price of `units` units in cents.',
          input: z.object({ units: z.number().int() }),
          run: (input) => input.units * 21,
        },
      },
      name: 'market',
    }),
  ],
})

// Each action's schema becomes its input type, and its description a doc comment.
process.stdout.write(await runtime.declarations())
