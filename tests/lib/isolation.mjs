/** @module Check library selection and sandbox state across recycled cells. */
export function isolation(lib, { check, connected }) {
  const web = `text([typeof fetch, typeof Headers, typeof URL, typeof TextEncoder,
  typeof AbortController, typeof ReadableStream, typeof crypto])`
  if (lib === 'esnext') check(web, JSON.stringify(Array(7).fill('undefined')))
  else check(web, JSON.stringify([...Array(6).fill('function'), 'object']))

  const sourceWithGrants = `const bytes = await files.readFile('a')
    text([files === sandbox.fs && typeof fs === 'undefined', z === await import('zembed'),
      z.custom === sandbox.custom,
      z.denied === undefined, bytes instanceof Uint8Array, ...bytes])
    import { fs as files } from 'zembed'
    import * as z from 'zembed'`
  check(sourceWithGrants, '[true,true,true,true,true,0,255]', {
    grants: ['custom', 'fs'],
    call: { id: 1, tool: 'fs.readFile', input: '{"path":"a"}' }, value: [0, 255],
  })
  check(sourceWithGrants, { error: "SyntaxError: module 'zembed' has no export 'fs'" }, {
    grants: ['custom'],
  })
  check(`text('must not run'); import {js, missing} from 'zembed'`, {
    error: "SyntaxError: module 'zembed' has no export 'missing'",
  }, { grants: ['js'] })
  check(`import {js as script, Math as tool} from 'zembed'
    text([typeof globalThis.js, script === sandbox.js, typeof fs, Math.max(2,3), tool !== Math])`,
    '["undefined",true,"undefined",3,true]', { grants: ['js', 'Math'] })

  if (lib !== 'node') {
    check(`text([typeof require,typeof process,typeof Buffer,typeof global,typeof setImmediate])`,
      JSON.stringify(Array(5).fill('undefined')))
    check(`await import('node:fs')`, {
      error: "ReferenceError: could not load module 'node:fs'",
    })
    check(`text('must not run'); import {readFile} from 'node:fs/promises'`, {
      error: "ReferenceError: could not load module 'node:fs/promises'",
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
  check(`import fs from 'node:fs'
    import * as promises from 'node:fs/promises'
    import {readFile as read} from 'node:fs/promises'
    fs.writeFileSync('a', Buffer.from('private'))
    text([process.cwd(), promises === await import('fs/promises') && promises.readFile === read,
      await (await import('fs/promises')).readFile('a','utf8')])`,
    '["/work",true,"private"]')
  check(`text('must not run'); import {missing} from 'node:fs'`, {
    error: "SyntaxError: module 'node:fs' has no export 'missing'",
  })
  check(`text(require('fs').existsSync('a'))`, 'false')
  const source = `const fs = require('fs')
    fs.writeFileSync('/tmp/a', 'one')
    fs.renameSync('/tmp/a', '/tmp/b')
    fs.appendFileSync('/tmp/b', 'two')
    text([process.cwd(), process.env.PROJECT, fs.readFileSync('/tmp/b','utf8')])`
  connected(source, '["/project","local","onetwo"]')
}
