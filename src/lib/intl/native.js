// Realm initializer.
// The engine's Intl surface (ECMA-402): Intl.getCanonicalLocales, Intl.Locale, Intl.Collator,
// Intl.NumberFormat, Intl.PluralRules, String.prototype.localeCompare and the toLocaleString
// methods of Number and BigInt. Each constructor reads
// its options in the spec's order into a raw option list, and `src/intl` (Zig) resolves and
// formats through the hidden `__zembedIntl` native, which only the image builder installs.
// Ported from djs's builtins/intl.ts (nanocode 3696f9d0, MIT or Apache-2.0, Copyright Earendil
// Inc, src/intl/LICENSE-djs). Lists are name U+0002 value pairs joined by U+0001. A resolved value is
// a string, a number (#12), a boolean (!t, !f) or a list (@a,b).
(() => {
  'use strict';
  const native = globalThis.__zembedIntl;
  // The image builder installs the formatter in the first realm and createRealm in each child
  // realm, where this script runs again as a realm initializer. Guest code never sees it.
  delete globalThis.__zembedIntl;
  // An image without the polyfill gets its own Intl namespace object.
  const Intl = globalThis.Intl ?? Object.defineProperty({}, Symbol.toStringTag, {
    __proto__: null, value: 'Intl', writable: false, enumerable: false, configurable: true,
  });
  if (globalThis.Intl === undefined) {
    Object.defineProperty(globalThis, 'Intl', { __proto__: null, value: Intl, writable: true, enumerable: false, configurable: true });
  }
  // The polyfill's supportedValuesOf('currency') probes the global NumberFormat for each code
  // its DisplayNames names. Record its answer while the polyfill's NumberFormat still stands,
  // so the list keeps matching DisplayNames, such as XAD, which ICU has no name for.
  const supportedValuesOf = Intl.supportedValuesOf;
  if (typeof supportedValuesOf === 'function') {
    const currencies = supportedValuesOf('currency');
    const copy = Function.prototype.call.bind(Array.prototype.slice);
    Object.defineProperty(Intl, 'supportedValuesOf', {
      __proto__: null, writable: true, enumerable: false, configurable: true,
      value: {
        supportedValuesOf(key) {
          if (key === 'currency') return copy(currencies);
          return supportedValuesOf(key);
        },
      }.supportedValuesOf,
    });
  }
  const uncurry = (f) => Function.prototype.call.bind(f);
  const defineProperty = Object.defineProperty;
  const getPrototypeOf = Object.getPrototypeOf;
  const objectCreate = Object.create;
  const isPrototypeOf = uncurry(Object.prototype.isPrototypeOf);
  const slotGet = uncurry(WeakMap.prototype.get);
  const slotSet = uncurry(WeakMap.prototype.set);
  const indexOf = uncurry(String.prototype.indexOf);
  const slice = uncurry(String.prototype.slice);
  const numberValue = uncurry(Number.prototype.valueOf);
  const bigintValue = uncurry(BigInt.prototype.valueOf);
  const bigintText = uncurry(BigInt.prototype.toString);
  const functionText = uncurry(Function.prototype.toString);
  const symbolText = uncurry(Symbol.prototype.toString);
  const objectIs = Object.is;
  const toPrimitive = Symbol.toPrimitive;
  const toStringTag = Symbol.toStringTag;
  const IntlRangeError = RangeError;
  const IntlTypeError = TypeError;
  const NumberCtor = Number;
  const ObjectCtor = Object;
  const StringCtor = String;
  const slots = new WeakMap();
  const fallback = Symbol('IntlLegacyConstructedSymbol');

  // Calls the formatter. Every argument is a string, and a refusal throws its error.
  function run(a, b = '', c = '', d = '', e = '', f = '') {
    const r = native(a, b, c, d, e, f);
    const kind = r[0];
    if (kind === 'v') return slice(r, 1);
    if (kind === 'R') throw new IntlRangeError(slice(r, 1));
    throw new IntlTypeError(slice(r, 1));
  }

  function isObject(v) {
    return (typeof v === 'object' && v !== null) || typeof v === 'function';
  }

  function put(o, key, value) {
    defineProperty(o, key, { __proto__: null, value, writable: true, enumerable: true, configurable: true });
  }

  function hidden(o, key, value) {
    defineProperty(o, key, { __proto__: null, value, writable: true, enumerable: false, configurable: true });
  }

  function split(s, sep) {
    const out = [];
    let start = 0;
    let n = 0;
    while (start < s.length) {
      let end = indexOf(s, sep, start);
      if (end < 0) end = s.length;
      put(out, n++, slice(s, start, end));
      start = end + 1;
    }
    return out;
  }

  function slotOf(v, kind) {
    if (!isObject(v)) return undefined;
    const s = slotGet(slots, v);
    return s !== undefined && s.kind === kind ? s : undefined;
  }

  // How V8 shows a receiver in a TypeError without side effects.
  function show(v) {
    if (typeof v === 'symbol') return symbolText(v);
    if (typeof v === 'string') return v;
    if (!isObject(v)) return StringCtor(v);
    if (typeof v === 'function') return functionText(v);
    return '#<Object>';
  }

  function incompatible(method, v) {
    return new IntlTypeError(`Method ${method} called on incompatible receiver ${show(v)}`);
  }

  function thisSlot(v, kind, method) {
    const s = slotOf(v, kind);
    if (s === undefined) throw incompatible(method, v);
    return s;
  }

  // CanonicalizeLocaleList's input: the language tags joined by LF.
  function localeTags(locales) {
    if (locales === undefined) return '';
    if (typeof locales === 'string') {
      if (locales === '') throw new IntlRangeError('Invalid language tag: ');
      return locales;
    }
    if (locales === null) throw new IntlTypeError('Cannot convert undefined or null to object');
    const own = slotOf(locales, 'Locale');
    if (own !== undefined) return own.tag;
    const o = ObjectCtor(locales);
    const len = toLength(o.length);
    let out = '';
    for (let i = 0; i < len; i++) {
      if (!(i in o)) continue;
      const v = o[i];
      if (typeof v !== 'string' && !isObject(v)) throw new IntlTypeError('Language ID should be string or object.');
      const loc = slotOf(v, 'Locale');
      const t = loc !== undefined ? loc.tag : `${v}`;
      if (t === '') throw new IntlRangeError('Invalid language tag: ');
      out = out === '' ? t : `${out}\n${t}`;
    }
    return out;
  }

  function toLength(v) {
    const n = NumberCtor(v);
    if (!(n > 0)) return 0;
    return n === Infinity ? 2 ** 53 - 1 : Math.min(Math.floor(n), 2 ** 53 - 1);
  }

  function requested(locales) {
    const tags = localeTags(locales);
    return tags === '' ? '' : run('c', tags);
  }

  // The raw option list: each of `names` (name:kind, kinds s, b, n and g) that is defined.
  function readOptions(options, names) {
    if (options === undefined) return '';
    const o = ObjectCtor(options);
    let out = '';
    for (let i = 0; i < names.length; i++) {
      const entry = names[i];
      const name = slice(entry, 0, entry.length - 2);
      const kind = entry[entry.length - 1];
      const v = o[name];
      if (v === undefined) continue;
      let s;
      if (kind === 'b') s = v ? 'true' : 'false';
      else if (kind === 'n') {
        const n = +v;
        if (n !== n) throw new IntlRangeError(`${name} value is out of range.`);
        s = StringCtor(n);
      } else if (kind === 'g') {
        if (v === true) s = 'true';
        else if (!v) s = 'false';
        else {
          s = `${v}`;
          if (s === 'true' || s === 'false') continue;
        }
      } else s = `${v}`;
      out = out === '' ? `${name}\u0002${s}` : `${out}\u0001${name}\u0002${s}`;
    }
    return out;
  }

  function value(v) {
    if (v === '!t') return true;
    if (v === '!f') return false;
    if (v[0] === '#') return NumberCtor(slice(v, 1));
    if (v[0] === '@') return split(slice(v, 1), ',');
    return v;
  }

  // The resolved options as an object, in `order` (names starting with @ stay out).
  function resolvedObject(spec, order) {
    const pairs = objectCreate(null);
    for (const pair of split(spec, '\u0001')) {
      const mid = indexOf(pair, '\u0002');
      pairs[slice(pair, 0, mid)] = slice(pair, mid + 1);
    }
    const o = {};
    for (let i = 0; i < order.length; i++) {
      const v = pairs[order[i]];
      if (v !== undefined) put(o, order[i], value(v));
    }
    return o;
  }

  // formatToParts's array of { type, value } (and source, for a range's part).
  function parts(encoded) {
    const out = [];
    let n = 0;
    for (const p of split(encoded, '\u0001')) {
      const mid = indexOf(p, '\u0002');
      let type = slice(p, 0, mid);
      const at = indexOf(type, '\u0003');
      const part = {};
      if (at >= 0) {
        put(part, 'type', slice(type, 0, at));
        put(part, 'value', slice(p, mid + 1));
        put(part, 'source', slice(type, at + 1));
      } else {
        put(part, 'type', type);
        put(part, 'value', slice(p, mid + 1));
      }
      put(out, n++, part);
    }
    return out;
  }

  function prototypeFor(newTarget, ctor) {
    const proto = (newTarget === undefined ? ctor : newTarget).prototype;
    return isObject(proto) ? proto : ctor.prototype;
  }

  function supportedLocales(kind, ctor, locales, options) {
    const tags = localeTags(locales);
    const out = tags === '' ? '' : run('s', tags, kind);
    if (options !== undefined) {
      if (options === null) throw new IntlTypeError(`${ctor}.supportedLocalesOf called on null or undefined`);
      const m = ObjectCtor(options).localeMatcher;
      if (m !== undefined) {
        const s = `${m}`;
        if (s !== 'lookup' && s !== 'best fit') {
          throw new IntlRangeError(`Value ${s} out of range for ${ctor}.supportedLocalesOf options property localeMatcher`);
        }
      }
    }
    return split(out, '\n');
  }

  // ToIntlMathematicalValue: a number's shortest text (-0 kept), a BigInt's or string's digits.
  function numeric(x) {
    const p = isObject(x) ? primitive(x) : x;
    if (typeof p === 'bigint') return bigintText(p);
    if (typeof p === 'string') return p;
    const n = +p;
    return objectIs(n, -0) ? '-0' : StringCtor(n);
  }

  function primitive(x) {
    const exotic = x[toPrimitive];
    if (exotic !== undefined && exotic !== null) {
      if (typeof exotic !== 'function') throw new IntlTypeError('Symbol.toPrimitive is not a function');
      const r = exotic.call(x, 'number');
      if (isObject(r)) throw new IntlTypeError('Cannot convert object to primitive value');
      return r;
    }
    for (const name of ['valueOf', 'toString']) {
      const f = x[name];
      if (typeof f === 'function') {
        const r = f.call(x);
        if (!isObject(r)) return r;
      }
    }
    throw new IntlTypeError('Cannot convert object to primitive value');
  }

  function numberText(v) {
    const n = +v;
    return objectIs(n, -0) ? '-0' : StringCtor(n);
  }

  function defineMethods(target, methods) {
    for (const key of Reflect.ownKeys(methods)) {
      const d = Reflect.getOwnPropertyDescriptor(methods, key);
      if (d.get !== undefined) {
        defineProperty(target, key, { __proto__: null, get: d.get, enumerable: false, configurable: true });
      } else hidden(target, key, d.value);
    }
  }

  function defineClass(name, ctor, methods, statics) {
    defineProperty(ctor, 'prototype', { __proto__: null, value: ctor.prototype, writable: false, enumerable: false, configurable: false });
    defineMethods(ctor, statics);
    defineMethods(ctor.prototype, methods);
    defineProperty(ctor.prototype, toStringTag, { __proto__: null, value: `Intl.${name}`, writable: false, enumerable: false, configurable: true });
    hidden(Intl, name, ctor);
  }

  const nfOptions = [
    'localeMatcher:s', 'numberingSystem:s', 'style:s', 'currency:s', 'currencyDisplay:s', 'currencySign:s',
    'unit:s', 'unitDisplay:s', 'notation:s', 'minimumIntegerDigits:n', 'minimumFractionDigits:n',
    'maximumFractionDigits:n', 'minimumSignificantDigits:n', 'maximumSignificantDigits:n', 'roundingIncrement:n',
    'roundingMode:s', 'roundingPriority:s', 'trailingZeroDisplay:s', 'compactDisplay:s', 'useGrouping:g', 'signDisplay:s',
  ];
  const nfOrder = [
    'locale', 'numberingSystem', 'style', 'currency', 'currencyDisplay', 'currencySign', 'unit', 'unitDisplay',
    'minimumIntegerDigits', 'minimumFractionDigits', 'maximumFractionDigits', 'minimumSignificantDigits',
    'maximumSignificantDigits', 'useGrouping', 'notation', 'compactDisplay', 'signDisplay', 'roundingIncrement',
    'roundingMode', 'roundingPriority', 'trailingZeroDisplay',
  ];
  const prOptions = [
    'localeMatcher:s', 'type:s', 'notation:s', 'compactDisplay:s', 'minimumIntegerDigits:n', 'minimumFractionDigits:n',
    'maximumFractionDigits:n', 'minimumSignificantDigits:n', 'maximumSignificantDigits:n', 'roundingIncrement:n',
    'roundingMode:s', 'roundingPriority:s', 'trailingZeroDisplay:s',
  ];
  const prOrder = [
    'locale', 'type', 'notation', 'compactDisplay', 'minimumIntegerDigits', 'minimumFractionDigits', 'maximumFractionDigits',
    'minimumSignificantDigits', 'maximumSignificantDigits', 'pluralCategories', 'roundingIncrement',
    'roundingMode', 'roundingPriority', 'trailingZeroDisplay',
  ];

  function noNull(locales, options, message) {
    if (options !== null) return options;
    requested(locales);
    throw new IntlTypeError(message);
  }

  function newNumberFormat(newTarget, locales, options) {
    const tags = requested(locales);
    const raw = readOptions(noNull(locales, options, 'Intl.NumberFormat called on null or undefined'), nfOptions);
    const spec = run('r', 'NumberFormat', tags, raw);
    const o = objectCreate(prototypeFor(newTarget, NumberFormat));
    slotSet(slots, o, { kind: 'NumberFormat', spec, bound: undefined });
    return o;
  }

  function NumberFormat(locales = undefined, options = undefined) {
    const nf = newNumberFormat(new.target, locales, options);
    // ChainNumberFormat: the legacy constructor call on an instance keeps nf behind a symbol.
    if (new.target === undefined && isObject(this) && isPrototypeOf(NumberFormat.prototype, this)) {
      defineProperty(this, fallback, { __proto__: null, value: nf, writable: false, enumerable: false, configurable: false });
      return this;
    }
    return nf;
  }

  // UnwrapNumberFormat: an instance, or the one a legacy call kept on an object.
  function unwrapNumberFormat(v, method) {
    let s = slotOf(v, 'NumberFormat');
    if (s === undefined && isObject(v) && isPrototypeOf(NumberFormat.prototype, v)) s = slotOf(v[fallback], 'NumberFormat');
    if (s === undefined) throw new IntlTypeError(`Method ${method} called on incompatible receiver ${show(v)}`);
    return s;
  }

  function formatNumber(spec, x) {
    return run('f', 'NumberFormat', spec, numeric(x));
  }

  function rangeValue(v, which) {
    if (v === undefined) throw new IntlTypeError(`Invalid ${which} : undefined`);
    const n = numeric(v);
    return isObject(v) && n === 'NaN' ? '#<Object>' : n;
  }

  function rangeArgs(start, end) {
    if (start === undefined || end === undefined) {
      rangeValue(start, 'start');
      rangeValue(end, 'end');
    }
    const x = rangeValue(start, 'start');
    return [x, rangeValue(end, 'end')];
  }

  defineClass('NumberFormat', NumberFormat, {
    get format() {
      const s = unwrapNumberFormat(this, 'get Intl.NumberFormat.prototype.format');
      if (s.bound === undefined) {
        const spec = s.spec;
        const f = (x) => formatNumber(spec, x);
        defineProperty(f, 'name', { __proto__: null, value: '', writable: false, enumerable: false, configurable: true });
        s.bound = f;
      }
      return s.bound;
    },
    formatToParts(x) {
      const s = thisSlot(this, 'NumberFormat', 'Intl.NumberFormat.prototype.formatToParts');
      return parts(run('f', 'NumberFormat', s.spec, numeric(x), '', '1'));
    },
    formatRange(start, end) {
      const s = thisSlot(this, 'NumberFormat', 'Intl.NumberFormat.prototype.formatRange');
      const r = rangeArgs(start, end);
      return run('f', 'NumberFormat', s.spec, r[0], r[1]);
    },
    formatRangeToParts(start, end) {
      const s = thisSlot(this, 'NumberFormat', 'Intl.NumberFormat.prototype.formatRangeToParts');
      const r = rangeArgs(start, end);
      return parts(run('f', 'NumberFormat', s.spec, r[0], r[1], '1'));
    },
    resolvedOptions() {
      return resolvedObject(unwrapNumberFormat(this, 'Intl.NumberFormat.prototype.resolvedOptions').spec, nfOrder);
    },
  }, {
    supportedLocalesOf(locales, options = undefined) {
      return supportedLocales('NumberFormat', 'Intl.NumberFormat', locales, options);
    },
  });

  function PluralRules(locales = undefined, options = undefined) {
    if (new.target === undefined) throw new IntlTypeError("Constructor Intl.PluralRules requires 'new'");
    const tags = requested(locales);
    const raw = readOptions(noNull(locales, options, 'Intl.PluralRules called on null or undefined'), prOptions);
    const spec = run('r', 'PluralRules', tags, raw);
    const o = objectCreate(prototypeFor(new.target, PluralRules));
    slotSet(slots, o, { kind: 'PluralRules', spec });
    return o;
  }

  defineClass('PluralRules', PluralRules, {
    select(value) {
      const s = thisSlot(this, 'PluralRules', 'Intl.PluralRules.prototype.select');
      return run('f', 'PluralRules', s.spec, numberText(value));
    },
    selectRange(start, end) {
      const s = thisSlot(this, 'PluralRules', 'Intl.PluralRules.prototype.selectRange');
      if (start === undefined) throw new IntlTypeError('Invalid startRange : undefined');
      if (end === undefined) throw new IntlTypeError('Invalid endRange : undefined');
      const x = +start;
      const y = +end;
      if (x !== x) throw new IntlRangeError('Invalid startRange : NaN');
      if (y !== y) throw new IntlRangeError('Invalid endRange : NaN');
      return run('f', 'PluralRules', s.spec, numberText(x), numberText(y));
    },
    resolvedOptions() {
      return resolvedObject(thisSlot(this, 'PluralRules', 'Intl.PluralRules.prototype.resolvedOptions').spec, prOrder);
    },
  }, {
    supportedLocalesOf(locales, options = undefined) {
      return supportedLocales('PluralRules', 'Intl.PluralRules', locales, options);
    },
  });

  const coOptions = [
    'usage:s', 'localeMatcher:s', 'collation:s', 'numeric:b', 'caseFirst:s', 'sensitivity:s', 'ignorePunctuation:b',
  ];
  const coOrder = ['locale', 'usage', 'sensitivity', 'ignorePunctuation', 'collation', 'numeric', 'caseFirst'];

  function newCollator(newTarget, locales, options) {
    const tags = requested(locales);
    const raw = readOptions(noNull(locales, options, 'Intl.Collator called on null or undefined'), coOptions);
    const spec = run('r', 'Collator', tags, raw);
    const o = objectCreate(prototypeFor(newTarget, Collator));
    slotSet(slots, o, { kind: 'Collator', spec, bound: undefined });
    return o;
  }

  function Collator(locales = undefined, options = undefined) {
    return newCollator(new.target, locales, options);
  }

  defineClass('Collator', Collator, {
    get compare() {
      const s = thisSlot(this, 'Collator', 'get Intl.Collator.prototype.compare');
      if (s.bound === undefined) {
        const spec = s.spec;
        const f = (x, y) => +run('f', 'Collator', spec, `${x}`, `${y}`);
        defineProperty(f, 'name', { __proto__: null, value: '', writable: false, enumerable: false, configurable: true });
        s.bound = f;
      }
      return s.bound;
    },
    resolvedOptions() {
      return resolvedObject(thisSlot(this, 'Collator', 'Intl.Collator.prototype.resolvedOptions').spec, coOrder);
    },
  }, {
    supportedLocalesOf(locales, options = undefined) {
      return supportedLocales('Collator', 'Intl.Collator', locales, options);
    },
  });

  // localeCompare names itself in an option error, as V8 does.
  function renameCollator(e) {
    if (!isObject(e) || typeof e.message !== 'string') return e;
    const at = indexOf(e.message, 'Intl.Collator');
    if (at < 0) return e;
    const message = `${slice(e.message, 0, at)}String.prototype.localeCompare${slice(e.message, at + 13)}`;
    if (getPrototypeOf(e) === IntlRangeError.prototype) return new IntlRangeError(message);
    if (getPrototypeOf(e) === IntlTypeError.prototype) return new IntlTypeError(message);
    return e;
  }

  hidden(StringCtor.prototype, 'localeCompare', {
    localeCompare(that, locales = undefined, options = undefined) {
      if (this === undefined || this === null) {
        throw new IntlTypeError('String.prototype.localeCompare called on null or undefined');
      }
      const s = `${this}`;
      const t = `${that}`;
      let spec;
      try {
        spec = slotGet(slots, newCollator(undefined, locales, options)).spec;
      } catch (e) {
        throw renameCollator(e);
      }
      return +run('f', 'Collator', spec, s, t);
    },
  }.localeCompare);

  const weekdays = ['sun', 'mon', 'tue', 'wed', 'thu', 'fri', 'sat', 'sun'];
  const localeOptions = [
    'language:s', 'script:s', 'region:s', 'variants:s', 'calendar:s', 'collation:s', 'firstDayOfWeek:w',
    'hourCycle:s', 'caseFirst:s', 'numeric:b', 'numberingSystem:s',
  ];

  // The Locale options, as readOptions reads them, with firstDayOfWeek's weekday numbers named.
  function readLocaleOptions(options) {
    if (options === undefined) return '';
    const o = ObjectCtor(options);
    let out = '';
    for (const entry of localeOptions) {
      const name = slice(entry, 0, entry.length - 2);
      const v = o[name];
      if (v === undefined) continue;
      let s = entry[entry.length - 1] === 'b' ? (v ? 'true' : 'false') : `${v}`;
      if (name === 'firstDayOfWeek' && s.length === 1 && s >= '0' && s <= '7') s = weekdays[NumberCtor(s)];
      if (name === 'firstDayOfWeek' && s === '') throw new IntlRangeError('Incorrect locale information provided');
      out = out === '' ? `${name}\u0002${s}` : `${out}\u0001${name}\u0002${s}`;
    }
    return out;
  }

  function newLocale(tag) {
    const o = objectCreate(Locale.prototype);
    slotSet(slots, o, { kind: 'Locale', tag });
    return o;
  }

  function Locale(tag, options = undefined) {
    if (new.target === undefined) throw new IntlTypeError("Constructor Intl.Locale requires 'new'");
    if (typeof tag !== 'string' && !isObject(tag)) {
      throw new IntlTypeError("First argument to Intl.Locale constructor can't be empty or missing");
    }
    const own = slotOf(tag, 'Locale');
    const s = own !== undefined ? own.tag : `${tag}`;
    if (s === '') throw new IntlRangeError("First argument to Intl.Locale constructor can't be empty or missing");
    if (options === null) throw new IntlTypeError('Intl.Locale called on null or undefined');
    try {
      run('c', s);
    } catch {
      throw new IntlRangeError('Incorrect locale information provided');
    }
    const canonical = run('L', s, readLocaleOptions(options));
    const o = objectCreate(prototypeFor(new.target, Locale));
    slotSet(slots, o, { kind: 'Locale', tag: canonical });
    return o;
  }

  function localeGet(v, what, method) {
    const r = run('g', thisSlot(v, 'Locale', method).tag, what);
    if (r === '') return undefined;
    if (r === '!t') return true;
    if (r === '!f') return false;
    if (r[0] === '@') return split(slice(r, 1), ',');
    if (r[0] === '=') return slice(r, 1);
    return r;
  }

  const localeMethods = {
    maximize() {
      return newLocale(localeGet(this, 'maximize', 'Intl.Locale.prototype.maximize'));
    },
    minimize() {
      return newLocale(localeGet(this, 'minimize', 'Intl.Locale.prototype.minimize'));
    },
    toString() {
      return thisSlot(this, 'Locale', 'Intl.Locale.prototype.toString').tag;
    },
    getTextInfo() {
      const o = {};
      put(o, 'direction', localeGet(this, 'textInfo', 'Intl.Locale.prototype.getTextInfo'));
      return o;
    },
    // The week data holds firstDay:weekend:minimalDays. ECMA-402 dropped minimalDays.
    getWeekInfo() {
      const s = localeGet(this, 'weekInfo', 'Intl.Locale.prototype.getWeekInfo');
      const a = indexOf(s, ':');
      const b = indexOf(s, ':', a + 1);
      const weekend = [];
      let n = 0;
      for (const d of split(slice(s, a + 1, b), ',')) put(weekend, n++, NumberCtor(d));
      const o = {};
      put(o, 'firstDay', NumberCtor(slice(s, 0, a)));
      put(o, 'weekend', weekend);
      return o;
    },
  };
  const getters = [
    'baseName', 'calendar', 'caseFirst', 'collation', 'firstDayOfWeek', 'hourCycle', 'numeric',
    'numberingSystem', 'language', 'script', 'region', 'variants',
  ];
  for (const name of getters) {
    const method = `Intl.Locale.prototype.${name}`;
    const get = { get [name]() { return localeGet(this, name, method); } };
    defineProperty(localeMethods, name, Reflect.getOwnPropertyDescriptor(get, name));
  }
  const lists = [['getCalendars', 'calendars'], ['getCollations', 'collations'], ['getHourCycles', 'hourCycles'],
    ['getNumberingSystems', 'numberingSystems'], ['getTimeZones', 'timeZones']];
  for (const [name, what] of lists) {
    const method = `Intl.Locale.prototype.${name}`;
    const fn = { [name]() { return localeGet(this, what, method); } };
    hidden(localeMethods, name, fn[name]);
  }
  defineClass('Locale', Locale, localeMethods, {});

  hidden(Intl, 'getCanonicalLocales', {
    getCanonicalLocales(locales) {
      return split(requested(locales), '\n');
    },
  }.getCanonicalLocales);

  // An option error thrown for toLocaleString names it, as V8 does.
  function rename(e, x) {
    const to = typeof x === 'bigint' ? 'BigInt.prototype.toLocaleString' : 'Number.prototype.toLocaleString';
    if (!isObject(e) || typeof e.message !== 'string') return e;
    const at = indexOf(e.message, 'Intl.NumberFormat');
    if (at < 0) return e;
    const message = slice(e.message, 0, at) + to + slice(e.message, at + 17);
    if (getPrototypeOf(e) === IntlRangeError.prototype) return new IntlRangeError(message);
    if (getPrototypeOf(e) === IntlTypeError.prototype) return new IntlTypeError(message);
    return e;
  }

  function toLocaleString(x, locales, options) {
    let spec;
    try {
      spec = slotGet(slots, newNumberFormat(undefined, locales, options)).spec;
    } catch (e) {
      throw rename(e, x);
    }
    return formatNumber(spec, x);
  }

  hidden(Number.prototype, 'toLocaleString', {
    toLocaleString(locales = undefined, options = undefined) {
      return toLocaleString(numberValue(this), locales, options);
    },
  }.toLocaleString);
  hidden(BigInt.prototype, 'toLocaleString', {
    toLocaleString(locales = undefined, options = undefined) {
      return toLocaleString(bigintValue(this), locales, options);
    },
  }.toLocaleString);
})();
