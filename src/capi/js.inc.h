// The symbols only a JavaScript host calls, which `abi.c` includes on Wasm. A host there passes
// numbers, not function pointers, so each record gets callbacks that call the imports of the
// module "zembed" with the host's own number.
//
// Departure from src/abi/exports.zig: an upload and a span read each copy the bytes once more,
// through one buffer of this file.
#define IMPORT(name) __attribute__((import_module("zembed"), import_name(#name))) name
#define EXPORT(name) __attribute__((export_name(#name))) name

double IMPORT(host_wall)(uint32_t context);
double IMPORT(host_monotonic)(uint32_t context);
double IMPORT(host_number)(uint32_t context);
bool IMPORT(host_bytes)(uint32_t context, uint8_t *ptr, size_t len);
int32_t IMPORT(host_sync)(uint32_t context, const zembed_str *name, const zembed_str *input, zembed_str *out);
void IMPORT(host_upload)(uint8_t *dest, uint32_t start, uint32_t len);
uint32_t IMPORT(host_backend)(uint32_t context, uint32_t op, const uint8_t *path, uint32_t path_len, const uint8_t *arg, uint32_t arg_len,
                              zembed_sink *sink);

// The count in a token's nibble, with its extension bytes.
static uint32_t js_count(const uint8_t *data, uint32_t *in, uint32_t nibble) {
  uint32_t count = nibble;
  if (nibble != 15) return count;
  uint8_t more;
  do {
    more = data[(*in)++];
    count += more;
  } while (more == 255);
  return count;
}

// The packer (`tools/pack.zig`) makes this the start function and removes its export. It expands
// the data segments in place, which start above the 16 MiB stack, and calls nothing that reads
// them.
void EXPORT(zcc_unpack)(void) {
  uint8_t *data = (uint8_t *)((uintptr_t)16 << 20);
  uint32_t in, end, out = 0;
  __builtin_memcpy(&in, data, 4);
  __builtin_memcpy(&end, data + 4, 4);
  while (in < end) {
    uint32_t token = data[in++];
    uint32_t literals = js_count(data, &in, token >> 4);
    __builtin_memmove(data + out, data + in, literals);
    in += literals;
    out += literals;
    uint32_t offset = data[in] | (uint32_t)data[in + 1] << 8;
    in += 2;
    uint32_t len = 4 + js_count(data, &in, token & 15);
    for (uint32_t i = 0; i < len; i++, out++) data[out] = data[out - offset];
  }
}

#define NUMBER(context) ((uint32_t)(uintptr_t)(context))
static double js_wall(void *context) { return host_wall(NUMBER(context)); }
static double js_monotonic(void *context) { return host_monotonic(NUMBER(context)); }
static double js_number(void *context) { return host_number(NUMBER(context)); }
static bool js_bytes(void *context, uint8_t *out, size_t len) { return host_bytes(NUMBER(context), out, len); }
static int32_t js_sync(void *context, zembed_str name, zembed_str input, zembed_str *out) {
  return host_sync(NUMBER(context), &name, &input, out);
}
static uint32_t js_backend(void *context, uint32_t op, const uint8_t *path, uint32_t path_len, const uint8_t *arg, uint32_t arg_len,
                           zembed_sink *sink) {
  return host_backend(NUMBER(context), op, path, path_len, arg, arg_len, sink);
}

// The bytes the last upload or span read passed, which stay until the next one.
static uint8_t *js_room;

static uint8_t *js_reserve(void *context, uint32_t len) {
  (void)context;
  free(js_room);
  js_room = malloc(len ? len : 1);
  return js_room;
}

extern void __wasm_call_ctors(void);

// Reserves `len` bytes for a call's input, aligned for a string or a buffer. Every call that
// passes one starts here, so the first runs the module's constructors.
void *EXPORT(zembed_alloc)(size_t len) {
  static bool ready;
  if (!ready) {
    ready = true;
    __wasm_call_ctors();
  }
  return malloc(len ? len : 1);
}
void EXPORT(zembed_dealloc)(void *ptr, size_t len) {
  (void)len;
  free(ptr);
}

// Opens a runtime whose callbacks call the imports with `context`, one per bit of `flags`: the
// clocks, the numbers, the bytes, the synchronous actions and the storage. `files` lists the
// slots, and its length counts their bytes.
int32_t EXPORT(zembed_wasm_open)(const zembed_str *options, const zembed_buf *files, uint32_t context, uint32_t flags,
                                 zembed_store *store, zembed_runtime **out) {
  // Context 0 reads as a null pointer, so the host numbers its runtimes from 1.
  if (context == 0 || flags >= 32) abort();
  const zembed_host host = {
      .size = sizeof(zembed_host),
      .context = (void *)(uintptr_t)context,
      .wall = flags & 1 ? js_wall : NULL,
      .monotonic = flags & 1 ? js_monotonic : NULL,
      .number = flags & 2 ? js_number : NULL,
      .bytes = flags & 4 ? js_bytes : NULL,
      .sync_tool = flags & 8 ? js_sync : NULL,
      .backend = flags & 16 ? js_backend : NULL,
      .files = (const zembed_str *)(const void *)files->ptr,
      .files_len = (uint32_t)(files->len / sizeof(zembed_str)),
  };
  return zembed_runtime_open(*options, &host, store, out);
}

// Writes `len` bytes the host copies in through `host_upload`. An append, mode 3, refuses.
int32_t EXPORT(zembed_wasm_fs_write)(zembed_runtime *view, uint32_t mode, const zembed_str *path, uint32_t len, zembed_commit *out) {
  if (mode > 3) return ZEMBED_STATUS_INVALID;
  if (mode == 3) return ZEMBED_STATUS_UNSUPPORTED;
  // A store encodes the write from the caller's bytes, which an upload never holds.
  if (view->host->store != NULL) return ZEMBED_STATUS_UNSUPPORTED;
  if (js_reserve(NULL, len) == NULL) return ZEMBED_STATUS_OUT_OF_MEMORY;
  if (len != 0) host_upload(js_room, 0, len);
  return zembed_runtime_fs_write(view, mode, *path, (zembed_str){js_room, len}, out);
}

// Reads a window, and lists in `out` the address and length of its span.
int32_t EXPORT(zembed_wasm_fs_read)(zembed_runtime *view, const zembed_str *path, uint64_t offset, uint32_t length, zembed_buf *out) {
  static const zembed_reserve reserve = {NULL, js_reserve};
  static zembed_str span;
  *out = (zembed_buf){NULL, 0};
  int32_t code = zembed_runtime_fs_read(view, *path, offset, length, &reserve, &span);
  if (code == 0 && span.len != 0) *out = (zembed_buf){(uint8_t *)&span, sizeof(span)};
  return code;
}

// Opens a store whose tenant lives in the host.
int32_t EXPORT(zembed_store_external)(const uint8_t *key, zembed_store **out) { return store_of(NULL, key, 1, out); }

// Feeds the store's head for `id`, or its absence when `bytes` is null.
int32_t EXPORT(zembed_store_head)(zembed_store *store, const zembed_str *id, uint64_t token, const zembed_str *bytes) {
  const zembed_str head = bytes == NULL ? (zembed_str){NULL, 0} : *bytes;
  int32_t code = zb_store_head(store->raw, STR(*id), token, STR(head), bytes != NULL);
  CHECK();
  return code;
}

int32_t EXPORT(zembed_store_block)(zembed_store *store, const zembed_str *data) {
  int32_t code = zb_store_block(store->raw, STR(*data));
  CHECK();
  return code;
}

static int32_t store_take(zembed_store *store, uint32_t outbox, zembed_buf *out) {
  *out = (zembed_buf){NULL, 0};
  int32_t code = zb_store_take(store->raw, outbox, address_of(out));
  CHECK();
  return code;
}

// Writes each read that refused with `Gap`.
int32_t EXPORT(zembed_store_missing)(zembed_store *store, zembed_buf *out) { return store_take(store, 0, out); }

// Moves the queued writes and exchanges to the host, which sends them in order.
int32_t EXPORT(zembed_store_outbox)(zembed_store *store, zembed_buf *out) { return store_take(store, 1, out); }

// Writes the store ids whose heads the owners check before each call.
int32_t EXPORT(zembed_store_heads)(zembed_runtime *runtime, zembed_buf *out) {
  *out = (zembed_buf){NULL, 0};
  int32_t code = zb_store_heads(runtime->raw, address_of(out));
  CHECK();
  return code;
}

// Reads the machine's receipts into the cache before a named run.
int32_t EXPORT(zembed_store_prefetch)(zembed_runtime *runtime) {
  REFUSE_HELD(runtime->host);
  int32_t code = zb_store_prefetch(runtime->raw);
  CHECK();
  return code;
}

// Refuses every later call after the store refused a proposal.
void EXPORT(zembed_store_fence)(zembed_store *store) {
  zb_store_fence(store->raw);
  CHECK();
}

// Takes the store's answer to an exchange that expected the token `expected`: 0 stored, 1 a
// conflict and 2 a replay. Each refusal fences the store.
int32_t EXPORT(zembed_store_exchanged)(zembed_store *store, uint64_t expected, uint32_t outcome) {
  if (outcome == 0) return 0;
  zembed_store_fence(store);
  if (outcome > 2) return ZEMBED_STATUS_UNCERTAIN;
  return expected == 0 ? ZEMBED_STATUS_ALREADY_EXISTS : ZEMBED_STATUS_OWNERSHIP_LOST;
}
