// The minifier renames classes. Preserve the public names of the built-ins.
for (const name of Object.getOwnPropertyNames(Intl)) {
  const ctor = Intl[name]
  if (typeof ctor === 'function' && ctor.name !== name) {
    Object.defineProperty(ctor, 'name', {value: name, configurable: true})
  }
}
const parse = JSON.parse
const charCode = Function.prototype.call.bind(String.prototype.charCodeAt)
const sliceText = Function.prototype.call.bind(String.prototype.slice)
const joinParts = Function.prototype.call.bind(Array.prototype.join)
const definePart = Object.defineProperty
function boundary(index) {
  return (charCode(offsets, index * 2) - 256) * 4096 + charCode(offsets, index * 2 + 1) - 256
}
function unpack(packed) {
  const parts = []
  for (let i = 0; i < packed.length; i++) {
    const code = charCode(packed, i)
    const index = code - 256 - (code >= 0xe000 ? 2048 : 0)
    const value = sliceText(dictionary, boundary(index), boundary(index + 1))
    definePart(parts, i, {value, configurable: true, writable: true, enumerable: true})
  }
  return parse(joinParts(parts, ''))
}
function install(format, data) {
  const addLocale = format.__addLocaleData.bind(format)
  for (const locale of Object.keys(data)) {
    // Lookup must see the same default-content aliases before and after the first format.
    for (const tag of [locale, ...(aliases[locale] || [])]) {
      if (tag !== locale && data[tag]) continue
      format.availableLocales.add(tag)
      Object.defineProperty(format.localeData, tag, {
        configurable: true,
        enumerable: true,
        get() {
          addLocale(data === packs.DateTimeFormat ? unpack(data[locale]) : parse(data[locale]))
          return format.localeData[locale]
        },
      })
    }
  }
}
for (const name of Object.keys(packs)) install(Intl[name], packs[name])
