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
};
