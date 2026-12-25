import * as Fs from 'node:fs/promises'
import { Errors, Image, Runtime } from 'zembed'
import { javascript } from 'zembed/tools'

// Setup state lands in the image. Each cell starts from it and drops its own changes.
const ledger = `(() => {
  let total = 5
  globalThis.ledger = { add: (n) => total += n }
})()`

function text(result: { output: readonly { type: string }[] }) {
  return result.output.map((item) => ('text' in item ? item.text : '')).join('|')
}

describe('build', () => {
  test('starts every run kind and child from the setup state', async () => {
    const image = await Image.build({ scripts: [ledger, 'globalThis.rate = 2'] })
    await Image.validate(image)
    await using box = await Runtime.create({ tools: [javascript({ image })] })

    const source = `text(ledger.add(7) * rate)`
    expect(text(await box.js.exec(source))).toBe('24')
    expect(text(await box.js.exec(source))).toBe('24')
    // The typed module builds the image, and the plain module restores the same realm.
    await using untyped = await Runtime.create({
      tools: [javascript({ image, typescript: false })],
    })
    expect(text(await untyped.js.exec(source))).toBe('24')
    const child = `const child = await tools.js.exec("text(ledger.add(1))"); text(child.output[0].text)`
    expect(text(await box.js.exec(child))).toBe('6')

    const session = box.js.session.create()
    try {
      expect(text(await session.exec('text(ledger.add(1))'))).toBe('6')
      expect(text(await session.exec('text(ledger.add(1))'))).toBe('7')
    } finally {
      session.close()
    }

    const cell = box.js.spawn('const n = await tools.wait(); text(ledger.add(n))')
    const snapshot = cell.snapshot()
    cell.close()
    const resumed = box.js.restore({ snapshot })
    try {
      expect(resumed.resolve({ id: 1, value: 10 }).events).toStrictEqual([
        { type: 'text', text: '15' },
      ])
    } finally {
      resumed.close()
    }
    // A snapshot binds to its image, so a runtime without it refuses the checkpoint as stale.
    await using plain = await Runtime.create({ tools: [javascript()] })
    expect(() => plain.js.restore({ snapshot })).toThrow(
      expect.objectContaining({ code: 'stale-snapshot' }),
    )
  })

  test('adds a locale beyond the default', async () => {
    // The Intl module formats English. A locale script adds German dates and collation to the
    // image, and the locale file adds German numbers.
    const german = await Fs.readFile(
      new URL('../../../src/lib/intl/locales/de.js', import.meta.url),
    )
    const de = await Fs.readFile(new URL('../../../src/intl/data/de.zint', import.meta.url))
    const image = await Image.build({ lib: ['esnext.intl'], scripts: [german.toString()] })
    await using box = await Runtime.create({ tools: [javascript({ image, locales: { de } })] })
    await using plain = await Runtime.create({ tools: [javascript({ lib: ['esnext.intl'] })] })

    // Expected values follow ECMA-402 and CLDR's de data: phonebook order sorts ä as ae. The
    // plain runtime falls back to English, as ResolveLocale does for a locale it lacks, and the
    // root order sorts ä before ad.
    const probe = `const utc = { timeZone: 'UTC', dateStyle: 'long' }
      text([new Intl.NumberFormat('de-DE').format(1234.5),
        new Intl.DateTimeFormat('de-DE', utc).format(0),
        ['ä', 'ad'].sort(new Intl.Collator('de-DE-u-co-phonebk').compare).join(),
        Intl.DateTimeFormat.supportedLocalesOf('de-DE').length].join('|'))`
    expect(text(await box.js.exec(probe))).toBe('1.234,5|1. Januar 1970|ad,ä|1')
    expect(text(await plain.js.exec(probe))).toBe('1,234.5|January 1, 1970|ä,ad|0')
  }, 60_000)

  test('formats a supplied locale and binds it into snapshots', async () => {
    const de = await Fs.readFile(new URL('../../../src/intl/data/de.zint', import.meta.url))
    const tools = [javascript({ lib: ['esnext.intl'], locales: { de } })] as const
    await using box = await Runtime.create({ tools })

    // CLDR's de data groups thousands with a period and marks decimals with a comma.
    const cell = box.js.spawn(`const f = new Intl.NumberFormat('de-DE')
      text([f.format(1234.5), f.resolvedOptions().locale].join('|'))
      text(f.format(await tools.price()))`)
    expect(cell.state.events.filter((event) => event.type === 'text')).toStrictEqual([
      { type: 'text', text: '1.234,5|de-DE' },
    ])
    const snapshot = cell.snapshot()
    cell.close()

    await using same = await Runtime.create({ tools })
    const resumed = same.js.restore({ snapshot })
    try {
      expect(resumed.resolve({ id: 1, value: 5678.25 }).events).toStrictEqual([
        { type: 'text', text: '5.678,25' },
      ])
    } finally {
      resumed.close()
    }
    // A runtime without the file refuses the snapshot and names the locale it lacks.
    await using plain = await Runtime.create({ tools: [javascript({ lib: ['esnext.intl'] })] })
    expect(() => plain.js.restore({ snapshot })).toThrow(
      expect.objectContaining({ code: 'stale-snapshot', message: 'locale de missing' }),
    )
    expect(
      text(
        await plain.js.exec(`text([new Intl.NumberFormat('de-DE').format(1234.5),
        Intl.NumberFormat.supportedLocalesOf('de-DE').length].join('|'))`),
      ),
    ).toBe('1,234.5|0')
    // A file under another tag's key fails creation.
    await expect(
      Runtime.create({ tools: [javascript({ lib: ['esnext.intl'], locales: { fr: de } })] }),
    ).rejects.toThrow(expect.objectContaining({ code: 'invalid-locale' }))
  }, 60_000)

  test('selects the module of the library the image grew from', async () => {
    const image = await Image.build({ lib: ['node'], scripts: ['globalThis.sep = "/"'] })
    await using box = await Runtime.create({ tools: [javascript({ image })] })
    expect(
      text(await box.js.exec(`text(require('node:path').join('a', 'b') === 'a' + sep + 'b')`)),
    ).toBe('true')
    await expect(Runtime.create({ tools: [javascript({ image, lib: ['web'] })] })).rejects.toThrow(
      'mismatch',
    )
  })

  test('rejects setup that a cell could not repeat', { timeout: 30_000 }, async () => {
    const cases = [
      ['Date.now()', 'ClockDuringSetup: '],
      ['Math.random()', 'RandomDuringSetup: '],
      ['Promise.resolve().then(() => {})', 'PendingJobs: '],
      ["throw new Error('no ledger')", 'ScriptFailed: no ledger'],
      ['let = ;', 'InvalidScript: '],
      ['for (;;) {}', 'SetupFuelExhausted: '],
    ] as const
    for (const [script, message] of cases) {
      const error = await Image.build({ scripts: [script] }).catch((caught: unknown) => caught)
      expect(error).toBeInstanceOf(Errors.HostError)
      expect((error as Errors.HostError).code).toBe('image-setup')
      expect((error as Errors.HostError).message.startsWith(message)).toBe(true)
    }
  })

  test('bounds setup by memoryBytes', async () => {
    // Eight MiB of numbers fit the default 64 MiB heap and overflow a 4 MiB one.
    const scripts = ['globalThis.prices = new Float64Array(1 << 20)']
    await expect(Image.build({ scripts })).resolves.toBeInstanceOf(Uint8Array)
    await expect(Image.build({ memoryBytes: 4 << 20, scripts })).rejects.toMatchObject({
      code: 'image-setup',
    })
    // The core refuses a heap below 2 MiB or above 4 GiB as a limit, and a fraction as JSON.
    for (const memoryBytes of [(2 << 20) - 1, 2 ** 32])
      await expect(Image.build({ memoryBytes, scripts: [] })).rejects.toStrictEqual(
        new Runtime.HostError('limit'),
      )
    await expect(Image.build({ memoryBytes: (4 << 20) + 0.5, scripts: [] })).rejects.toStrictEqual(
      new Runtime.HostError('unsupported'),
    )
  })
})

describe('validate', () => {
  test('rejects damaged, foreign and truncated images', async () => {
    const image = await Image.build({ scripts: ['globalThis.rate = 2'] })
    // The last heap byte belongs to the checksum, and the stamp records the library.
    const damaged = image.slice()
    damaged[damaged.length - 1]! ^= 1
    const foreign = image.slice()
    // The stamp sits just before the heap, which starts at 32 KiB.
    new DataView(foreign.buffer).setUint32(32768 - 24 + 4, 1, true)
    const base = image.slice()
    new DataView(base.buffer).setUint8(32768 - 16, base[32768 - 16]! ^ 1)
    // The stamp opens with the fingerprint of the engine build that wrote it.
    const engine = image.slice()
    new DataView(engine.buffer).setUint8(32768 - 32, engine[32768 - 32]! ^ 1)
    const refused = [damaged, base, engine, image.subarray(0, image.length - 16), new Uint8Array(4)]
    for (const bytes of refused) {
      await expect(Image.validate(bytes)).rejects.toMatchObject({ code: 'invalid-image' })
      await expect(Runtime.create({ tools: [javascript({ image: bytes })] })).rejects.toMatchObject(
        { code: 'invalid-image' },
      )
    }
    // The stamp claims the Web library, whose module holds a different realm.
    await expect(Image.validate(foreign)).rejects.toMatchObject({ code: 'invalid-image' })
  })
})
