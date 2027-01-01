// The C half of the runtime's C ABI: the symbols of include/zembed.h, the host's callbacks and
// the memory a host frees.
//
// Each symbol passes its strings as an address and a length, since C compilers pass a small
// struct differently on Windows, on Wasm and once the registers run out. Blood keeps the
// runtimes, the jobs and every rule. This file keeps what Blood cannot: the host's record, whose
// callbacks it calls, the mark of the thread that runs one, and replies from `malloc`.
//
// A trap in the Blood half means that the core broke an invariant, so the process ends, as a
// failed check in the core always did.
#include <stdatomic.h>
#if defined(__wasm__)
// A Wasm module has no C library, and Blood's runtime defines these.
#include <stddef.h>
void *malloc(size_t size);
void *calloc(size_t count, size_t size);
void *realloc(void *ptr, size_t size);
void free(void *ptr);
#define memcpy __builtin_memcpy
#else
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#endif

#include "shim.h"

#if defined(_WIN32)
#include <windows.h>
#include <bcrypt.h>
// What the core and Blood's runtime call beyond the libraries every program links.
#pragma comment(lib, "bcrypt")
#pragma comment(lib, "synchronization")
#pragma comment(lib, "legacy_stdio_definitions")
#pragma comment(lib, "ws2_32")
#elif defined(__wasm__)
#define ENV(name) __attribute__((import_module("env"), import_name(#name))) name
double ENV(zembed_wall_ms)(void);
double ENV(zembed_monotonic_ms)(void);
uint64_t ENV(zembed_seed)(void);
#undef ENV
#else
#include <time.h>
#include <unistd.h>
#if defined(__APPLE__)
#include <pthread.h>
#else
#include <sched.h>
#include <sys/random.h>
#include <sys/syscall.h>
#endif
#endif

#if defined(__wasm__)
// A trap in a Wasm module ends the call by itself.
#define abort __builtin_trap
#define CHECK() do {} while (0)
#else
extern int32_t zembed_last_trap_code(void);
extern const char *zembed_last_trap_msg(void);

static void stop(void) {
  const char *text = zembed_last_trap_msg();
  if (text == NULL) text = "trap";
#if defined(_WIN32)
  // The standard streams of a C library differ between its static and its shared build.
  HANDLE to = GetStdHandle(STD_ERROR_HANDLE);
  DWORD wrote = 0;
  WriteFile(to, "zembed: ", 8, &wrote, NULL);
  WriteFile(to, text, (DWORD)strlen(text), &wrote, NULL);
  WriteFile(to, "\n", 1, &wrote, NULL);
#else
  fprintf(stderr, "zembed: %s\n", text);
#endif
  abort();
}

#define CHECK() do { if (zembed_last_trap_code() != 0) stop(); } while (0)
#endif

// One host record. Each handle and each job of its runtime holds a share.
typedef struct {
  zembed_host host;
  atomic_uint shares;
  // The thread that runs a callback inside a core call, or 0. Every call on the runtime that
  // could run guest code or change a cell returns Busy on that thread until it returns.
  atomic_uint calling;
  // The reply of the last synchronous action, which stays valid until the next one.
  zembed_str answer;
  zembed_store *store;
} zb_host;

struct zembed_store { uint64_t raw; };
struct zembed_live { uint64_t raw; };
struct zembed_runtime { uint64_t raw; zb_host *host; bool owner; };
struct zembed_job { uint64_t raw; zb_host *host; };
struct zembed_session { uint64_t raw; zb_host *host; };
struct zembed_sink { uint8_t *ptr; size_t len, capacity; };

static uint32_t thread_mark(void) {
#if defined(__wasm__)
  return 1;
#elif defined(_WIN32)
  return GetCurrentThreadId() % 0x7fffffffu + 1u;
#elif defined(__APPLE__)
  uint64_t id = 0;
  pthread_threadid_np(NULL, &id);
  return (uint32_t)(id % 0x7fffffffu) + 1u;
#else
  static _Thread_local uint32_t mark;
  if (mark == 0) mark = (uint32_t)(syscall(SYS_gettid) % 0x7fffffff) + 1u;
  return mark;
#endif
}

static uint32_t enter(zb_host *h) { return atomic_exchange_explicit(&h->calling, thread_mark(), memory_order_acq_rel); }
static void leave(zb_host *h, uint32_t was) { atomic_store_explicit(&h->calling, was, memory_order_release); }
static bool held(zb_host *h) {
  uint32_t owner = atomic_load_explicit(&h->calling, memory_order_acquire);
  return owner != 0 && owner == thread_mark();
}

static zb_host *of(uint64_t address) { return (zb_host *)(uintptr_t)address; }
static uint64_t address_of(const void *ptr) { return (uint64_t)(uintptr_t)ptr; }

void zbs_retain(uint64_t host) { atomic_fetch_add_explicit(&of(host)->shares, 1, memory_order_relaxed); }
void zbs_drop(uint64_t host) {
  if (atomic_fetch_sub_explicit(&of(host)->shares, 1, memory_order_acq_rel) == 1) free(of(host));
}

// Clocks and entropy of the system.

int64_t zbs_now(void) {
#if defined(__wasm__)
  double ms = zembed_wall_ms();
  return ms > 0 ? (int64_t)(ms * 1e6) : 0;
#elif defined(_WIN32)
  FILETIME t;
  GetSystemTimePreciseAsFileTime(&t);
  uint64_t ticks = (uint64_t)t.dwHighDateTime << 32 | t.dwLowDateTime;
  return (int64_t)(ticks - 116444736000000000ull) * 100;
#else
  struct timespec t;
  clock_gettime(CLOCK_REALTIME, &t);
  return (int64_t)t.tv_sec * 1000000000 + t.tv_nsec;
#endif
}

int64_t zbs_awake(void) {
#if defined(__wasm__)
  double ms = zembed_monotonic_ms();
  return ms > 0 ? (int64_t)(ms * 1e6) : 0;
#elif defined(_WIN32)
  LARGE_INTEGER count, frequency;
  QueryPerformanceCounter(&count);
  QueryPerformanceFrequency(&frequency);
  return count.QuadPart / frequency.QuadPart * 1000000000 + count.QuadPart % frequency.QuadPart * 1000000000 / frequency.QuadPart;
#else
  struct timespec t;
#if defined(__APPLE__)
  clock_gettime(CLOCK_UPTIME_RAW, &t);
#else
  clock_gettime(CLOCK_MONOTONIC, &t);
#endif
  return (int64_t)t.tv_sec * 1000000000 + t.tv_nsec;
#endif
}

// The processor time of the process or this thread. A WebAssembly module has no such clock.
int64_t zbs_cpu(uint32_t thread) {
#if defined(__wasm__)
  (void)thread;
  return zbs_awake();
#elif defined(_WIN32)
  FILETIME created, exited, kernel, user;
  BOOL read = thread ? GetThreadTimes(GetCurrentThread(), &created, &exited, &kernel, &user)
                     : GetProcessTimes(GetCurrentProcess(), &created, &exited, &kernel, &user);
  if (!read) return 0;
  uint64_t ticks = ((uint64_t)kernel.dwHighDateTime << 32 | kernel.dwLowDateTime) + ((uint64_t)user.dwHighDateTime << 32 | user.dwLowDateTime);
  return (int64_t)ticks * 100;
#else
  struct timespec t;
  clock_gettime(thread ? CLOCK_THREAD_CPUTIME_ID : CLOCK_PROCESS_CPUTIME_ID, &t);
  return (int64_t)t.tv_sec * 1000000000 + t.tv_nsec;
#endif
}

void zbs_entropy(uint8_t *out, size_t len) {
#if defined(__wasm__)
  for (size_t i = 0; i < len;) {
    uint64_t word = zembed_seed();
    for (size_t n = 0; n < 8 && i < len; n++, i++) out[i] = (uint8_t)(word >> (8 * n));
  }
#elif defined(_WIN32)
  if (BCryptGenRandom(NULL, out, (ULONG)len, BCRYPT_USE_SYSTEM_PREFERRED_RNG) != 0) abort();
#elif defined(__APPLE__)
  arc4random_buf(out, len);
#else
  for (size_t at = 0; at < len;) {
    ssize_t n = getrandom(out + at, len - at, 0);
    if (n > 0) at += (size_t)n;
  }
#endif
}

void zbs_pause(void) {
#if defined(_WIN32)
  SwitchToThread();
#elif defined(__APPLE__)
  sched_yield();
#elif !defined(__wasm__)
  sched_yield();
#endif
}

// A Wasm memory holds zeros it must write and never shrinks, so a cell's heap grows there.
int32_t zbs_grows(void) {
#if defined(__wasm__)
  return 1;
#else
  return 0;
#endif
}

// A failed allocation in Blood traps, and a trap ends every cell of a Wasm module. A cell opens only
// while its heap and ROOM more fit, which leaves the open cells their small allocations. Below the
// last 256 MiB the memory can grow, so no call probes it: a block that is freed stays in the module.
int32_t zbs_fits(uint64_t bytes) {
#if defined(__wasm__)
  enum { PAGE = 1 << 16, PAGES = 1 << 16, LAST = 256 << 4, ROOM = 16 << 20 };
  if (bytes < (uint64_t)(LAST / 2) * PAGE && __builtin_wasm_memory_size(0) < PAGES - LAST) return 1;
  if (bytes > UINT32_MAX / 2) return 0;
  // Without `volatile`, Clang takes the pair for one that cannot fail and drops it.
  void *volatile block = malloc((size_t)bytes + ROOM);
  if (block == NULL) return 0;
  free(block);
  return 1;
#else
  (void)bytes;
  return 1;
#endif
}

// The host's callbacks. Each marks its thread while it runs.

double zbs_wall(uint64_t host) {
  zb_host *h = of(host);
  uint32_t was = enter(h);
  double ms = h->host.wall(h->host.context);
  leave(h, was);
  return ms;
}

double zbs_monotonic(uint64_t host) {
  zb_host *h = of(host);
  uint32_t was = enter(h);
  double ms = h->host.monotonic(h->host.context);
  leave(h, was);
  return ms;
}

double zbs_number(uint64_t host) {
  zb_host *h = of(host);
  uint32_t was = enter(h);
  double x = h->host.number(h->host.context);
  leave(h, was);
  return x;
}

uint32_t zbs_bytes(uint64_t host, uint8_t *out, size_t len) {
  zb_host *h = of(host);
  uint32_t was = enter(h);
  bool filled = h->host.bytes(h->host.context, out, len);
  leave(h, was);
  return filled;
}

// Runs a synchronous action and returns its code, or -1 without a handler. `zbs_answer` copies
// the reply of `*len` bytes.
int32_t zbs_sync(uint64_t host, const uint8_t *name, size_t name_len, const uint8_t *input, size_t input_len, uint64_t *len) {
  zb_host *h = of(host);
  h->answer = (zembed_str){NULL, 0};
  *len = 0;
  if (h->host.sync_tool == NULL) return -1;
  uint32_t was = enter(h);
  int32_t code = h->host.sync_tool(h->host.context, (zembed_str){name, name_len}, (zembed_str){input, input_len}, &h->answer);
  leave(h, was);
  if (h->answer.ptr == NULL) h->answer.len = 0;
  *len = h->answer.len;
  return code;
}

void zbs_answer(uint64_t host, uint8_t *out, size_t len) {
  if (len != 0) memcpy(out, of(host)->answer.ptr, len);
}

// Calls the host's storage, and keeps the reply until `zbs_reply`.
uint32_t zbs_backend(uint64_t host, uint32_t op, const uint8_t *path, size_t path_len, const uint8_t *arg, size_t arg_len,
                     uint64_t *sink, uint64_t *len) {
  zb_host *h = of(host);
  zembed_sink *reply = calloc(1, sizeof(zembed_sink));
  if (reply == NULL) return ZEMBED_BACKEND_STORAGE;
  static const uint8_t none = 0;
  uint32_t was = enter(h);
  uint32_t code = h->host.backend(h->host.context, op, path_len ? path : &none, (uint32_t)path_len, arg_len ? arg : &none,
                                  (uint32_t)arg_len, reply);
  leave(h, was);
  *sink = address_of(reply);
  *len = reply->len;
  return code;
}

// Copies the reply out and frees it.
void zbs_reply(uint64_t sink, uint8_t *out, size_t len) {
  zembed_sink *reply = (zembed_sink *)(uintptr_t)sink;
  if (reply == NULL) return;
  if (len != 0) memcpy(out, reply->ptr, len);
  free(reply->ptr);
  free(reply);
}

uint8_t *zembed_sink_reserve(zembed_sink *sink, uint32_t len) {
  // A file holds at most 1 GiB, and a list or a stat is smaller than its files.
  const size_t bound = (size_t)1 << 30;
  if (len > bound - (sink->len < bound ? sink->len : bound)) return NULL;
  size_t need = sink->len + len;
  if (need > sink->capacity || sink->ptr == NULL) {
    size_t room = sink->capacity * 2 > need ? sink->capacity * 2 : need;
    uint8_t *grown = realloc(sink->ptr, room ? room : 1);
    if (grown == NULL) return NULL;
    sink->ptr = grown;
    sink->capacity = room;
  }
  uint8_t *start = sink->ptr + sink->len;
  sink->len = need;
  return start;
}

uint64_t zbs_store(uint64_t host) { return of(host)->store->raw; }

uint64_t zbs_slot(uint64_t host, uint32_t slot) {
  const zembed_str *file = &of(host)->host.files[slot];
  return file->ptr == NULL ? 0 : file->len;
}

void zbs_slot_copy(uint64_t host, uint32_t slot, uint8_t *out, size_t len) {
  if (len != 0) memcpy(out, of(host)->host.files[slot].ptr, len);
}

// Replies.

// Gives the host its own copy of `bytes`. Returns 0 without memory.
uint32_t zbs_give(uint64_t reply, const uint8_t *bytes, size_t len) {
  zembed_buf *out = (zembed_buf *)(uintptr_t)reply;
  uint8_t *copy = malloc(len ? len : 1);
  if (copy == NULL) return 0;
  if (len != 0) memcpy(copy, bytes, len);
  *out = (zembed_buf){copy, len};
  return 1;
}

// Reserves a reply of `len` bytes that `zbs_put` fills, and returns its address.
uint64_t zbs_room(uint64_t reply, uint64_t len) {
  zembed_buf *out = (zembed_buf *)(uintptr_t)reply;
  uint8_t *room = malloc(len ? (size_t)len : 1);
  if (room == NULL) return 0;
  *out = (zembed_buf){room, (size_t)len};
  return address_of(room);
}

uint64_t zbs_reserve(uint64_t reserve, uint32_t len) {
  const zembed_reserve *r = (const zembed_reserve *)(uintptr_t)reserve;
  return address_of(r->allocate(r->context, len));
}

void zbs_put(uint64_t to, const uint8_t *bytes, size_t len) {
  if (len != 0) memcpy((void *)(uintptr_t)to, bytes, len);
}

void zbs_view(uint64_t out, uint64_t ptr, uint64_t len) {
  *(zembed_str *)(uintptr_t)out = (zembed_str){(const uint8_t *)(uintptr_t)ptr, (size_t)len};
}

// Lends the volume's own bytes.
void zbs_lend(uint64_t out, const uint8_t *bytes, size_t len) { *(zembed_str *)(uintptr_t)out = (zembed_str){bytes, len}; }

void zbs_commit(uint64_t out, uint32_t status, uint32_t revision, const uint8_t *machine, size_t machine_len, const uint8_t *path,
                size_t path_len) {
  zembed_commit *c = (zembed_commit *)(uintptr_t)out;
  c->status = status;
  c->path_len = 0;
  if (status != 0) return;
  c->revision = revision;
  memcpy(c->incarnation, machine, machine_len);
  c->path_len = (uint32_t)path_len;
  memcpy(c->path, path, path_len);
}

void zbs_stat(uint64_t out, double atime, double mtime, double ctime, double birthtime, uint32_t size, uint32_t type, uint32_t mode,
              uint32_t nlink, uint32_t uid, uint32_t gid) {
  *(zembed_stat *)(uintptr_t)out = (zembed_stat){atime, mtime, ctime, birthtime, size, type, mode, nlink, uid, gid};
}

void zembed_free(zembed_buf buf) { free(buf.ptr); }

// Runtimes.

#define STR(s) ((s).ptr ? (s).ptr : (const uint8_t *)""), ((s).ptr ? (s).len : 0)
#define REFUSE_HELD(h) do { if (held(h)) return ZEMBED_STATUS_BUSY; } while (0)

static int32_t runtime_of(uint64_t raw, zb_host *host, bool owner, zembed_runtime **out) {
  zembed_runtime *box = malloc(sizeof(zembed_runtime));
  if (box == NULL) {
    zb_release(raw);
    CHECK();
    return ZEMBED_STATUS_OUT_OF_MEMORY;
  }
  *box = (zembed_runtime){raw, host, owner};
  *out = box;
  return 0;
}

// The address of a new handle of the action's view `raw`, or 0 without memory.
uint64_t zbs_handle(uint64_t raw, uint64_t host) {
  zembed_runtime *box = malloc(sizeof(zembed_runtime));
  if (box != NULL) *box = (zembed_runtime){raw, of(host), false};
  return address_of(box);
}

static int32_t job_of(uint64_t raw, zb_host *host, zembed_job **out) {
  zembed_job *job = malloc(sizeof(zembed_job));
  if (job == NULL) {
    zb_job_release(raw);
    CHECK();
    return ZEMBED_STATUS_OUT_OF_MEMORY;
  }
  *job = (zembed_job){raw, host};
  *out = job;
  return 0;
}

int32_t zembed_runtime_create(zembed_str options, const zembed_host *host, zembed_runtime **out) {
  return zembed_runtime_open(options, host, NULL, out);
}

int32_t zembed_runtime_open(zembed_str options, const zembed_host *host, zembed_store *store, zembed_runtime **out) {
  *out = NULL;
  zb_host *h = calloc(1, sizeof(zb_host));
  if (h == NULL) return ZEMBED_STATUS_OUT_OF_MEMORY;
  // A host built against an older header passes a shorter record, whose missing fields read as
  // null.
  if (host != NULL) memcpy(&h->host, host, host->size < sizeof(zembed_host) ? host->size : sizeof(zembed_host));
  h->store = store;
  uint32_t serves = store != NULL ? ZB_STORE : 0;
  if (h->host.wall != NULL && h->host.monotonic != NULL) serves |= ZB_CLOCK;
  if (h->host.bytes != NULL) serves |= ZB_BYTES;
  if (h->host.bytes != NULL && h->host.number != NULL) serves |= ZB_NUMBER;
  if (h->host.backend != NULL) serves |= ZB_FILES;
  uint64_t raw = 0;
  int32_t code = zb_open(STR(options), address_of(h), serves, h->host.files ? h->host.files_len : 0, &raw);
  CHECK();
  if (code != 0) {
    free(h);
    return code;
  }
  h->host.files = NULL;
  h->host.files_len = 0;
  return runtime_of(raw, h, true, out);
}

int32_t zembed_runtime_scope(zembed_runtime *view, zembed_str options, zembed_runtime **out) {
  REFUSE_HELD(view->host);
  *out = NULL;
  uint64_t raw = 0;
  int32_t code = zb_scope(view->raw, STR(options), &raw);
  CHECK();
  return code != 0 ? code : runtime_of(raw, view->host, false, out);
}

void zembed_runtime_revoke(zembed_runtime *view) {
  if (view->owner) zb_close(view->raw); else zb_revoke(view->raw);
  CHECK();
}

void zembed_runtime_close(zembed_runtime *runtime) {
  zb_close(runtime->raw);
  CHECK();
}

void zembed_runtime_release(zembed_runtime *view) {
  zb_release(view->raw);
  CHECK();
  free(view);
}

int32_t zembed_runtime_capabilities(zembed_runtime *view, zembed_buf *out) {
  REFUSE_HELD(view->host);
  int32_t code = zb_capabilities(view->raw, address_of(out));
  CHECK();
  return code;
}

int32_t zembed_runtime_id(zembed_runtime *view, zembed_buf *out) {
  int32_t code = zb_id(view->raw, address_of(out));
  CHECK();
  return code;
}

int32_t zembed_runtime_refusal(zembed_runtime *view, zembed_buf *out) {
  int32_t code = zb_refusal(view->raw, address_of(out));
  CHECK();
  return code;
}

int32_t zembed_runtime_fs(zembed_runtime *view, zembed_str action, zembed_str input, zembed_buf *out) {
  REFUSE_HELD(view->host);
  int32_t code = zb_fs(view->raw, 0, STR(action), STR(input), (const uint8_t *)"", 0, address_of(out));
  CHECK();
  return code;
}

int32_t zembed_runtime_fs_bytes(zembed_runtime *view, zembed_str action, zembed_str input, zembed_str data, zembed_buf *out) {
  REFUSE_HELD(view->host);
  int32_t code = zb_fs(view->raw, 1, STR(action), STR(input), STR(data), address_of(out));
  CHECK();
  return code;
}

int32_t zembed_runtime_fs_read(zembed_runtime *view, zembed_str path, uint64_t offset, uint32_t length, const zembed_reserve *reserve,
                               zembed_str *out) {
  *out = (zembed_str){NULL, 0};
  int32_t code = zb_fs_read(view->raw, STR(path), offset, length, address_of(reserve), address_of(out));
  CHECK();
  return code;
}

int32_t zembed_runtime_fs_readdir(zembed_runtime *view, zembed_str path, const zembed_reserve *reserve, zembed_str *out) {
  *out = (zembed_str){NULL, 0};
  int32_t code = zb_fs_readdir(view->raw, STR(path), address_of(reserve), address_of(out));
  CHECK();
  return code;
}

int32_t zembed_runtime_fs_write(zembed_runtime *view, uint32_t mode, zembed_str path, zembed_str data, zembed_commit *out) {
  if (mode > 3) return ZEMBED_STATUS_INVALID;
  int32_t code = zb_fs_write(view->raw, mode, STR(path), STR(data), address_of(out));
  CHECK();
  return code;
}

int32_t zembed_runtime_fs_stat(zembed_runtime *view, zembed_str path, uint32_t follow, zembed_stat *out) {
  if (follow > 1) return ZEMBED_STATUS_INVALID;
  int32_t code = zb_fs_stat(view->raw, STR(path), follow, address_of(out));
  CHECK();
  return code;
}

int32_t zembed_backend_answer(zembed_runtime *runtime, uint32_t op, zembed_str path, zembed_str arg, uint32_t code, zembed_str reply) {
  int32_t result = zb_backend_answer(runtime->raw, op, STR(path), STR(arg), code, STR(reply));
  CHECK();
  return result;
}

// Jobs.

int32_t zembed_runtime_spawn(zembed_runtime *runtime, zembed_str source, zembed_str options, zembed_job **out) {
  return zembed_runtime_spawn_reusing(runtime, source, options, NULL, out);
}

int32_t zembed_runtime_spawn_reusing(zembed_runtime *runtime, zembed_str source, zembed_str options, zembed_job *previous,
                                     zembed_job **out) {
  REFUSE_HELD(runtime->host);
  *out = NULL;
  uint64_t old = 0;
  if (previous != NULL) {
    old = previous->raw;
    free(previous);
  }
  uint64_t raw = 0;
  int32_t code = zb_spawn(runtime->raw, STR(source), STR(options), old, &raw);
  CHECK();
  return code != 0 ? code : job_of(raw, runtime->host, out);
}

int32_t zembed_runtime_restore(zembed_runtime *runtime, zembed_str snapshot, zembed_str options, zembed_job **out) {
  REFUSE_HELD(runtime->host);
  *out = NULL;
  if (!runtime->owner) return ZEMBED_STATUS_UNSUPPORTED;
  uint64_t raw = 0;
  int32_t code = zb_restore(runtime->raw, STR(snapshot), STR(options), &raw);
  CHECK();
  return code != 0 ? code : job_of(raw, runtime->host, out);
}

int32_t zembed_runtime_restore_checkpoint(zembed_runtime *runtime, zembed_str language, zembed_str checkpoint, zembed_str replies,
                                          zembed_job **out) {
  REFUSE_HELD(runtime->host);
  *out = NULL;
  uint64_t raw = 0;
  int32_t code = zb_restore_checkpoint(runtime->raw, STR(language), STR(checkpoint), STR(replies), &raw);
  CHECK();
  return code != 0 ? code : job_of(raw, runtime->host, out);
}

void zembed_job_release(zembed_job *job) {
  zb_job_release(job->raw);
  CHECK();
  free(job);
}

int32_t zembed_job_state(zembed_job *job, zembed_buf *out) {
  // A callback runs inside a call that holds the job.
  REFUSE_HELD(job->host);
  int32_t code = zb_job_state(job->raw, 0, address_of(out));
  CHECK();
  return code;
}

int32_t zembed_job_delta(zembed_job *job, zembed_buf *out) {
  REFUSE_HELD(job->host);
  int32_t code = zb_job_state(job->raw, 1, address_of(out));
  CHECK();
  return code;
}

int32_t zembed_job_resolve(zembed_job *job, uint32_t id, zembed_str value, double now) {
  REFUSE_HELD(job->host);
  int32_t code = zb_job_resolve(job->raw, id, STR(value), now);
  CHECK();
  return code;
}

int32_t zembed_job_reject(zembed_job *job, uint32_t id, zembed_str message, double now) {
  REFUSE_HELD(job->host);
  int32_t code = zb_job_reject(job->raw, id, STR(message), now);
  CHECK();
  return code;
}

int32_t zembed_job_proceed(zembed_job *job) {
  REFUSE_HELD(job->host);
  int32_t code = zb_job_proceed(job->raw);
  CHECK();
  return code;
}

int32_t zembed_job_snapshot(zembed_job *job, zembed_buf *out) {
  REFUSE_HELD(job->host);
  int32_t code = zb_job_snapshot(job->raw, address_of(out));
  CHECK();
  return code;
}

int32_t zembed_job_checkpoint(zembed_job *job, zembed_buf *out) {
  REFUSE_HELD(job->host);
  int32_t code = zb_job_checkpoint(job->raw, address_of(out));
  CHECK();
  return code;
}

int32_t zembed_job_answers(zembed_job *job, zembed_buf *out) {
  REFUSE_HELD(job->host);
  int32_t code = zb_job_answers(job->raw, address_of(out));
  CHECK();
  return code;
}

// Runs, calls and their steps.

int32_t zembed_runtime_declarations(zembed_runtime *view, zembed_buf *out) {
  REFUSE_HELD(view->host);
  int32_t code = zb_declarations(view->raw, address_of(out));
  CHECK();
  return code;
}

int32_t zembed_runtime_exec(zembed_runtime *view, zembed_str source, zembed_str options, zembed_job **out) {
  REFUSE_HELD(view->host);
  *out = NULL;
  uint64_t raw = 0;
  int32_t code = zb_exec(view->raw, STR(source), STR(options), &raw);
  CHECK();
  return code != 0 ? code : job_of(raw, view->host, out);
}

int32_t zembed_runtime_invoke(zembed_runtime *view, zembed_str name, zembed_str input, zembed_job **out) {
  REFUSE_HELD(view->host);
  *out = NULL;
  uint64_t raw = 0;
  int32_t code = zb_invoke(view->raw, STR(name), STR(input), &raw);
  CHECK();
  return code != 0 ? code : job_of(raw, view->host, out);
}

int32_t zembed_job_step(zembed_job *job, zembed_buf *out) {
  REFUSE_HELD(job->host);
  int32_t code = zb_job_step(job->raw, address_of(out));
  CHECK();
  return code;
}

int32_t zembed_job_settle(zembed_job *job, uint64_t token, zembed_str reply) {
  REFUSE_HELD(job->host);
  int32_t code = zb_job_settle(job->raw, token, STR(reply));
  CHECK();
  return code;
}

int32_t zembed_job_result(zembed_job *job, zembed_buf *out) {
  REFUSE_HELD(job->host);
  int32_t code = zb_job_result(job->raw, address_of(out));
  CHECK();
  return code;
}

int32_t zembed_job_cancel(zembed_job *job) {
  REFUSE_HELD(job->host);
  int32_t code = zb_job_cancel(job->raw);
  CHECK();
  return code;
}

// Sessions.

static int32_t session_of(uint64_t raw, zb_host *host, zembed_session **out) {
  zembed_session *session = malloc(sizeof(zembed_session));
  if (session == NULL) {
    zb_session_release(raw);
    CHECK();
    return ZEMBED_STATUS_OUT_OF_MEMORY;
  }
  *session = (zembed_session){raw, host};
  *out = session;
  return 0;
}

int32_t zembed_session_create(zembed_runtime *runtime, zembed_str options, zembed_session **out) {
  REFUSE_HELD(runtime->host);
  *out = NULL;
  uint64_t raw = 0;
  int32_t code = zb_session_create(runtime->raw, STR(options), &raw);
  CHECK();
  return code != 0 ? code : session_of(raw, runtime->host, out);
}

int32_t zembed_session_restore(zembed_runtime *runtime, zembed_str snapshot, zembed_str options, zembed_session **out) {
  REFUSE_HELD(runtime->host);
  *out = NULL;
  uint64_t raw = 0;
  int32_t code = zb_session_restore(runtime->raw, STR(snapshot), STR(options), &raw);
  CHECK();
  return code != 0 ? code : session_of(raw, runtime->host, out);
}

int32_t zembed_session_exec(zembed_session *session, zembed_str source, zembed_str options, zembed_job **out) {
  REFUSE_HELD(session->host);
  *out = NULL;
  uint64_t raw = 0;
  int32_t code = zb_session_exec(session->raw, STR(source), STR(options), &raw);
  CHECK();
  return code != 0 ? code : job_of(raw, session->host, out);
}

int32_t zembed_session_spawn(zembed_session *session, zembed_str source, zembed_str options, zembed_job **out) {
  REFUSE_HELD(session->host);
  *out = NULL;
  uint64_t raw = 0;
  int32_t code = zb_session_spawn(session->raw, STR(source), STR(options), &raw);
  CHECK();
  return code != 0 ? code : job_of(raw, session->host, out);
}

int32_t zembed_session_snapshot(zembed_session *session, zembed_buf *out) {
  REFUSE_HELD(session->host);
  int32_t code = zb_session_snapshot(session->raw, address_of(out));
  CHECK();
  return code;
}

int32_t zembed_session_current(zembed_session *session, zembed_job **out) {
  REFUSE_HELD(session->host);
  *out = NULL;
  uint64_t raw = 0;
  int32_t code = zb_session_current(session->raw, &raw);
  CHECK();
  return code != 0 ? code : job_of(raw, session->host, out);
}

int32_t zembed_session_close(zembed_session *session) {
  REFUSE_HELD(session->host);
  int32_t code = zb_session_close(session->raw);
  CHECK();
  return code;
}

void zembed_session_release(zembed_session *session) {
  zb_session_release(session->raw);
  CHECK();
  free(session);
}

// The owner's network receipts.
int32_t zembed_runtime_net(zembed_runtime *view, zembed_str action, zembed_str input, zembed_buf *out) {
  REFUSE_HELD(view->host);
  if (!view->owner) return ZEMBED_STATUS_DENIED;
  int32_t code = zb_net(view->raw, STR(action), STR(input), address_of(out));
  CHECK();
  return code;
}

// Stores.

#include "sqlite.inc.h"

// Opens a store in the SQLite file `path`, or without one in this process or a JavaScript host.
static int32_t store_of(const char *path, const uint8_t *key, uint32_t external, zembed_store **out) {
  *out = NULL;
#ifndef ZEMBED_SQLITE
  if (path != NULL) return ZEMBED_STATUS_UNSUPPORTED;
#endif
  zembed_store *store = malloc(sizeof(zembed_store));
  if (store == NULL) return ZEMBED_STATUS_OUT_OF_MEMORY;
  uint8_t drawn[32];
  if (key == NULL) zbs_entropy(drawn, sizeof(drawn));
  if (key == NULL) key = drawn;
#ifdef ZEMBED_SQLITE
  int32_t code = path != NULL ? zb_store_sqlite((const uint8_t *)path, strlen(path), key, 32, &store->raw)
                              : zb_store_open(key, 32, external, &store->raw);
#else
  int32_t code = zb_store_open(key, 32, external, &store->raw);
#endif
  CHECK();
  if (code != 0) {
    free(store);
    return code;
  }
  *out = store;
  return 0;
}

int32_t zembed_store_open(const char *path, const uint8_t *key, zembed_store **out) { return store_of(path, key, 0, out); }

int32_t zembed_store_memory(zembed_store **out) { return store_of(NULL, NULL, 0, out); }

void zembed_store_release(zembed_store *store) {
  zb_store_release(store->raw);
  CHECK();
  free(store);
}

int32_t zembed_live_claim(zembed_runtime *view, zembed_str mount, zembed_live **out) {
  *out = NULL;
  uint64_t raw = 0;
  int32_t code = zb_live_claim(view->raw, STR(mount), &raw);
  CHECK();
  if (code != 0) return code;
  zembed_live *live = malloc(sizeof(zembed_live));
  if (live == NULL) {
    zb_live_release(raw);
    CHECK();
    return ZEMBED_STATUS_OUT_OF_MEMORY;
  }
  *live = (zembed_live){raw};
  *out = live;
  return 0;
}

int32_t zembed_live_execute(zembed_live *live, zembed_str requests, zembed_buf *out) {
  int32_t code = zb_live_execute(live->raw, STR(requests), address_of(out));
  CHECK();
  return code;
}

void zembed_live_release(zembed_live *live) {
  zb_live_release(live->raw);
  CHECK();
  free(live);
}

int32_t zembed_live_decide(uint32_t flags, uint32_t record) {
  int32_t action = zb_live_decide(flags, record);
  CHECK();
  return action;
}

// Scripts.

int32_t zembed_runtime_sh(zembed_runtime *view, zembed_str source, zembed_job **out) {
  REFUSE_HELD(view->host);
  *out = NULL;
  uint64_t raw = 0;
  int32_t code = zb_sh(view->raw, STR(source), &raw);
  CHECK();
  return code != 0 ? code : job_of(raw, view->host, out);
}

int32_t zembed_runtime_sh_inspect(zembed_runtime *view, zembed_str source, zembed_str options, zembed_buf *out) {
  REFUSE_HELD(view->host);
  int32_t code = zb_sh_inspect(view->raw, STR(source), STR(options), address_of(out));
  CHECK();
  return code;
}

int32_t zembed_runtime_py(zembed_runtime *view, zembed_str source, zembed_str options, zembed_job **out) {
  REFUSE_HELD(view->host);
  *out = NULL;
  uint64_t raw = 0;
  int32_t code = zb_py(view->raw, STR(source), STR(options), &raw);
  CHECK();
  return code != 0 ? code : job_of(raw, view->host, out);
}

// Images.

int32_t zembed_libraries(zembed_buf *out) {
  int32_t code = zb_libraries(address_of(out));
  CHECK();
  return code;
}

int32_t zembed_images_check(zembed_str image) {
  int32_t code = zb_images_check(STR(image));
  CHECK();
  return code;
}

int32_t zembed_images_build(zembed_str scripts, zembed_buf *out) {
  int32_t code = zb_images_build(STR(scripts), address_of(out));
  CHECK();
  return code;
}

#if defined(ZEMBED_LIBRARY)
#include "heap.inc.h"
#elif defined(__wasm__)
#include "js.inc.h"
#endif
