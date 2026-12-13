/** @module Check library selection and sandbox state across recycled cells. */
export function isolation(lib, { check, connected }) {
  const web = `text([typeof fetch, typeof Headers, typeof URL, typeof TextEncoder,
  typeof AbortController, typeof ReadableStream, typeof crypto])`
  if (lib === 'esnext') check(web, JSON.stringify(Array(7).fill('undefined')))
  else check(web, JSON.stringify([...Array(6).fill('function'), 'object']))

  if (lib !== 'node') {
    check(`text([typeof require,typeof process,typeof Buffer,typeof global,typeof setImmediate])`,
      JSON.stringify(Array(5).fill('undefined')))
    check(`await import('node:fs')`, {
      error: 'SyntaxError: unsupported syntax\n    at <cell>:1:7\n',
    })
    return
  }

  check(`const codes = []
    for (const run of [() => require('node:net'), () => require('net'),
      () => require('child_process').spawnSync('unavailable')]) {
      try { run() } catch (error) { codes.push(error.code) }
    }
    process.env.LOCAL = 'cell'
    text(codes)`, '["ERR_UNKNOWN_BUILTIN_MODULE","MODULE_NOT_FOUND","ENOSYS"]')
  check(`text([typeof process.env.LOCAL, require('os').tmpdir()])`, '["undefined","/tmp"]')
  check(`const fs = require('node:fs')
    fs.writeFileSync('a', Buffer.from('private'))
    text([process.cwd(), await (await import('fs/promises')).readFile('a','utf8')])`,
    '["/work","private"]')
  check(`text(require('fs').existsSync('a'))`, 'false')
  const source = `const fs = require('fs')
    fs.writeFileSync('/tmp/a', 'one')
    fs.renameSync('/tmp/a', '/tmp/b')
    fs.appendFileSync('/tmp/b', 'two')
    text([process.cwd(), process.env.PROJECT, fs.readFileSync('/tmp/b','utf8')])`
  connected(source, '["/project","local","onetwo"]')
}
