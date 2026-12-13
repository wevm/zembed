// Only the host can supply the native function. No callback address enters the image.
globalThis.__zembedBind = function (sync) {
  delete globalThis.__zembedBind;
  const { parse, stringify } = JSON;
  const host = (op, input) => {
    const result = sync(stringify([op, input]));
    if (!result) throw new Error('Host operation denied');
    return parse(result);
  };
  Object.defineProperty(globalThis, '__zembedHost', { value: host });
  const policy = host('policy', null);
  if (policy.random) Math.random = () => host('random', null);
  if (!policy.clock) return;
  const Original = Date;
  const now = () => host('wall', null);
  function JournalDate(...args) {
    if (!new.target) return new Original(now()).toString();
    return Reflect.construct(Original, args.length ? args : [now()], new.target);
  }
  JournalDate.prototype = Original.prototype;
  JournalDate.prototype.constructor = JournalDate;
  JournalDate.now = now;
  JournalDate.parse = Original.parse;
  JournalDate.UTC = Original.UTC;
  globalThis.Date = JournalDate;
  globalThis.performance = { now: () => host('monotonic', null), timeOrigin: 0 };
};
