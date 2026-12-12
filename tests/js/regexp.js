//@ regexp-capture-spans
const rows = 'Āx1\rx2a\u2028x3\u2029x4b\n'.repeat(5)
const pattern = /^x(\d)([ab])?/gm
pattern.lastIndex = 7
text(JSON.stringify([
  rows.replace(pattern, '[$2:$01:$&:$10]'),
  pattern.lastIndex,
  rows.replace(/x(\d)([ab])?/g, '$2$1'),
  rows.replace(/x(\d)/gy, '$1'),
  'Āx'.replace(/(?=(x))/g, '<$1>'),
  'abc'.replace(/(b)/g, 'Ā$1$'),
  'ab'.replace(/(a)/g, '$1'.repeat(32)),
  'ab'.replace(/(a)/g, '$1'.repeat(33)),
]))
//@ regexp-ordered-groups
const chunks = 'Āa12:b3,'.repeat(160)
const pair = /([ab])(\d+)/g
for (const template of ['$2:$1', '<$2=$1>', '$1:$2', '$&$1', '$1']) {
  pair.lastIndex = 9
  const out = chunks.replace(pair, template)
  text([out.length, out.slice(-16), pair.lastIndex].join(':'))
}
const changed = chunks.slice(0, -3) + 'c4,'
text(changed.replace(pair, '$1').slice(-12))
