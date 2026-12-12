//@ bigint-literals
const p = (...xs) => text(xs.map(String).join(' | '))
p(0n, 1n, -1n, 123456789012345678901234567890n, 0x1fn, 0o17n, 0b101n, 1_000n, 0xFFFF_FFFF_FFFF_FFFFn)
p(typeof 1n, typeof Object(1n), 10n.toString(), (255n).toString(16), (-255n).toString(2), (2n ** 100n).toString(36))
//@ bigint-arith
const p = (...xs) => text(xs.map(String).join(' | '))
p(2n + 3n, 2n - 3n, -7n * 6n, 7n / 2n, -7n / 2n, 7n % 3n, -7n % 3n, 7n % -3n, 2n ** 64n, (-2n) ** 63n, 0n ** 0n)
p(123456789n * 987654321n * 192837465n * 564738291n, (10n ** 40n) / (10n ** 20n + 7n), (10n ** 40n) % (10n ** 20n + 7n))
p(-(5n), -(0n), ~5n, ~-1n, ~0n)
let a = 5n
a++
a--
++a
--a
a += 10n
a *= 3n
a -= 1n
p(a)
//@ bigint-bitwise
const p = (...xs) => text(xs.map(String).join(' | '))
p(12n & 10n, 12n | 10n, 12n ^ 10n, -12n & 10n, -12n | 10n, -12n ^ 10n, -12n & -10n, -12n | -10n, -12n ^ -10n)
p(1n << 100n, -1n << 3n, 256n >> 4n, -256n >> 4n, -1n >> 100n, -5n >> 1n, 5n >> -1n, 5n << -1n, -5n << -1n)
p((2n ** 70n - 1n) & (2n ** 64n + 3n), (2n ** 70n) | 1n, -(2n ** 70n) ^ 12345n)
//@ bigint-compare
const p = (...xs) => text(xs.map(String).join(' | '))
p(1n < 2n, 2n < 1n, -1n < 0n, 1n == 1, 1n === 1, 1n == '1', 1n == 1.5, 0n == '', 0n == false, 1n == true, 2n > 1, 1 < 2n)
p(1n < 1.5, 2n > 1.5, 1n < '2', '10' > 9n, 1n < NaN, 1n > NaN, 2n ** 64n > 1e19, 2n ** 64n < 1e20, -3n < -2.5)
p(1n == 'x', 1n < 'x', 1n >= Infinity, 1n > -Infinity, Object.is(0n, -0n), [1n, 2n].includes(2n), [0n].indexOf(0n))
p(new Set([1n, 1n, 2n]).size, new Map([[3n, 'a']]).get(3n), 1n !== 1n, 10n ** 20n === 10n ** 20n)
//@ bigint-conversions
const p = (...xs) => text(xs.map(String).join(' | '))
p(BigInt(10), BigInt(-0), BigInt('  42  '), BigInt('0x10'), BigInt('0b11'), BigInt('0o7'), BigInt(''), BigInt(true), BigInt('-12'))
p(Number(2n ** 53n + 1n), Number(-(2n ** 70n)), Number(12n), parseInt('12n'), String(12n), `${-3n}`, 3n + '', '' + 4n, [5n, 6n].join())
p(BigInt(Number.MAX_SAFE_INTEGER) + 2n, BigInt(1e21), Boolean(0n), Boolean(1n), !0n, 0n ? 'y' : 'n', 1n && 'yes')
p(BigInt.asUintN(8, 257n), BigInt.asIntN(8, 255n), BigInt.asIntN(64, 2n ** 63n), BigInt.asUintN(64, -1n), BigInt.asIntN(0, 5n), BigInt.asUintN(1, 3n))
p((123n).toLocaleString(), 5n.valueOf(), Object(7n) + 1n, typeof Object(7n).valueOf(), Object(7n) == 7n)
p(Number(Number.MAX_VALUE) === Number(BigInt(Number.MAX_VALUE)), Number(2n ** 1024n), Number(2n ** 1023n * 3n / 2n))
//@ bigint-errors
const t = (f) => { try { return String(f()) } catch (e) { return e.name + ': ' + e.message } }
text([
  t(() => 1n + 1), t(() => 1 - 1n), t(() => +1n), t(() => 1n / 0n), t(() => 1n % 0n), t(() => 2n ** -1n),
  t(() => 1n >>> 0n), t(() => BigInt(1.5)), t(() => BigInt(NaN)), t(() => BigInt('1.5')), t(() => BigInt('abc')),
  t(() => new BigInt(1)), t(() => BigInt(Symbol())), t(() => BigInt(undefined)), t(() => BigInt(null)),
  t(() => Math.max(1n)), t(() => JSON.stringify({ a: 1n })), t(() => (1n).toString(1)), t(() => BigInt.prototype.toString.call(1)),
  t(() => 1n < Symbol()), t(() => isNaN(1n)), t(() => 1n * 'x'), t(() => BigInt('0x')), t(() => [3n, 1n, 2n].sort().join()),
].join('\n'))
//@ bigint-objects
const p = (...xs) => text(xs.map(String).join(' | '))
const o = { [10n]: 'ten' }
p(o[10n], o['10'], Object.keys(o), [1, 2, 3][1n], typeof BigInt.prototype, BigInt.length, BigInt.name)
p(Object.prototype.toString.call(1n), Object.prototype.toString.call(Object(1n)), BigInt.prototype[Symbol.toStringTag])
p(JSON.stringify({ a: 1n }, (k, v) => (typeof v === 'bigint' ? v.toString() : v)))
BigInt.prototype.toJSON = function () { return this.toString() + 'n' }
p(JSON.stringify([1n, { b: 2n }]))
delete BigInt.prototype.toJSON
p(1n instanceof BigInt, Object(1n) instanceof BigInt, Object.getPrototypeOf(1n) === BigInt.prototype)
//@ bigint-large
const p = (...xs) => text(xs.map(String).join(' | '))
let f = 1n
for (let i = 1n; i <= 200n; i++) f *= i
const s = f.toString()
p(s.length, s.slice(0, 20), s.slice(-10), f % 1000000007n, f / (f / 3n), BigInt(s) === f, (f >> 500n).toString(16).slice(0, 12))
let fib = [0n, 1n]
for (let i = 0; i < 500; i++) fib.push(fib[fib.length - 1] + fib[fib.length - 2])
p(fib[500].toString().length, fib[500] % 999999937n, (fib[500] * fib[499] - fib[501] * fib[498]).toString())
p((3n ** 333n).toString(7).length, ((2n ** 4000n) - 1n).toString(2).length, (-(10n ** 77n)).toString(36))
//@ bigint-limits
const t = (f) => { try { return String(f()) } catch (e) { return e.name + ': ' + e.message } }
text([t(() => 2n ** 10000000n), t(() => (1n << 2000000n)), t(() => 1n << (2n ** 64n)), t(() => (2n ** 1000000n).toString().length)].join('\n'))
//@ bigint-division-addback
// Each pair makes Knuth's algorithm D overestimate a quotient digit and add the divisor back.
const pairs = [
  [0x7fffffff800000000000000000000000n, 0x800000000000000000000001n],
  [0xc0c740881beda48aae54273e7e71678n, 0x80000000128b2f33ffffffffn],
  [0x1b7b3ae63a26881c315d7c07c9098a0dn, 0x800000010ed90475ffffffffn],
]
text(pairs.map(([u, v]) => [u / v, u % v, -u / v, u % -v, (u / v) * v + u % v === u].join(' ')).join('\n'))
//@ bigint-pow-near-limit
const r = 3n ** 524300n
text(String(r % 1000000007n) + ' ' + r.toString(16).length)
