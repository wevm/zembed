/**
 * Format German numbers with the locale file the package ships, and keep it across a snapshot.
 * @module
 */
import * as Fs from 'node:fs/promises'
import { Sandbox } from 'zembed'
import { javascript } from 'zembed/tools'

// The Intl module carries English. The host supplies every other locale's file.
const de = await Fs.readFile(new URL(import.meta.resolve('zembed/intl/de.zint')))
await using sandbox = await Sandbox.create({
  tools: [javascript({ lib: ['esnext.intl'], locales: { de } })],
})
const result = await sandbox.js.exec(`text(new Intl.NumberFormat('de-DE').format(1234.5))`)
console.log(result.output)
