// Unicode SpecialCasing.txt: the two contextual scans stop at CCC 0 or 230.
const canonicalize = Intl.getCanonicalLocales
const lower = String.prototype.toLowerCase
const upper = String.prototype.toUpperCase
const apply = Reflect.apply
function mapCase(receiver, locales, capital) {
  if (receiver == null || typeof receiver === 'symbol') throw new TypeError('Expected a string')
  let text = String(receiver)
  const language = canonicalize(locales)[0]?.split('-')[0]
  const turkic = language === 'tr' || language === 'az'
  if (turkic || language === 'lt') {
    let out = ''
    for (let i = 0; i < text.length;) {
      const first = String.fromCodePoint(text.codePointAt(i))
      i += first.length
      const start = i
      while (i < text.length) {
        const point = String.fromCodePoint(text.codePointAt(i))
        if (!intervening.test(point)) break
        i += point.length
      }
      const dot = text[i] === '\u0307'
      if (turkic && capital && first === 'i') out += 'İ'
      else if (turkic && !capital && first === 'İ') out += 'i'
      else if (turkic && !capital && first === 'I') out += dot ? 'i' : 'ı'
      else if (!turkic && !capital && 'ÌÍĨ'.includes(first)) out += 'i\u0307' + first.normalize('NFD')[1]
      else if (!turkic && !capital && 'IJĮ'.includes(first) && i < text.length && above.test(String.fromCodePoint(text.codePointAt(i)))) out += first + '\u0307'
      else out += first
      out += text.slice(start,i)
      if (dot && ((turkic && !capital && first === 'I') || (!turkic && capital && /\p{Soft_Dotted}/u.test(first)))) i++
    }
    text = out
  }
  return apply(capital ? upper : lower, text, [])
}
Object.assign(String.prototype, {
  toLocaleLowerCase() { return mapCase(this, arguments[0], false) },
  toLocaleUpperCase() { return mapCase(this, arguments[0], true) },
})
