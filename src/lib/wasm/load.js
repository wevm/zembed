// The decoder occupies the first slot. Custom initializers still start at zero.
((global, define, load) => {
  global.__zembedScript = index => load(index + 1);
  define(global, 'WebAssembly', {
    configurable: true,
    get() {
      load(0);
      return global.WebAssembly;
    },
    set(value) {
      define(this, 'WebAssembly', { value, writable: true, configurable: true });
    },
  });
})(globalThis, Object.defineProperty, globalThis.__zembedScript);
