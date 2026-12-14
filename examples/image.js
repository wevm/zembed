// Only the closure and its initial data belong to the image. Each cell mutates its own copy.
(() => {
  let total = 5
  const sha256 = globalThis.__zembedSha256
  const load = globalThis.__zembedScript
  globalThis.ledger = {
    add(amount) { return total += amount },
    async settle() {
      const amount = await tools.lookup(total)
      if ('__zembedScript' in globalThis || 'credit' in globalThis) throw Error()
      load(0)
      const bytes = new Uint8Array([0, 97, 98, 99, 0])
      if ('__zembedSha256' in globalThis || sha256(bytes.subarray(1, 4)).toHex() !==
          'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad') throw Error()
      for (let i = 0; i < 10000; i++) total++
      return credit(amount)
    },
  }
  globalThis.__zembedImport = async id => {
    if (id !== 'ledger') throw new TypeError('Unknown module')
    return { default: ledger }
  }
})()
