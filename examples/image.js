// Only the closure and its initial data belong to the image. Each cell mutates its own copy.
(() => {
  let total = 5
  globalThis.ledger = {
    add(amount) { return total += amount },
    async settle() {
      const amount = await tools.lookup(total)
      for (let i = 0; i < 10000; i++) total++
      return this.add(amount)
    },
  }
  globalThis.__zembedImport = async id => {
    if (id !== 'ledger') throw new TypeError('Unknown module')
    return { default: ledger }
  }
})()
