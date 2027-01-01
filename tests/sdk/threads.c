// threads.c - calls include/zembed.h on one runtime from several threads.
//
//   cc -Iinclude tests/sdk/threads.c LIBRARY -lm -lpthread -o /tmp/threads && /tmp/threads
//
// `shared` reads, appends and stats through a runtime and a view of it at once, revokes the view and
// closes the runtime meanwhile. No append may be lost, and none may commit after its handle ended.
// `released` releases a view while a read of another thread runs. The read must end as usual, and
// the view's memory must go.
// `stale` calls a copy of a released handle, which has to fail. A wait for it would never end.
#define _GNU_SOURCE
#include <malloc.h>
#include <pthread.h>
#include <sched.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include "zembed.h"

enum { THREADS = 6, ROUNDS = 40, CALLS = 400, RELEASES = 3000 };

static zembed_str str(const char *s) { return (zembed_str){(const uint8_t *)s, strlen(s)}; }

static void require(const char *what, bool holds) {
  if (holds) return;
  printf("FAIL %s\n", what);
  exit(1);
}

static zembed_runtime *open(void) {
  static const char options[] =
      "{\"tools\":[{\"type\":\"fs\",\"backend\":false,\"mounts\":[],\"readOnly\":[],\"github\":[],\"live\":[],\"liveBindings\":[],\"liveBytes\":[]}],"
      "\"files\":[],\"limits\":{},\"env\":[],\"lite\":false,\"cwd\":\"/work\",\"restore\":false}";
  zembed_host host = {.size = sizeof host};
  zembed_runtime *runtime = NULL;
  require("create", zembed_runtime_create(str(options), &host, &runtime) == 0);
  return runtime;
}

static zembed_runtime *scope(zembed_runtime *runtime) {
  zembed_runtime *view = NULL;
  require("scope", zembed_runtime_scope(runtime, str(""), &view) == 0);
  return view;
}

static uint8_t *copy(void *context, uint32_t len) { return len <= 64 ? context : NULL; }

static uint32_t size_of(zembed_runtime *runtime) {
  zembed_stat stat;
  require("stat", zembed_runtime_fs_stat(runtime, str("/work/log"), 1, &stat) == 0);
  return stat.size;
}

typedef struct { zembed_runtime *handle; atomic_uint *committed; atomic_uint *calls; } Worker;

static void *work(void *context) {
  const Worker *w = context;
  uint8_t bytes[64];
  zembed_reserve reserve = {bytes, copy};
  bool ended = false;
  for (int i = 0; i < CALLS; i++) {
    atomic_fetch_add(w->calls, 1);
    zembed_str out;
    int32_t code = zembed_runtime_fs_read(w->handle, str("/work/log"), 0, 8, &reserve, &out);
    if (code == 0) require("bytes", out.len == 8 && memcmp(bytes, "12345678", 8) == 0);
    require("read", code == 0 || code == ZEMBED_STATUS_CLOSED);
    zembed_commit commit;
    code = zembed_runtime_fs_write(w->handle, 3, str("/work/log"), str("12345678"), &commit);
    require("append", code == 0 || code == ZEMBED_STATUS_CLOSED);
    require("append after the end", !ended || code != 0);
    if (code == 0) atomic_fetch_add(w->committed, 1); else ended = true;
  }
  return NULL;
}

static void shared(void) {
  for (int round = 0; round < ROUNDS; round++) {
    zembed_runtime *runtime = open(), *view = scope(runtime), *kept = scope(runtime);
    zembed_commit commit;
    require("write", zembed_runtime_fs_write(runtime, 0, str("/work/log"), str("12345678"), &commit) == 0);
    atomic_uint committed = 1, calls = 0;
    Worker workers[THREADS];
    pthread_t threads[THREADS];
    for (int i = 0; i < THREADS; i++) {
      workers[i] = (Worker){i % 3 == 0 ? runtime : i % 3 == 1 ? view : kept, &committed, &calls};
      require("thread", pthread_create(&threads[i], NULL, work, &workers[i]) == 0);
    }
    while (atomic_load(&calls) < CALLS) sched_yield();
    zembed_runtime_revoke(view);
    zembed_str out;
    require("revoked", zembed_runtime_fs_read(view, str("/work/log"), 0, 8, NULL, &out) == ZEMBED_STATUS_CLOSED);
    require("appends", size_of(kept) >= 8);
    if (round % 2 == 1) {
      zembed_runtime_close(runtime);
      require("closed", zembed_runtime_fs_read(kept, str("/work/log"), 0, 8, NULL, &out) == ZEMBED_STATUS_CLOSED);
    }
    for (int i = 0; i < THREADS; i++) pthread_join(threads[i], NULL);
    if (round % 2 == 0) require("lost append", size_of(runtime) == 8 * atomic_load(&committed));
    zembed_runtime_release(view);
    zembed_runtime_release(runtime);
    zembed_runtime_release(kept);
  }
}

typedef struct { zembed_runtime *view; atomic_uint inside, releasing; uint8_t bytes[64]; } Held;

// Runs inside the read, so the release starts while the call holds the view.
static uint8_t *hold(void *context, uint32_t len) {
  Held *held = context;
  atomic_store(&held->inside, 1);
  while (atomic_load(&held->releasing) == 0) sched_yield();
  for (int i = 0; i < 3; i++) sched_yield();
  return len <= sizeof held->bytes ? held->bytes : NULL;
}

static void *read_held(void *context) {
  Held *held = context;
  zembed_reserve reserve = {held, hold};
  zembed_str out;
  int32_t code = zembed_runtime_fs_read(held->view, str("/work/log"), 0, 8, &reserve, &out);
  require("held read", code == 0 && out.len == 8 && memcmp(held->bytes, "12345678", 8) == 0);
  return NULL;
}

static void released(void) {
  zembed_runtime *runtime = open();
  zembed_commit commit;
  require("write", zembed_runtime_fs_write(runtime, 0, str("/work/log"), str("12345678"), &commit) == 0);
  size_t before = 0;
  for (int i = 0; i < RELEASES; i++) {
    if (i == RELEASES / 3) before = mallinfo2().uordblks;
    Held held = {.view = scope(runtime)};
    pthread_t thread;
    require("thread", pthread_create(&thread, NULL, read_held, &held) == 0);
    while (atomic_load(&held.inside) == 0) sched_yield();
    atomic_store(&held.releasing, 1);
    zembed_runtime_release(held.view);
    pthread_join(thread, NULL);
  }
  size_t after = mallinfo2().uordblks;
  if (after > before + 65536) printf("%zu bytes stayed\n", after - before);
  require("released views stay", after <= before + 65536);
  require("the runtime ended", size_of(runtime) == 8);
  zembed_runtime_release(runtime);
}

typedef union { uint64_t words[3]; zembed_runtime *align; } Copy;

static void stale(void) {
  zembed_runtime *runtime = open(), *view = scope(runtime);
  zembed_job *job = NULL;
  zembed_session *session = NULL;
  require("exec", zembed_runtime_exec(runtime, str("1"), str("{}"), &job) == 0);
  require("session", zembed_session_create(runtime, str("{}"), &session) == 0);
  // The library frees a handle's own memory, so the calls read copies. The host inside lives on.
  Copy of_view, of_job, of_session;
  memcpy(&of_view, view, sizeof of_view);
  memcpy(&of_job, job, 16);
  memcpy(&of_session, session, 16);
  zembed_job_release(job);
  zembed_session_release(session);
  zembed_runtime_release(view);
  alarm(20);
  zembed_str text;
  zembed_buf out = {0};
  zembed_runtime *gone = (zembed_runtime *)&of_view;
  require("stale read", zembed_runtime_fs_read(gone, str("/work/log"), 0, 8, NULL, &text) == ZEMBED_STATUS_INVALID);
  require("stale view", zembed_runtime_capabilities(gone, &out) == ZEMBED_STATUS_INVALID);
  require("stale job", zembed_job_state((zembed_job *)&of_job, &out) == ZEMBED_STATUS_INVALID);
  require("stale session", zembed_session_snapshot((zembed_session *)&of_session, &out) == ZEMBED_STATUS_INVALID);
  zembed_runtime_close(gone);
  alarm(0);
  zembed_runtime_release(runtime);
}

int main(void) {
  shared();
  printf("pass shared\n");
  released();
  printf("pass released\n");
  stale();
  printf("pass stale\n");
  return 0;
}
