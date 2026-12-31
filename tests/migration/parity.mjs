/**
 * @module Differential cells against the official TypeScript printer, seeded by index. RUNNER is `js_sim`,
 * whose mode `pairs` runs each module beside what the printer made of it.
 */
import assert from 'node:assert/strict'
import { execFileSync } from 'node:child_process'
import { createRequire } from 'node:module'

const [, , runner, first = '0', count = '4096'] = process.argv
const tsc = createRequire(import.meta.url)('typescript')
assert.equal(tsc.version, '6.0.3')

// Vary grammar and evaluation order independently of values. Every seed replays alone.
function program(seed) {
  let state = (seed + 1) >>> 0
  function pick(...choices) {
    state ^= state << 13
    state ^= state >>> 17
    state ^= state << 5
    return choices[(state >>> 0) % choices.length]
  }
  const calls = pick(0, 0, 0, 1, 2)
  const throws = pick(false, false, false, false, true)
  const type = pick('number', 'N', 'T<N>', '(N & number)', 'N | never',
    'ReturnType<() => N>', '{[K in "a"]: N}["a"]', 'N extends number ? N : never')
  const declaration = pick('type N = number;', 'type N = number | never;')
  const fn = pick('function f<A>(v:A):A{return v}', 'const f=<A,>(v:A):A=>v;',
    'const f=(v:N=3):N=>v;', 'const f=(v?:N)=>v ?? 4;')
  let expr = pick('x', 'o.n', 'o["n"]!', 'o?.n', 'f<N>(x)', 'o.m<T<N>>(x)',
    '<number>x', '(f<N>)(x)', '((z:N):z is N=>true)(x) ? x : 0')
  const depth = pick(1, 2, 3, 4, 5, 6)
  for (let i = 0; i < depth; i++) {
    const op = pick('+', '-', '*', '^', '>>', '%', '|', '&')
    expr = pick(`(${expr} as ${type})`, `(${expr} satisfies N)`, `(${expr})!`,
      `f<${type}>(${expr})`, `(${expr} ${op} ${i + 2})`, `(${expr} < x ? x : x+1)`,
      `((y:N):N=>y+${i})(${expr})`, `([${expr}] as const)[0]`, `o.m<N>(${expr})`)
  }
  const receiver = pick('const o={n:x+1,m<A>(v:A):A{return v}};',
    'class C {declare unused:N; readonly n:N=x+1; m<A>(v:A):A{return v}} const o=new C();',
    'interface Box {n:N;m<A>(v:A):A} const o:Box={n:x+1,m<A>(v:A){return v}};')
  const lines = [declaration, 'type T<A>=A;', fn, `let x:${type}=${seed};`,
    receiver, `let n:N=${expr};`]
  for (let i = 0; i < calls; i++) {
    const name = pick('first', 'second', 'echo')
    lines.push(`n += await tools.${name}({n,i:${i}}) as N;`)
  }
  lines.push(throws ? `throw new RangeError('seed-${seed}:'+n);` : 'text(n);')
  return { seed, ts: `{\n${lines.join('\n')}\n}`, calls, throws }
}

function batch(start, length) {
  const rows = Array.from({ length }, (_, i) => program(start + i))
  // ESNext retains every runtime expression. Separators isolate independent modules.
  const result = tsc.transpileModule(rows.map(r => r.ts).join('\n__split__();\n'), {
    compilerOptions: { target: tsc.ScriptTarget.ESNext, module: tsc.ModuleKind.ESNext,
      moduleDetection: tsc.ModuleDetectionKind.Legacy, alwaysStrict: false, ignoreDeprecations: '6.0' },
    reportDiagnostics: true,
  })
  assert.deepEqual(result.diagnostics.map(d => d.messageText), [], `seed ${start}`)
  const output = result.outputText.split('__split__();')
  assert.equal(output.length, length)
  const input = rows.map((row, i) => JSON.stringify({ ...row, js: output[i] })).join('\n')
  execFileSync(runner, ['pairs'], { input: input + '\n', timeout: 30000, stdio: ['pipe', 'inherit', 'inherit'] })
}

const end = Number(first) + Number(count)
assert.ok(Number.isInteger(Number(first)) && Number(first) >= 0)
assert.ok(Number.isInteger(end) && end <= 2 ** 32 && Number(count) > 0)
for (let i = Number(first); i < end; i += 512) batch(i, Math.min(end - i, 512))
console.log(`TypeScript ${tsc.version}: ${count} cells from ${first} matched`)
