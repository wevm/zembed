/** Expose a single workspace file to a manual cell. @module */
// Only the listed path can reach the provider.
import { Os } from 'zembed'
import { javascript } from 'zembed/programs'

await using os = await Os.create({
  permissions: { fs: { read: ['/work/count'] } },
  programs: [javascript({ lib: ['node'] })],
  providers: {
    fs: (request) => {
      if (request.op === 'read' && request.path === '/work/count')
        return { kind: 'file', data: 'NDI=' }
      return { kind: 'none' }
    },
  },
})
const cell = os.js.spawn({ source: `text(require('fs').readFileSync('/work/count', 'utf8'))` })
console.log(cell.state.events)
cell.close()
