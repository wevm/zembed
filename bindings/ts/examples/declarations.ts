/**
 * Declare a sandbox's tools in TypeScript for a model or a host's type checker.
 * @module
 */
import { Sandbox } from 'zembed/lite'
import { action, tool } from 'zembed/tools'
import { z } from 'zod'

await using sandbox = await Sandbox.create({
  tools: [
    tool({
      actions: {
        quote: action({
          description: 'Returns the price of `units` units in cents.',
          input: z.object({ units: z.number().int() }),
          run: (input) => input.units * 21,
        }),
      },
      name: 'market',
    }),
  ],
})

// Each action's schema becomes its input type, and its description a doc comment.
process.stdout.write(await sandbox.declarations())
