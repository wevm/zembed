//@ typed-shared
const b = new SharedArrayBuffer(8, { maxByteLength: 16 })
const a = new Int32Array(b)
const v = new Int32Array(b, 4, 1)
Atomics.store(a, 1, 7)
text(String(Atomics.add(v, 0, 3)))
b.grow(16)
text([a.length, v.length, Atomics.load(a, 1), a[2]].join())
const w = Atomics.waitAsync(v, 0, 10)
text([Atomics.notify(a, 0), Atomics.notify(a, 1), await w.value].join())
//= 7
//= 4,1,10,0
//= 0,1,ok
//@ typed-sort-wrap
const wrapped = new Int8Array(1024)
for (let i = 0; i < wrapped.length; i++) wrapped[i] = i + 1
wrapped.sort()
text(String(wrapped.every((value, i) => value === (i >> 2) - 128)))
//= true
//@ typed-register-views
function total(view) {
  let sum = 0.25
  for (let i = 11; i < view.length; i++) sum += view[i]
  return sum
}
const bytes = new Uint8Array(521).fill(-3, 13, -2)
const view = new Uint8ClampedArray(bytes.buffer, 7, 491)
view.fill(6.5, 257, 303)
text([total(view), total(bytes)].join(':'))
let reads = 0
Object.defineProperty(view, 'length', { get() { reads++; return 309 } })
text([total(view), reads].join(':'))
//@ typed-buffer
const p = (...xs) => text(xs.map(String).join(' | '))
const b = new ArrayBuffer(8)
p(b.byteLength, b.maxByteLength, b.resizable, b.detached, b.immutable, Object.prototype.toString.call(b))
p(ArrayBuffer.isView(b), ArrayBuffer.isView(new Uint8Array(b)), ArrayBuffer.isView(new DataView(b)), ArrayBuffer.isView([]))
const s = b.slice(2, 6)
p(s.byteLength, b.slice(-3).byteLength, b.slice(6, 2).byteLength, ArrayBuffer.length, ArrayBuffer.name, typeof ArrayBuffer[Symbol.species])
const r = new ArrayBuffer(4, { maxByteLength: 16 })
const ru = new Uint8Array(r)
p(r.resizable, r.maxByteLength, ru.length)
r.resize(12)
p(r.byteLength, ru.length, ru[11])
r.resize(2)
p(r.byteLength, ru.length, ru[3])
const t = new Uint8Array([1, 2, 3, 4]).buffer
const moved = t.transfer()
p(t.detached, t.byteLength, moved.byteLength, new Uint8Array(moved).join(), t.transfer === ArrayBuffer.prototype.transfer)
const im = new Uint8Array([5, 6]).buffer.transferToImmutable()
p(im.immutable, im.byteLength, new Uint8Array(im).join(), new Uint8Array(1).buffer.sliceToImmutable(0, 1).immutable, new ArrayBuffer(3).transfer(1).byteLength)
//@ typed-construct
const p = (...xs) => text(xs.map(String).join(' | '))
const kinds = [Int8Array, Uint8Array, Uint8ClampedArray, Int16Array, Uint16Array, Int32Array, Uint32Array, Float16Array, Float32Array, Float64Array, BigInt64Array, BigUint64Array]
for (const K of kinds) {
  const a = new K(3)
  p(K.name, K.length, K.BYTES_PER_ELEMENT, K.prototype.BYTES_PER_ELEMENT, a.length, a.byteLength, a.byteOffset, a[0], Object.prototype.toString.call(a), a[Symbol.toStringTag])
}
const TA = Object.getPrototypeOf(Int8Array)
p(TA.name, TA.length, Object.getPrototypeOf(Int8Array.prototype) === TA.prototype, TA.prototype[Symbol.toStringTag], typeof TA.from, typeof TA.of)
p(new Uint8Array([1, 2, 300]).join(), new Int8Array([127, 128, -129]).join(), new Uint8ClampedArray([-5, 1.5, 2.5, 300, NaN]).join())
p(new Uint16Array(new Uint8Array([1, 2])).join(), new Float32Array(new Set([1.5, 2.25])).join(), new Int32Array({ length: 2, 0: 7, 1: '8' }).join())
const buf = new ArrayBuffer(16)
const v = new Int32Array(buf, 4, 2)
p(v.length, v.byteOffset, v.byteLength, v.buffer === buf, new Int32Array(buf, 8).length, new Uint8Array(buf).length)
p(Int8Array.of(1, 2, 3).join(), Int16Array.from([1, 2, 3], (x) => x * 2).join(), Uint8Array.from('123').join(), Uint8Array.from({ length: 2 }).join())
//@ typed-elements
const p = (...xs) => text(xs.map(String).join(' | '))
const f = new Float64Array(3)
f[0] = 1.5
f[1] = '2.5'
f[2] = { valueOf: () => 7 }
f[5] = 9
f[-1] = 3
f['1.5'] = 4
f['-0'] = 4
p(f.join(), f[5], f[-1], f['1.5'], f['-0'], 5 in f, 1 in f, '1.5' in f, Object.keys(f).join())
const b = new BigInt64Array(2)
b[0] = -5n
b[1] = 2n ** 64n + 3n
p(b.join(), typeof b[0], new BigUint64Array([-1n])[0], new BigInt64Array([2n ** 63n])[0])
const t = (f) => { try { return String(f()) } catch (e) { return e.name + ': ' + e.message } }
const u = new Uint32Array([1, 2, 3])
u.x = 'y'
p(JSON.stringify(u), JSON.stringify({ a: new Int8Array([1, -1]) }), Object.entries(u).join(';'), Object.getOwnPropertyNames(u).join())
p(t(() => delete u[0]), delete u[5], delete u.x, u.length)
const d = Object.getOwnPropertyDescriptor(u, 1)
p(d.value, d.writable, d.enumerable, d.configurable, Object.getOwnPropertyDescriptor(u, 9), u.hasOwnProperty(2), u.hasOwnProperty(3))
const h = new Float16Array([1.1, 65520, 1e-8, -0, 0.000061035])
p(h.join(), Object.is(h[3], -0), Math.f16round(1.1), Math.f16round(65519), Math.f16round(5.960464477539063e-8 / 2))
const out = []
for (const x of new Int16Array([4, 5])) out.push(x)
for (const k in new Int16Array([4, 5])) out.push(k)
p(out.join(), [...new Uint8Array([9, 8])].join(), Array.from(new Uint8Array([1, 2]).entries()).join(';'), [...new Uint8Array(2).keys()].join())
//@ typed-methods
const p = (...xs) => text(xs.map(String).join(' | '))
const a = new Int16Array([5, 1, 4, 2, 3])
p(a.at(-1), a.includes(4), a.indexOf(2), a.lastIndexOf(5), a.join('-'), a.toString(), a.toLocaleString(), a.find((x) => x > 3), a.findIndex((x) => x > 3), a.findLast((x) => x < 3), a.findLastIndex((x) => x < 3))
p(a.map((x) => x * 1000).join(), a.filter((x) => x % 2).join(), a.reduce((s, x) => s + x), a.reduceRight((s, x) => s + '' + x, ''), a.every((x) => x > 0), a.some((x) => x > 4))
p(a.slice(1, 3).join(), a.subarray(1, 3).join(), a.subarray(-2).byteOffset, a.toSorted().join(), a.toReversed().join(), a.with(0, 9).join(), a.join())
const s = a.slice().sort()
p(s.join(), a.slice().sort((x, y) => y - x).join(), new Float64Array([3, NaN, -0, 0, -1]).sort().join(), Object.is(new Float64Array([0, -0]).sort()[0], -0))
const c = new Uint8Array([1, 2, 3, 4, 5])
p(c.copyWithin(0, 3).join(), c.fill(7, 1, 3).join(), c.reverse().join(), c.fill(9).join())
const t = new Uint8Array(6)
t.set([1, 2], 1)
t.set(new Uint16Array([300, 4]), 4)
p(t.join(), t.subarray(2).fill(1).join(), t.join())
const sub = t.subarray(1, 4)
sub[0] = 42
p(t[1], sub.length, sub.buffer === t.buffer, a.entries().toString(), typeof a[Symbol.iterator], a[Symbol.iterator] === a.values)
p(new Float64Array([1, 2]).map((x) => x / 3).join(), Int8Array.prototype.map.call(new Int8Array([100]), (x) => x * 2).join(), new Uint8Array([1, 2, 3]).filter((x, i) => i).constructor.name)
//@ typed-errors
const t = (f) => { try { return String(f()) } catch (e) { return e.name + ': ' + e.message } }
text([
  t(() => Uint8Array(2)),
  t(() => new Uint8Array(-1)),
  t(() => new Int32Array(new ArrayBuffer(6))),
  t(() => new Int32Array(new ArrayBuffer(8), 2)),
  t(() => new Int32Array(new ArrayBuffer(8), 4, 2)),
  t(() => new (Object.getPrototypeOf(Int8Array))()),
  t(() => new BigInt64Array([1])),
  t(() => new Uint8Array([1n])),
  t(() => { const b = new BigInt64Array(1); b[0] = 1; return b[0] }),
  t(() => new Uint8Array(2).set([1, 2, 3])),
  t(() => new Uint8Array(2).set([1], -1)),
  t(() => Object.freeze(new Uint8Array(1))),
  t(() => Object.freeze(new Uint8Array(0)).length),
  t(() => Object.defineProperty(new Uint8Array(1), 0, { value: 5 })[0]),
  t(() => Object.defineProperty(new Uint8Array(1), 3, { value: 5 })),
  t(() => new ArrayBuffer(-1)),
  t(() => new ArrayBuffer(2, { maxByteLength: 1 })),
  t(() => new ArrayBuffer(2).resize(3)),
  t(() => { const b = new ArrayBuffer(4); b.transfer(); return new Uint8Array(b) }),
  t(() => { const b = new ArrayBuffer(4); const u = new Uint8Array(b); b.transfer(); return [u.length, u.byteLength, u[0]].join() }),
  t(() => { const b = new ArrayBuffer(4); const u = new Uint8Array(b); b.transfer(); return u.join() }),
  t(() => new Uint8Array(new ArrayBuffer(2).transferToImmutable()).fill(1)),
  t(() => ArrayBuffer.prototype.slice.call(new Uint8Array(1))),
  t(() => Int8Array.prototype.join.call([])),
  t(() => new Uint8Array(1).with(3, 1)),
].join('\n'))
//@ typed-dataview
const p = (...xs) => text(xs.map(String).join(' | '))
const d = new DataView(new ArrayBuffer(16), 2)
p(d.byteLength, d.byteOffset, Object.prototype.toString.call(d), DataView.length, d.buffer.byteLength)
d.setInt16(0, -2)
d.setUint16(2, 0x1234, true)
d.setFloat32(4, 1.5)
d.setFloat64(6, Math.PI, true)
p(d.getInt16(0), d.getUint16(0), d.getUint8(2), d.getUint8(3), d.getUint16(2), d.getUint16(2, true), d.getFloat32(4), d.getFloat64(6, true), d.getInt8(0))
d.setBigInt64(0, -3n)
d.setFloat16(8, 2.5)
p(d.getBigInt64(0), d.getBigUint64(0), d.getFloat16(8), d.getUint32(0, true), d.getInt32(4))
const t = (f) => { try { return String(f()) } catch (e) { return e.name + ': ' + e.message } }
p(t(() => d.getInt32(12)), t(() => d.getUint8(-1)), t(() => new DataView(new ArrayBuffer(2), 3)), t(() => DataView(new ArrayBuffer(1))), t(() => new DataView({})), t(() => d.setBigInt64(0, 1)))
//@ typed-base64
const p = (...xs) => text(xs.map(String).join(' | '))
const u = new Uint8Array([72, 101, 108, 108, 111, 255, 0])
p(u.toBase64(), u.toBase64({ alphabet: 'base64url' }), u.toBase64({ omitPadding: true }), u.toHex(), new Uint8Array([251, 255]).toBase64({ alphabet: 'base64url' }))
p(Uint8Array.fromBase64('SGVsbG8=').join(), Uint8Array.fromBase64('SGVsbG8').join(), Uint8Array.fromBase64(' S G V s\nbG8= ').join(), Uint8Array.fromBase64('-_8', { alphabet: 'base64url' }).join(), Uint8Array.fromHex('00ff7A').join())
const t = (f) => { try { return String(f()) } catch (e) { return e.name + ': ' + e.message } }
p(t(() => Uint8Array.fromBase64('SGVsbG8', { lastChunkHandling: 'strict' })), t(() => Uint8Array.fromBase64('SGVsbG9=')), t(() => Uint8Array.fromBase64('SGVsbG9=', { lastChunkHandling: 'strict' })), t(() => Uint8Array.fromHex('abc')), t(() => Uint8Array.fromHex('zz')), t(() => Uint8Array.fromBase64('SGVsbG8', { lastChunkHandling: 'stop-before-partial' }).join()))
const into = new Uint8Array(4)
const r = into.setFromBase64('SGVsbG8=')
const into2 = new Uint8Array(8)
const r2 = into2.setFromHex('cafe01')
p(r.read, r.written, into.join(), r2.read, r2.written, into2.join(), t(() => Uint8Array.prototype.toHex.call(new Int8Array(1))))
//@ typed-slow-paths
const p = (...xs) => text(xs.map(String).join(' | '))
const v = (x) => ({ valueOf: () => x })
const a = new Int32Array([1, 2, 3, 4, 5])
a[v(1)] = v(20)
a['2'] = v(30)
p(a.join(), a.at(v(-1)), a.slice(v(1), v(3)).join(), a.subarray(v(3)).join(), a.indexOf(4, v(1)), a.includes(30, v(3)), a.lastIndexOf(1, v(0)))
p(a.fill(v(7), v(3)).join(), a.copyWithin(v(0), v(3)).join(), a.with(v(0), v(-9)).join(), a.join(v('-')))
const b = new Uint8Array(4)
b.set({ length: 2, 0: v(9), 1: '8' }, v(1))
p(b.join(), new Uint8Array({ length: 3, 0: 1, 2: v(3) }).join(), new Float64Array(new ArrayBuffer(16), v(8)).length, new Uint8Array(v(3)).length)
p(new ArrayBuffer(v(5)).byteLength, new ArrayBuffer(2, { maxByteLength: v(9) }).maxByteLength, new DataView(new ArrayBuffer(8), v(2), v(3)).byteLength)
const d = new DataView(new ArrayBuffer(8))
d.setUint16(v(2), v(513))
p(d.getUint16(v(2)), d.getUint8(3), Uint8Array.from([1, 2], (x) => x * 3).join(), Int8Array.of(v(5), 6).join())
p(new Int16Array([3, 1, 2]).sort((x, y) => y - x).join(), new Float32Array([0.5, 0.25]).toSorted((x, y) => x - y).join(), new BigInt64Array([3n, -1n, 2n]).sort().join())
//@ typed-species
const p = (...xs) => text(xs.map(String).join(' | '))
class Bytes extends Uint8Array {
  sum() { return this.reduce((s, x) => s + x, 0) }
}
const b = new Bytes([1, 2, 3, 4])
const m = b.map((x) => x * 2)
const f = b.filter((x) => x > 1)
const s = b.slice(1)
const u = b.subarray(2)
p(b.sum(), m instanceof Bytes, m.sum(), f instanceof Bytes, f.join(), s instanceof Bytes, s.join(), u instanceof Bytes, u.join(), u.buffer === b.buffer)
p(Bytes.from([5, 6]) instanceof Bytes, Bytes.of(7).sum(), Object.getPrototypeOf(Bytes) === Uint8Array, b.constructor.name, b.length, Bytes.BYTES_PER_ELEMENT)
const x = new Uint8Array([1, 2, 3])
x.constructor = Float64Array
p(x.map((v) => v / 2).join(), x.slice(1).constructor.name, x.filter(() => true).constructor.name)
x.constructor = { [Symbol.species]: Int16Array }
const t = (f) => { try { return String(f()) } catch (e) { return e.name + ': ' + e.message } }
p(x.slice(0, 2).constructor.name, t(() => x.subarray(1)), t(() => x.subarray(2)), new Uint8Array(4).subarray(2).length)
x.constructor = undefined
p(x.slice().constructor.name)
class Buf extends ArrayBuffer {}
const bb = new Buf(4)
p(bb instanceof Buf, bb.slice(1) instanceof Buf, bb.slice(1).byteLength, ArrayBuffer[Symbol.species] === ArrayBuffer, Uint8Array[Symbol.species] === Uint8Array)
class View extends DataView {}
p(new View(new ArrayBuffer(4), 1).byteLength, Object.getPrototypeOf(Int8Array.prototype) === Object.getPrototypeOf(Float64Array.prototype))
//@ typed-resizable
const p = (...xs) => text(xs.map(String).join(' | '))
const r = new ArrayBuffer(8, { maxByteLength: 32 })
const all = new Uint16Array(r)
const fixed = new Uint16Array(r, 2, 2)
const tail = new Uint8Array(r, 4)
const dv = new DataView(r, 2)
p(all.length, fixed.length, tail.length, dv.byteLength)
r.resize(16)
all.fill(1)
p(all.length, fixed.length, tail.length, dv.byteLength, all.byteLength, tail.byteOffset)
r.resize(3)
p(all.length, fixed.length, fixed.byteLength, fixed.byteOffset, tail.length, tail.byteOffset, all.join())
const t = (f) => { try { return String(f()) } catch (e) { return e.name + ': ' + e.message } }
p(t(() => fixed.join()), t(() => dv.byteLength), t(() => tail[0]), t(() => [...fixed]), t(() => fixed.fill(1)))
r.resize(12)
p(fixed.join(), all.length, all.subarray(2).length, new Uint8Array(r, 8).length)
const moved = r.transfer(20)
p(r.detached, moved.resizable, moved.maxByteLength, moved.byteLength, all.length, all.byteOffset, r.transferToFixedLength === undefined)
const fx = new ArrayBuffer(4, { maxByteLength: 8 }).transferToFixedLength()
p(fx.resizable, fx.byteLength, t(() => fx.resize(2)))
//@ typed-generic
const p = (...xs) => text(xs.map(String).join(' | '))
const a = new Uint8Array([3, 1, 2])
p(Array.prototype.join.call(a, '+'), Array.prototype.map.call(a, (x) => x * 2).join(), Array.isArray(a), [].concat(a).length, Array.from(a).join(), [...a, 4].join())
p(Object.keys(a).join(), Object.values(a).join(), JSON.stringify(Object.assign({}, a)), JSON.stringify({ ...a }), Object.entries(new Int8Array([-1])).join())
p(String(a), `${a}`, a + '', a.toString === Array.prototype.toString, Object.prototype.toString.call(new DataView(new ArrayBuffer(1))), Reflect.ownKeys(a).join())
p(Object.isFrozen(new Uint8Array(0)), Object.isFrozen(a), Object.isSealed(a), Object.isExtensible(a), Reflect.has(a, 1), Reflect.has(a, 5), Reflect.get(a, 2))
const o = Object.create(a)
p(o[1], o.length, 'length' in a, a.hasOwnProperty('length'), Object.getOwnPropertyDescriptor(Object.getPrototypeOf(Int8Array).prototype, 'length').get.name)
const m = new Map([[a, 1]])
const seen = []
a.forEach((x, i, arr) => seen.push(x + ':' + i + ':' + (arr === a)))
p(m.get(a), seen.join(), a.entries().next().value.join(), typeof a.keys().next, Symbol.iterator in a)
p(new Float64Array([NaN]).includes(NaN), new Float64Array([NaN]).indexOf(NaN), new Float32Array([-0]).includes(0), new BigUint64Array([5n]).includes(5n), new BigInt64Array([-1n]).indexOf(-1n), new Int8Array([1]).includes(1n))
