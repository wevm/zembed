//@ surface
const proto = Object.getPrototypeOf
const names = (o) => (o == null ? '-' : Object.getOwnPropertyNames(o).join(','))
const roots = [
  'Object', 'Function', 'Array', 'String', 'Number', 'Boolean', 'Symbol', 'Promise', 'Map', 'Set',
  'WeakMap', 'WeakSet', 'WeakRef', 'FinalizationRegistry', 'RegExp', 'Date', 'Error', 'TypeError',
  'RangeError', 'SyntaxError', 'ReferenceError', 'EvalError', 'URIError', 'InternalError',
  'AggregateError', 'Proxy',
]
const lines = [['globalThis', globalThis], ['Math', Math], ['JSON', JSON], ['Reflect', Reflect]]
for (const name of roots) {
  if (typeof globalThis[name] !== 'function') continue
  lines.push([name, globalThis[name]])
  if (globalThis[name].prototype) lines.push([name + '.prototype', globalThis[name].prototype])
}
lines.push(['Iterator.prototype', proto(proto([][Symbol.iterator]()))])
lines.push(['Generator.prototype', proto(function* () {}).prototype])
text(lines.map(([name, o]) => name + ' ' + names(o)).join('\n'))
