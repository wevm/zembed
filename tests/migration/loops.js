// The loops that tests/migration/check.mjs pauses on one host and continues on another. A paused caller's
// left operand, a loop's locals and a mutable heap object are live together. The last call holds the fuel
// that everything before it left.
const identity = x => x
let last
function fold() {
  let n = 0
  for (let i = 0; i < 4096; i++) {
    const f = () => i & 7
    if (f !== last) n += f()
    last = f
  }
  return n + last()
}
function sum(box) {
  let n = 0
  for (let i = 1; i <= 10000; i++) n += identity(i)
  return n + box.count++
}
function* counter() {
  try { throw yield 37 + sum({count: 0}) }
  catch (n) { return n + 1 }
}
const g = counter()
const value = g.next().value
const total = fold()
function* ledger(n) {
  let balance = 7
  for (let i = 0; i < n; i++) {
    const change = yield { debit: i, unit: 'kg', credit: i * 3 }
    balance -= change
  }
  return balance
}
function reconcile(stream) {
  let change = 0
  while (true) {
    const row = stream.next(change)
    if (row.done) return row.value
    change = row.value.debit - row.value.credit
  }
}
const balance = reconcile(ledger(4096))
const rows = []
for (let i = 0; i < 1024; i++) rows.push({x: i})
let reads = 0
rows[713] = {get x() { reads++; return 12345 }}
rows[897] = {x: 'skip'}
const offset = n => x => {
  if (typeof x !== 'number') return {ok: false}
  return {ok: true, amount: x + n}
}
const adjust = offset(3)
function aggregate() {
  let sum = 0
  for (let i = 0; i < rows.length; i++) {
    const item = adjust(rows[i].x)
    if (item.ok) sum += item.amount
  }
  return sum
}
const adjusted = aggregate()
const input = 'Āa12:b3,'.repeat(160)
const pair = /([ab])(\d+)/g
const before = input.replace(pair, '$2:$1')
const answer = await tools.echo(12)
if (input.replace(pair, '$2:$1') !== before) throw Error('changed captures')
text([value, total, g.next(answer).value, balance, adjusted, reads].join(':'))
await tools.echo(13)
