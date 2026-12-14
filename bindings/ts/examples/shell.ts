/** Inspect a whole script before running it on private files. @module */
import { Os } from 'zembed/lite'
import { fs, sh } from 'zembed/programs'

await using os = await Os.create({ programs: [fs(), sh()] })
const source = 'printf A >> log; cat log'
const inspection = await os.sh.inspect({ source })
if (inspection.supported) {
  const result = await os.sh.exec({ source })
  console.log(result.exitCode, new TextDecoder().decode(result.stdout))
  const cleanup = await os.sh.exec({ source: 'ls .; rm -f log' })
  console.log(new TextDecoder().decode(cleanup.stdout).trimEnd())
} else console.log(inspection.reasons)
