// What the module needs beside Blood: imports with a module name, the instance's one static, and
// memory at an address that the host reads.
#include <stddef.h>
#include <stdint.h>

#define IMPORT(module, name) __attribute__((import_module(module), import_name(name)))
#define EXPORT(name) __attribute__((export_name(name)))

IMPORT("zembed", "journal") double journal(uint32_t cell, uint32_t kind);
IMPORT("zembed", "sync") uint32_t host_sync(uint32_t cell, const uint8_t *request, uint32_t len, uint8_t *out, uint32_t capacity);
IMPORT("wasi_snapshot_preview1", "random_get") uint32_t random_get(uint8_t *bytes, size_t len);
IMPORT("wasi_snapshot_preview1", "clock_time_get") uint32_t clock_time_get(uint32_t clock, uint64_t precision, uint64_t *out);

extern unsigned char *blood_alloc(size_t size, size_t align);
extern void blood_free(void *at, size_t size);
extern void __wasm_call_ctors(void);

// The box that holds the instance's cells, or 0 before the first one.
static uint64_t root;

uint64_t zembed_wasm_root(void) { return root; }
void zembed_wasm_set_root(uint64_t raw) { root = raw; }

double zembed_wasm_journal(uint32_t cell, uint32_t kind) { return journal(cell, kind); }

uint32_t zembed_wasm_sync(uint32_t cell, const uint8_t *request, size_t len, uint8_t *out, size_t capacity) {
  return host_sync(cell, request, (uint32_t)len, out, (uint32_t)capacity);
}

uint64_t zembed_wasm_clock(uint32_t clock) {
  uint64_t ns = 0;
  return clock_time_get(clock, 1, &ns) == 0 ? ns : 0;
}

uint64_t zembed_wasm_random(void) {
  uint64_t seed = 0;
  return random_get((uint8_t *)&seed, sizeof seed) == 0 ? seed : 0;
}

uint32_t zembed_wasm_address(const uint8_t *bytes, size_t len) {
  (void)len;
  return (uint32_t)(uintptr_t)bytes;
}

// The host's buffers start at 16 bytes. Each one holds at least a byte, so no address is 0.
EXPORT("zcc_allocate") unsigned char *allocate(size_t len) { return blood_alloc(len == 0 ? 1 : len, 16); }

EXPORT("zcc_free") void release(unsigned char *at, size_t len) {
  if (at != NULL) blood_free(at, len == 0 ? 1 : len);
}

// A copy of `bytes` for the host as `(len << 32) | address`, or 0 without memory.
uint64_t zembed_wasm_give(const uint8_t *bytes, size_t len) {
  unsigned char *to = allocate(len);
  if (to == NULL) return 0;
  __builtin_memcpy(to, bytes, len);
  return (uint64_t)len << 32 | (uint32_t)(uintptr_t)to;
}

// The linker's first data byte, which `-z stack-size` puts after the stack.
extern unsigned char __global_base[];

static size_t count(const unsigned char *data, size_t *at, size_t nibble) {
  size_t n = nibble;
  if (nibble != 15) return n;
  for (;;) {
    const unsigned char byte = data[(*at)++];
    n += byte;
    if (byte != 255) return n;
  }
}

// Ports `unpack` of src/lz.zig: restores the data segments that tools/pack.zig compressed. The packer
// makes this the module's start function, drops the export, and checks every byte before it writes the
// module. It overwrites Blood's own statics, so it is C and uses none of them.
EXPORT("zcc_unpack") void unpack(void) {
  unsigned char *data = __global_base;
  size_t in = *(const uint32_t *)data;
  const size_t end = *(const uint32_t *)(data + 4);
  size_t out = 0;
  while (in < end) {
    const unsigned token = data[in++];
    const size_t literals = count(data, &in, token >> 4);
    __builtin_memmove(data + out, data + in, literals);
    in += literals;
    out += literals;
    const unsigned char *from = data + out - (data[in] | (size_t)data[in + 1] << 8);
    in += 2;
    size_t len = 4 + count(data, &in, token & 15);
    // A match may repeat bytes that it writes, so it goes forward a byte at a time.
    while (len--) data[out++] = *from++;
  }
}

EXPORT("_initialize") void initialize(void) { __wasm_call_ctors(); }
