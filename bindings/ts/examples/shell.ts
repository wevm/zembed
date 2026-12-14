/** Inspect a whole script before running it on private files. @module */
import { Os } from 'zembed/lite'
import { fs, python, sh } from 'zembed/programs'

await using os = await Os.create({ programs: [fs(), sh(), python()] })

const source = 'printf A >> log; cat log'
const inspection = await os.sh.inspect({ source })

if (inspection.supported) {
  const result = await os.sh.exec({ source })
  console.log(result.exitCode, new TextDecoder().decode(result.stdout))

  const cleanup = await os.sh.exec({ source: 'ls .; rm -f log' })
  console.log(new TextDecoder().decode(cleanup.stdout).trimEnd())
} else {
  console.log(inspection.reasons)
}

// Run the second command only if the first succeeds.
const view = os.scope({ programs: ['sh', 'py'] })
const result = await view.sh.exec({ source: `python -c 'print(6)' && python3 -c 'print(7)'` })

console.log(new TextDecoder().decode(result.stdout).trim())
