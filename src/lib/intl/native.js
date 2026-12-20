// Realm initializer.
// The engine's Intl surface (ECMA-402): Intl.getCanonicalLocales, Intl.Locale, Intl.Collator,
// Intl.NumberFormat, Intl.PluralRules, Intl.DateTimeFormat, String.prototype.localeCompare and the
// toLocale*String methods of Number, BigInt and Date. Each constructor reads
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
    let start = 0;
    while (start < encoded.length) {
      let end = indexOf(encoded, '\u0001', start);
      if (end < 0) end = encoded.length;
      const mid = indexOf(encoded, '\u0002', start);
      const at = indexOf(encoded, '\u0003', start);
      // Object literals define their own properties, so no setter on Object.prototype runs.
      const part = at >= 0 && at < mid
        ? { type: slice(encoded, start, at), value: slice(encoded, mid + 1, end), source: slice(encoded, at + 1, mid) }
        : { type: slice(encoded, start, mid), value: slice(encoded, mid + 1, end) };
      put(out, n++, part);
      start = end + 1;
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

  // DateTimeFormat reads its options in this order, and `required` and `defaults` are
  // ToDateTimeOptions' (any, date or time, and date, time or all).
  const dtfOptions = [
    'localeMatcher:s', 'calendar:s', 'numberingSystem:s', 'hour12:b', 'hourCycle:s', 'timeZone:s', 'weekday:s',
    'era:s', 'year:s', 'month:s', 'day:s', 'dayPeriod:s', 'hour:s', 'minute:s', 'second:s',
    'fractionalSecondDigits:n', 'timeZoneName:s', 'formatMatcher:s', 'dateStyle:s', 'timeStyle:s',
  ];
  const dtfOrder = [
    'locale', 'calendar', 'numberingSystem', 'timeZone', 'hourCycle', 'hour12', 'weekday', 'era', 'year',
    'month', 'day', 'dayPeriod', 'hour', 'minute', 'second', 'fractionalSecondDigits', 'timeZoneName',
    'dateStyle', 'timeStyle',
  ];
  const timeValue = uncurry(Date.prototype.getTime);
  const timezoneOffset = uncurry(Date.prototype.getTimezoneOffset);
  const dateNow = Date.now;
  const DateCtor = Date;

  const mathFloor = Math.floor;
  const mathAbs = Math.abs;
  const mathTrunc = Math.trunc;
  const apply = Reflect.apply;
  const ownDescriptor = Object.getOwnPropertyDescriptor;

  // The extra entries every DateTimeFormat resolve takes, with the host's offset at the epoch.
  function dtfExtra(required, defaults) {
    const offset = StringCtor(0 - timezoneOffset(new DateCtor(0)));
    return `@required\u0002${required}\u0001@defaults\u0002${defaults}\u0001@offset\u0002${offset}`;
  }

  // `zone`, when set, is a ZonedDateTime's time zone, which the options may not name.
  function newDateTimeFormat(newTarget, locales, options, required, defaults, zone = undefined) {
    const tags = requested(locales);
    let raw = readOptions(noNull(locales, options, 'Intl.DateTimeFormat called on null or undefined'), dtfOptions);
    if (zone !== undefined) {
      if (indexOf(`\u0001${raw}`, '\u0001timeZone\u0002') >= 0) throw new IntlTypeError('Invalid option : timeZone');
      raw = raw === '' ? `timeZone\u0002${zone}` : `${raw}\u0001timeZone\u0002${zone}`;
    }
    const extra = dtfExtra(required, defaults);
    const spec = run('r', 'DateTimeFormat', tags, raw === '' ? extra : `${raw}\u0001${extra}`);
    const o = objectCreate(prototypeFor(newTarget, DateTimeFormat));
    slotSet(slots, o, { kind: 'DateTimeFormat', spec, raw, temporal: objectCreate(null), bound: undefined });
    return o;
  }

  function DateTimeFormat(locales = undefined, options = undefined) {
    const dtf = newDateTimeFormat(new.target, locales, options, 'any', 'date');
    // ChainDateTimeFormat: the legacy constructor call on an instance keeps dtf behind a symbol.
    if (new.target === undefined && isObject(this) && isPrototypeOf(DateTimeFormat.prototype, this)) {
      defineProperty(this, fallback, { __proto__: null, value: dtf, writable: false, enumerable: false, configurable: false });
      return this;
    }
    return dtf;
  }

  // UnwrapDateTimeFormat: an instance, or the one a legacy call kept on an object.
  function unwrapDateTimeFormat(v, method) {
    let s = slotOf(v, 'DateTimeFormat');
    if (s === undefined && isObject(v) && isPrototypeOf(DateTimeFormat.prototype, v)) s = slotOf(v[fallback], 'DateTimeFormat');
    if (s === undefined) throw incompatible(method, v);
    return s;
  }

  // ToNumber with V8's messages for the values it rejects.
  function toNumber(v) {
    if (typeof v === 'bigint') throw new IntlTypeError('Cannot convert a BigInt value to a number');
    if (typeof v === 'symbol') throw new IntlTypeError('Cannot convert a Symbol value to a number');
    return +v;
  }

  // TimeClip, which throws where ECMA-402's FormatDateTime does on NaN.
  function timeClip(n) {
    if (!(mathAbs(n) <= 8.64e15)) throw new IntlRangeError('Invalid time value');
    return numberText(mathTrunc(n) + 0);
  }

  // The Temporal kinds DateTimeFormat formats, each with a reader captured before user code
  // runs. A reader throws for another kind, so it also checks the brand. The plain kinds read
  // their ISO string, with the calendar, as @formatjs/temporal's native adapter does.
  const temporalKinds = (() => {
    const T = globalThis.Temporal;
    const out = [];
    if (!isObject(T)) return out;
    const names = ['PlainDate', 'PlainDateTime', 'PlainYearMonth', 'PlainMonthDay', 'PlainTime', 'Instant', 'ZonedDateTime'];
    for (let i = 0; i < names.length; i++) {
      const kind = names[i];
      const proto = T[kind].prototype;
      const zoned = kind === 'Instant' || kind === 'ZonedDateTime';
      put(out, i, { kind, proto, read: zoned ? ownDescriptor(proto, 'epochNanoseconds').get : proto.toString });
    }
    return out;
  })();
  const zonedCalendar = temporalKinds.length > 0 ? ownDescriptor(temporalKinds[6].proto, 'calendarId').get : undefined;
  const zonedZone = temporalKinds.length > 0 ? ownDescriptor(temporalKinds[6].proto, 'timeZoneId').get : undefined;
  const calendarAlways = { __proto__: null, calendarName: 'always' };

  // Days from 1970-01-01 to an ISO date, over the proleptic Gregorian calendar, for any year.
  function epochDays(y, m, d) {
    const yy = m <= 2 ? y - 1 : y;
    const era = mathFloor(yy / 400);
    const yoe = yy - era * 400;
    const doy = mathFloor((153 * (m > 2 ? m - 3 : m + 9) + 2) / 5) + d - 1;
    return era * 146097 + yoe * 365 + mathFloor(yoe / 4) - mathFloor(yoe / 100) + doy - 719468;
  }

  // A Temporal value's kind, calendar and time value. The plain kinds read their wall clock as
  // UTC, a date at noon (ECMA-402's HandleDateTimeTemporalDate), without TimeClip.
  function temporalValue(x) {
    if (!isObject(x) || temporalKinds.length === 0) return undefined;
    try {
      timeValue(x);
      return undefined;
    } catch {
      // Not a Date: try each Temporal kind.
    }
    for (let i = 0; i < temporalKinds.length; i++) {
      const k = temporalKinds[i];
      let v;
      try {
        v = apply(k.read, x, [calendarAlways]);
      } catch {
        continue;
      }
      if (k.kind === 'Instant' || k.kind === 'ZonedDateTime') {
        const q = v / 1000000n;
        const ms = NumberCtor(v < 0n && q * 1000000n !== v ? q - 1n : q);
        if (k.kind === 'Instant') return { kind: k.kind, calendar: undefined, ms };
        return { kind: k.kind, calendar: apply(zonedCalendar, x, []), zone: apply(zonedZone, x, []), ms };
      }
      const text = `${v}`;
      const at = indexOf(text, '[u-ca=');
      const calendar = at < 0 ? undefined : slice(text, at + 6, indexOf(text, ']', at));
      let ms = 0;
      let t = 0;
      if (k.kind !== 'PlainTime') {
        const h = text[0] === '+' || text[0] === '-' ? 7 : 4;
        ms = epochDays(+slice(text, 0, h), +slice(text, h + 1, h + 3), +slice(text, h + 4, h + 6)) * 86400000;
        if (k.kind !== 'PlainDateTime') ms += 43200000;
        t = h + 7;
      }
      if (k.kind === 'PlainTime' || k.kind === 'PlainDateTime') {
        ms += ((+slice(text, t, t + 2) * 60 + +slice(text, t + 3, t + 5)) * 60 + +slice(text, t + 6, t + 8)) * 1000;
        if (text[t + 8] === '.') ms += +slice(`${slice(text, t + 9, t + 12)}00`, 0, 3);
      }
      return { kind: k.kind, calendar, ms };
    }
    return undefined;
  }

  const dateFields = ['weekday', 'year', 'month', 'day'];
  const timeFields = ['dayPeriod', 'hour', 'minute', 'second', 'fractionalSecondDigits'];
  const allFields = ['weekday', 'year', 'month', 'day', 'dayPeriod', 'hour', 'minute', 'second', 'fractionalSecondDigits'];
  const baseOptions = ['calendar', 'numberingSystem', 'localeMatcher', 'hour12', 'hourCycle', 'formatMatcher'];

  function pairsOf(list) {
    const pairs = objectCreate(null);
    if (list === '') return pairs;
    for (const pair of split(list, '\u0001')) {
      const mid = indexOf(pair, '\u0002');
      pairs[slice(pair, 0, mid)] = slice(pair, mid + 1);
    }
    return pairs;
  }

  // A raw option list of `o`, in the constructor's order.
  function rawOf(o) {
    let out = '';
    for (let i = 0; i < dtfOptions.length; i++) {
      const name = slice(dtfOptions[i], 0, dtfOptions[i].length - 2);
      const v = o[name];
      if (v !== undefined) out = out === '' ? `${name}\u0002${v}` : `${out}\u0001${name}\u0002${v}`;
    }
    return out;
  }

  const monthWidths = ['numeric', '2-digit', 'short', 'long', 'narrow'];

  // The option and value one run of pattern letter `c`, `n` long, stands for.
  function patternField(c, n) {
    const text = n <= 3 ? 'short' : n === 4 ? 'long' : 'narrow';
    const digits = n === 2 ? '2-digit' : 'numeric';
    if (c === 'G') return ['era', text];
    if (c === 'y' || c === 'u' || c === 'r' || c === 'U') return ['year', digits];
    if (c === 'M' || c === 'L') return ['month', monthWidths[n - 1]];
    if (c === 'd') return ['day', digits];
    if (c === 'E' || c === 'c' || c === 'e') return ['weekday', text];
    if (c === 'h' || c === 'H' || c === 'k' || c === 'K') return ['hour', digits];
    if (c === 'm') return ['minute', digits];
    if (c === 's') return ['second', digits];
    if (c === 'S') return ['fractionalSecondDigits', StringCtor(n)];
    if (c === 'B' || c === 'b') return ['dayPeriod', text];
    if (c === 'z' || c === 'Z' || c === 'O' || c === 'v' || c === 'V' || c === 'X' || c === 'x') return ['timeZoneName', 'short'];
    return undefined;
  }

  // The fields a pattern shows, outside its quoted literals.
  function patternFields(p) {
    const o = objectCreate(null);
    let i = 0;
    while (i < p.length) {
      const c = p[i];
      if (c === "'") {
        const end = indexOf(p, "'", i + 1);
        i = end < 0 ? p.length : end + 1;
        continue;
      }
      let n = 1;
      while (p[i + n] === c) n++;
      const f = (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') ? patternField(c, n) : undefined;
      if (f !== undefined) o[f[0]] = f[1];
      i += n;
    }
    return o;
  }

  function includes(list, v) {
    for (let i = 0; i < list.length; i++) if (list[i] === v) return true;
    return false;
  }

  // The resolved formatter for one Temporal kind (ECMA-402's GetDateTimeFormat over the
  // options the constructor read), made on first use. Plain kinds format in UTC and keep
  // only their own fields. Styles that show a field a kind lacks become their fields.
  function temporalSpec(s, kind) {
    const cached = s.temporal[kind];
    if (cached !== undefined) return cached;
    const user = pairsOf(s.raw);
    const resolved = pairsOf(s.spec);
    const zoned = kind === 'Instant' || kind === 'ZonedDateTime';
    const relevant = (() => {
      if (kind === 'PlainDate') return dateFields;
      if (kind === 'PlainYearMonth') return ['year', 'month'];
      if (kind === 'PlainMonthDay') return ['month', 'day'];
      if (kind === 'PlainTime') return timeFields;
      return allFields;
    })();
    const keep = [];
    for (let i = 0; i < relevant.length; i++) put(keep, i, relevant[i]);
    if (kind !== 'PlainTime' && kind !== 'PlainMonthDay') put(keep, keep.length, 'era');
    if (zoned) put(keep, keep.length, 'timeZoneName');
    const o = objectCreate(null);
    for (let i = 0; i < baseOptions.length; i++) o[baseOptions[i]] = user[baseOptions[i]];
    o.timeZone = zoned ? resolved.timeZone : 'UTC';
    const extra = dtfExtra('any', 'date');
    const ds = user.dateStyle;
    const ts = user.timeStyle;
    if (ds !== undefined || ts !== undefined) {
      const dateKind = kind === 'PlainDate' || kind === 'PlainYearMonth' || kind === 'PlainMonthDay';
      if ((dateKind && ds === undefined) || (kind === 'PlainTime' && ts === undefined)) {
        throw new IntlTypeError(`Invalid argument for Temporal.${kind}: no field to format`);
      }
      o.dateStyle = kind === 'PlainTime' ? undefined : ds;
      o.timeStyle = dateKind ? undefined : ts;
      const styled = run('r', 'DateTimeFormat', resolved.locale, `${rawOf(o)}\u0001${extra}`);
      const shown = patternFields(pairsOf(styled)['@pattern']);
      let fits = true;
      for (const k in shown) if (!includes(keep, k)) fits = false;
      if (fits) {
        s.temporal[kind] = styled;
        return styled;
      }
      o.dateStyle = undefined;
      o.timeStyle = undefined;
      for (let i = 0; i < keep.length; i++) o[keep[i]] = shown[keep[i]];
      if (o.hour !== undefined) o.hourCycle = pairsOf(styled).hourCycle;
    } else {
      let none = true;
      for (let i = 0; i < keep.length; i++) o[keep[i]] = user[keep[i]];
      for (let i = 0; i < relevant.length; i++) if (user[relevant[i]] !== undefined) none = false;
      if (none) {
        if (!zoned) {
          for (let i = 0; i < allFields.length; i++) {
            if (user[allFields[i]] !== undefined) throw new IntlTypeError(`Invalid argument for Temporal.${kind}: no field to format`);
          }
        }
        const defaults = (() => {
          if (kind === 'PlainTime') return ['hour', 'minute', 'second'];
          if (kind === 'PlainDate') return ['year', 'month', 'day'];
          if (kind === 'PlainYearMonth' || kind === 'PlainMonthDay') return relevant;
          return ['year', 'month', 'day', 'hour', 'minute', 'second'];
        })();
        for (let i = 0; i < defaults.length; i++) o[defaults[i]] = 'numeric';
        if (kind === 'ZonedDateTime' && o.timeZoneName === undefined) o.timeZoneName = 'short';
      }
    }
    const spec = run('r', 'DateTimeFormat', resolved.locale, `${rawOf(o)}\u0001${extra}`);
    s.temporal[kind] = spec;
    return spec;
  }

  // A Temporal value's calendar must be the formatter's, or ISO for a date, a date-time or a
  // zoned date-time.
  function checkCalendar(s, v) {
    if (v.calendar === undefined) return;
    const calendar = pairsOf(s.spec).calendar;
    if (v.calendar === calendar) return;
    const iso = v.kind === 'PlainDate' || v.kind === 'PlainDateTime' || v.kind === 'ZonedDateTime';
    if (v.calendar === 'iso8601' && iso) return;
    throw new IntlRangeError(`Temporal calendar ${v.calendar} does not match DateTimeFormat calendar ${calendar}`);
  }

  // The spec and time value that format `date` (ECMA-402's HandleDateTimeValue).
  function formattable(s, date, zonedOk = false) {
    if (date === undefined) return [s.spec, numberText(dateNow())];
    const v = temporalValue(date);
    if (v === undefined) return [s.spec, timeClip(toNumber(date))];
    if (v.kind === 'ZonedDateTime' && !zonedOk) throw new IntlTypeError('Invalid argument for Temporal.ZonedDateTime: use toLocaleString');
    checkCalendar(s, v);
    return [temporalSpec(s, v.kind), numberText(v.ms)];
  }

  // The spec and time values of a range, whose ends must be of one kind.
  function rangeFormattable(s, start, end) {
    if (start === undefined || end === undefined) throw new IntlTypeError('Invalid time value');
    const a = temporalValue(start);
    const x = a === undefined ? toNumber(start) : a;
    const b = temporalValue(end);
    const y = b === undefined ? toNumber(end) : b;
    if ((a === undefined) !== (b === undefined) || (a !== undefined && a.kind !== b.kind)) {
      throw new IntlTypeError('Invalid argument: the range ends are of different kinds');
    }
    if (a === undefined) return [s.spec, timeClip(x), timeClip(y)];
    if (a.kind === 'ZonedDateTime') throw new IntlTypeError('Invalid argument for Temporal.ZonedDateTime: use toLocaleString');
    checkCalendar(s, a);
    checkCalendar(s, b);
    return [temporalSpec(s, a.kind), numberText(a.ms), numberText(b.ms)];
  }

  defineClass('DateTimeFormat', DateTimeFormat, {
    get format() {
      const s = unwrapDateTimeFormat(this, 'get Intl.DateTimeFormat.prototype.format');
      if (s.bound === undefined) {
        const f = (date) => {
          const v = formattable(s, date);
          return run('f', 'DateTimeFormat', v[0], v[1]);
        };
        defineProperty(f, 'name', { __proto__: null, value: '', writable: false, enumerable: false, configurable: true });
        s.bound = f;
      }
      return s.bound;
    },
    formatToParts(date) {
      const s = thisSlot(this, 'DateTimeFormat', 'Intl.DateTimeFormat.prototype.formatToParts');
      const v = formattable(s, date);
      return parts(run('f', 'DateTimeFormat', v[0], v[1], '', '1'));
    },
    formatRange(startDate, endDate) {
      const s = thisSlot(this, 'DateTimeFormat', 'Intl.DateTimeFormat.prototype.formatRange');
      const r = rangeFormattable(s, startDate, endDate);
      return run('f', 'DateTimeFormat', r[0], r[1], r[2]);
    },
    formatRangeToParts(startDate, endDate) {
      const s = thisSlot(this, 'DateTimeFormat', 'Intl.DateTimeFormat.prototype.formatRangeToParts');
      const r = rangeFormattable(s, startDate, endDate);
      return parts(run('f', 'DateTimeFormat', r[0], r[1], r[2], '1'));
    },
    resolvedOptions() {
      return resolvedObject(unwrapDateTimeFormat(this, 'Intl.DateTimeFormat.prototype.resolvedOptions').spec, dtfOrder);
    },
  }, {
    supportedLocalesOf(locales, options = undefined) {
      return supportedLocales('DateTimeFormat', 'Intl.DateTimeFormat', locales, options);
    },
  });

  // An option error thrown for a Date method names it, as V8 does.
  function renameDate(e, to) {
    if (!isObject(e) || typeof e.message !== 'string') return e;
    const at = indexOf(e.message, 'Intl.DateTimeFormat');
    if (at < 0) return e;
    const message = slice(e.message, 0, at) + to + slice(e.message, at + 19);
    if (getPrototypeOf(e) === IntlRangeError.prototype) return new IntlRangeError(message);
    if (getPrototypeOf(e) === IntlTypeError.prototype) return new IntlTypeError(message);
    return e;
  }

  function dateToLocale(d, locales, options, required, defaults, name) {
    const t = timeValue(d);
    if (t !== t) return 'Invalid Date';
    let spec;
    try {
      spec = slotGet(slots, newDateTimeFormat(undefined, locales, options, required, defaults)).spec;
    } catch (e) {
      throw renameDate(e, name);
    }
    return run('f', 'DateTimeFormat', spec, numberText(t));
  }

  hidden(Date.prototype, 'toLocaleString', {
    toLocaleString(locales = undefined, options = undefined) {
      return dateToLocale(this, locales, options, 'any', 'all', 'Date.prototype.toLocaleString');
    },
  }.toLocaleString);
  hidden(Date.prototype, 'toLocaleDateString', {
    toLocaleDateString(locales = undefined, options = undefined) {
      return dateToLocale(this, locales, options, 'date', 'date', 'Date.prototype.toLocaleDateString');
    },
  }.toLocaleDateString);
  hidden(Date.prototype, 'toLocaleTimeString', {
    toLocaleTimeString(locales = undefined, options = undefined) {
      return dateToLocale(this, locales, options, 'time', 'time', 'Date.prototype.toLocaleTimeString');
    },
  }.toLocaleTimeString);

  // Temporal's toLocaleString methods format through this DateTimeFormat, so they agree with
  // its format. A date kind refuses timeStyle and PlainTime refuses dateStyle, as
  // CreateDateTimeFormat does for a required date or time. A ZonedDateTime formats in its own
  // time zone, which the options may not name.
  for (let i = 0; i < temporalKinds.length; i++) {
    const k = temporalKinds[i];
    hidden(k.proto, 'toLocaleString', {
      toLocaleString(locales = undefined, options = undefined) {
        apply(k.read, this, [calendarAlways]);
        const v = temporalValue(this);
        const zone = v.kind === 'ZonedDateTime' ? v.zone : undefined;
        const s = slotGet(slots, newDateTimeFormat(undefined, locales, options, 'any', 'date', zone));
        const user = pairsOf(s.raw);
        const dateKind = v.kind === 'PlainDate' || v.kind === 'PlainYearMonth' || v.kind === 'PlainMonthDay';
        if ((dateKind && user.timeStyle !== undefined) || (v.kind === 'PlainTime' && user.dateStyle !== undefined)) {
          throw new IntlTypeError(`Invalid option for Temporal.${v.kind}.prototype.toLocaleString`);
        }
        checkCalendar(s, v);
        return run('f', 'DateTimeFormat', temporalSpec(s, v.kind), numberText(v.ms));
      },
    }.toLocaleString);
  }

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
