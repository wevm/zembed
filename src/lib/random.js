function randomBytesHost(length) {
  const bytes = globalThis.__zembedHost("bytes", length);
  if (!Array.isArray(bytes) || bytes.length !== length) throw new Error("Invalid random bytes");
  return new Uint8Array(bytes).buffer;
}

// The VM sets the original clock's time origin when a cell starts.
const clock = globalThis.performance;
globalThis.performance = { now: () => clock.now() };
