/** @module Check module aliases, imports and strict assertions. */

export function modules(check) {
  check(`const names = require('module').builtinModules
    if (require('path/posix') !== require('path').posix) throw Error('path.posix')
    for (const name of names) {
      if (require(name) !== require('node:' + name)) throw Error(name)
    }
    text(names.slice().sort())`, JSON.stringify([
      'assert', 'assert/strict', 'buffer', 'child_process', 'crypto', 'events', 'fs', 'fs/promises',
      'module', 'os', 'path', 'path/posix', 'process', 'querystring', 'string_decoder', 'timers',
      'timers/promises', 'url', 'util', 'zlib',
    ]))
  check(`const failures = []
    for (const name of require('module').builtinModules) {
      for (const id of [name, 'node:' + name]) {
        try {
          if ((await import(id)).default !== require(id)) failures.push([id, 'wrong default'])
        } catch (e) { failures.push([id, e.message]) }
      }
    }
    text(failures)`, '[]')
  check(`const strict = require('assert/strict')
    require('assert').equal(1, '1')
    try { strict.equal(1, '1') } catch (e) { text([e.name, e.code]) }`,
    '["AssertionError","ERR_ASSERTION"]')
}
