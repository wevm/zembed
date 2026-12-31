// Two 256 KiB arrays for tests/migration/check.mjs. Distinct multipliers keep either from compressing
// against the other, and only the second is live at the call.
function build(step) {
  const a = new Uint32Array(65536)
  for (let i = 0; i < a.length; i++) a[i] = Math.imul(i + 1, step)
  return a
}
const dead = build(2246822519)
const live = build(2654435761)
const k = dead[0]
Array.prototype.tag = 73
const answer = await tools.echo(12)
if ([].tag !== 73) throw Error('lost private prototype')
text([k, live[0], live[65535], answer].join(':'))
