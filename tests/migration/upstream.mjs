/** @module Execute pinned compiler examples and Code Mode transcripts on both cell hosts. */
import assert from 'node:assert/strict'
import { execFileSync } from 'node:child_process'
import * as fs from 'node:fs'
import { createRequire } from 'node:module'

export function upstream(root, run) {
  const lock = fs.readFileSync('oracle.lock', 'utf8')
  function read(repo, file) {
    const pin = lock.match(new RegExp(`^${repo} +\\S+ +(\\w+)`, 'm'))[1]
    return execFileSync('git', ['-C', `${root}/${repo}`, 'show', `${pin}:${file}`], { encoding: 'utf8' })
  }
  const totals = {}
  const failures = []
  function count(name) { totals[name] = (totals[name] ?? 0) + 1 }
  function check(name, source, expected = '', language = 'ts') {
    count(expected === null ? 'reject' : 'execute')
    const { status, report } = run({ source, language })
    if (expected === null) {
      if (status === 2 && report.error.includes('SyntaxError:') && !report.calls.length) return
    } else if (status === 1 && report.output.map(o => o.text).join('\n') === expected) return
    failures.push({ name, expected, report, source: source.slice(0, 140) })
  }

  const suite = { check, count, read, run }
  djsCompiler(suite)
  djsCorpus(suite, { root, lock })
  ibexCompiler(suite)
  unchecked(suite)
  console.log(totals)
  assert.deepEqual(failures, [])
  assert.deepEqual(totals, {
    execute: 103, runtime: 35, reject: 83, strip: 12, harness: 2, jsGap: 1,
  })
}

function djsCompiler(suite) {
  const { check, count, read } = suite
  const rust = read('djs', 'crates/djs-core/src/compiler/ts_tests.rs')
  for (const group of rust.matchAll(/^fn (\w+)\(\) \{([\s\S]*?)^\}/gm)) {
    const [, name, body] = group
    if (name === 'ts_needs_the_flag') {
      for (const [s] of body.matchAll(/^ +".*"(?=,)/gm)) check(name, JSON.parse(s), null, 'js')
    }
    for (const row of body.matchAll(/\(\s*("(?:[^"\\]|\\.)*"),\s*("(?:[^"\\]|\\.)*")/g)) {
      const src = JSON.parse(row[1])
      if (name === 'ts_strip') count('strip')
      else if (name.endsWith('_errors')) check(name, src, null)
      else if (['ts_enums', 'ts_namespaces', 'ts_parameter_properties'].includes(name)) {
        count('runtime')
        check(name, `(function(){${src}\n})`, null)
      } else {
        const expected = JSON.parse(row[2])
        assert.ok(expected.startsWith('=> '))
        check(name, `text((function(){${src}\n})())`, expected.slice(3))
      }
    }
  }

  const sandbox = read('djs', 'js/test/sandbox.test.ts')
  check('djs syntax', sandbox.match(/ts.run\("(const x: = 1)"/)[1], null)
  check('djs flag', sandbox.match(/js.run\("(let x: number = 1)"/)[1], null, 'js')
  check('djs decorator', sandbox.match(/const src = "(.*m\(@d a: number.*)";/)[1], null)
  count('runtime')
  const example = sandbox.match(/ts.run\("(enum E .*?)"/)[1]
  check('djs sandbox enum', `(function(){${example}})`, null)
}

function djsCorpus(suite, options) {
  const { check, count, read } = suite
  const { root, lock } = options
  const pin = lock.match(/^djs +\S+ +(\w+)/m)[1]
  const files = execFileSync('git', ['-C', `${root}/djs`, 'ls-tree', '-r', '--name-only', pin,
    'tests'], { encoding: 'utf8' }).split('\n').filter(f =>
      f.endsWith('.ts') || /\/dquickts\/typescript\/.*\.js$/.test(f))
  assert.equal(files.length, 50)
  for (const file of files) {
    if (file.includes('/strip-types/')) { count('strip'); continue }
    if (file.includes('/bench/')) { count('harness'); continue }
    const src = read('djs', file)
    if (file.includes('_syntax_')) check(file, src, null, file.endsWith('.js') ? 'js' : 'ts')
    else if (/enum|namespace|parameter.propert|codemode-tools|test_classes/.test(file)) {
      count('runtime')
      check(file, `(async function(){${src}\n})`, null)
    } else if (file.includes('/dquickts/')) check(file, src)
    else {
      const expected = read('djs', file.replace(/\.ts$/, '.expected')).trimEnd()
      const body = `const show = x => typeof x === 'object' ? JSON.stringify(x) : String(x);
        const console = {log(...a){text(a.map(show).join(' '))}};
        const result = await (async function(){${src}\n})();
        if(result === undefined) text('=== completed');
        else { text('=== return'); text(show(result)) }`
      check(file, body, expected)
    }
  }
}

function ibexCompiler(suite) {
  const { check, count, read } = suite
  const ibex = file => read('ibex', `crates/ibex-compile/src/${file}.rs`)
  const add = ibex('tests').match(/compile_source\("(interface X[^"\n]+)"/)[1]
  check('ibex annotations', `${add} text(add(20,22))`, '42')
  const es = ibex('es2024_tests')
  const tag = es.split('// 4b. TypeScript wrapper')[1].match(/r#"([\s\S]*?)"#,\s*"203",/)[1]
  check('ibex receiver', `${tag}\ntext(await benchMain())`, '203')
  const exports = es.split('fn export_stripping_and_typescript_extensions()')[1].split('\n}')[0]
  for (const [, src, expected] of exports.matchAll(/check_options\(\s*"(.*?)",\s*"(.*?)"/g)) {
    // Cells have no module loader. Replace the enum with its runtime value for the cast case.
    const body = src.replaceAll(/export (default )?/g, '').replace('enum E{A=2,B}', 'const E={B:3}')
    check('ibex export body', `${body} text(benchMain())`, expected)
  }
  const runtime = es.split('fn typescript_enums_namespaces_and_jsx_regressions()')[1].split('\n}')[0]
  const transforms = [
    ...Array.from(runtime.matchAll(/check_options\(\s*(".*?"),\n/g), m => JSON.parse(m[1])),
    ...Array.from(ibex('tests').matchAll(/"input\.tsx?",\s*"(.*?)",/g), m => m[1]),
    ibex('const_prop_tests').split('fn ts_enum_member')[1].match(/r#"([\s\S]*?)"#/)[1],
    read('ibex', 'tests/conformance.mjs').match(/name: 'typescript-full'.*src: `([^`]+)`/)[1],
    read('ibex', 'crates/ibex-vm/tests/pass10_regressions.rs').match(/let ts_src = r#"([\s\S]*?)"#/)[1],
    read('ibex', 'crates/ibex-vm/tests/error_stack.rs').split('fn typescript_exact_original')[1]
      .match(/interface Config [\s\S]*?(?=\n";)/)[0].replaceAll('\\"', '"'),
  ]
  assert.equal(transforms.length, 9)
  for (const source of transforms) {
    count('runtime')
    check('ibex runtime transform', source, null)
  }
  const cast = ibex('const_prop_tests').split('fn check_boundaries_does_not_fold')[1]
  check('unchecked cast', cast.match(/r#"([\s\S]*?)"#/)[1] + '\ntext(benchMain())', '7bad')
}

// Ibex can insert runtime checks. For the same bodies without checks, compare with tsc.
function unchecked(suite) {
  const { check, count, read, run } = suite
  const tsc = createRequire(import.meta.url)('typescript')
  const boundary = read('ibex', 'crates/ibex-compile/tests/boundary_truth.rs')
  const bodies = [
    ...Array.from(boundary.matchAll(/let src\w* = r#"([\s\S]*?)"#;/g), m => m[1]),
    ...Array.from(boundary.matchAll(/("[^"\n]*export default [^"\n]*;[^"]*")/g), m => JSON.parse(m[1]))
      .filter(s => !s.includes('import ') && !s.includes('{bad}')),
  ]
  for (const body of bodies) {
    const src = body.replaceAll(/export \{.*?\};/g, '').replaceAll('export default ', 'const result = ')
      .replaceAll('export ', '')
    // Invoke a function export. Its original source text includes the annotations.
    const finish = body.includes('export default ') ?
      'return typeof result === "function" ? result(41) : result' : 'return ov(arrowFn(21))'
    const source = `try {text(String(await (async function(){${src}\n${finish}\n})()))}catch(e){text(e.name)}`
    const erased = tsc.transpileModule(source, {
      compilerOptions: { target: tsc.ScriptTarget.ESNext }, reportDiagnostics: true,
    })
    assert.deepEqual(erased.diagnostics.map(d => d.messageText), [], source)
    const plain = run({ source: erased.outputText })
    if (src.includes('super[k]')) {
      // The JavaScript backend itself rejects this computed super access.
      assert.match(plain.report.error, /invalid use of 'super'/)
      assert.match(run({ source, language: 'ts' }).report.error, /invalid use of 'super'/)
      count('jsGap')
      continue
    }
    assert.equal(plain.status, 1, source)
    assert.equal(plain.report.output.length, 1)
    check('ibex unchecked', source, plain.report.output[0].text)
  }
  assert.equal(bodies.length, 45)
}
