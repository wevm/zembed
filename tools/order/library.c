// library.c - calls through include/zembed.h, whose functions `order.zig` lists for the library:
//
//   library KIND SOURCE [TIMES]
//
// KIND is `sh`, `js` or `py`, which run SOURCE, or `save-sh`, `save-js` or `save-py`, which save the run at
// its first call of a tool and end it in a second runtime. `session` runs SOURCE as two turns with a
// snapshot between them, and `store` runs it in a stored runtime, which it then opens again. `fs` ignores
// SOURCE and makes each binary file call and a scope, many times, since a profiler misses a short call. TIMES
// repeats it all for the same reason.
#define _GNU_SOURCE
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "zembed.h"

#define OPTIONS(restore, id) \
  "{\"tools\":[{\"type\":\"javascript\",\"typescript\":true,\"lib\":[\"esnext\"],\"limits\":{}},{\"type\":\"sh\"},{\"type\":\"py\"}," \
  "{\"type\":\"fs\",\"backend\":false,\"mounts\":[],\"readOnly\":[],\"github\":[],\"live\":[],\"liveBindings\":[],\"liveBytes\":[]}," \
  "{\"type\":\"tool\",\"name\":\"hand\",\"actions\":[{\"name\":\"status\"}]}]," \
  "\"files\":[],\"limits\":{\"fuel\":10000000000},\"env\":[],\"lite\":false,\"cwd\":\"/work\",\"restore\":" restore id "}"

static zembed_str str(const char *s) { return (zembed_str){(const uint8_t *)s, strlen(s)}; }
static zembed_str view(zembed_buf buf) { return (zembed_str){buf.ptr, buf.len}; }

static void require(const char *what, int32_t status) {
  if (status == 0) return;
  fprintf(stderr, "library: %s returned %d\n", what, status);
  exit(1);
}

static uint8_t *allocate(void *context, uint32_t len) { return len <= 64 ? context : NULL; }

static zembed_runtime *create(void) {
  const zembed_host host = {.size = sizeof host};
  zembed_runtime *runtime = NULL;
  require("create", zembed_runtime_create(str(OPTIONS("false", "")), &host, &runtime));
  return runtime;
}

static void shut(zembed_runtime *runtime) {
  zembed_runtime_close(runtime);
  zembed_runtime_release(runtime);
}

static void files(zembed_runtime *runtime) {
  uint8_t bytes[64];
  const zembed_reserve reserve = {bytes, allocate};
  zembed_commit commit;
  zembed_stat stat;
  zembed_str out;
  require("write", zembed_runtime_fs_write(runtime, 0, str("/work/a"), str("text"), &commit));
  require("append", zembed_runtime_fs_write(runtime, 3, str("/work/a"), str("more"), &commit));
  require("read", zembed_runtime_fs_read(runtime, str("/work/a"), 0, 8, &reserve, &out));
  require("stat", zembed_runtime_fs_stat(runtime, str("/work/a"), 1, &stat));
  require("readdir", zembed_runtime_fs_readdir(runtime, str("/work"), &reserve, &out));
}

static void calls(zembed_runtime *runtime) {
  for (int call = 0; call < 1000; call++) {
    zembed_commit commit;
    zembed_runtime *scope = NULL;
    zembed_buf buf = {0};
    files(runtime);
    require("replace", zembed_runtime_fs_write(runtime, 2, str("/work/a"), str("more"), &commit));
    require("scope", zembed_runtime_scope(runtime, str("{}"), &scope));
    require("capabilities", zembed_runtime_capabilities(scope, &buf));
    zembed_free(buf);
    zembed_runtime_release(scope);
  }
}

static char *text(zembed_buf buf) {
  char *out = calloc(buf.len + 1, 1);
  if (buf.len) memcpy(out, buf.ptr, buf.len);
  zembed_free(buf);
  return out;
}

// Steps `job` until it ends or waits for its host. Each request of a run for a tool gets "ok".
static void drive(zembed_job *job) {
  for (bool more = true; more;) {
    zembed_buf buf = {0};
    require("step", zembed_job_step(job, &buf));
    char *work = text(buf);
    more = strstr(work, "\"slice\"") != NULL;
    for (const char *at = work; (at = strstr(at, "\"token\":")) != NULL; more = true) {
      at += strlen("\"token\":");
      require("settle", zembed_job_settle(job, strtoull(at, NULL, 10), str("{\"value\":\"ok\"}")));
    }
    if (strstr(work, "\"progress\":\"done\"")) more = false;
    free(work);
  }
}

static void finish(zembed_job *job) {
  drive(job);
  zembed_buf result = {0};
  require("result", zembed_job_result(job, &result));
  fwrite(result.ptr, 1, result.len, stdout);
  zembed_free(result);
  zembed_job_release(job);
}

// Ends a saved run, whose calls of a tool wait for an answer, in a runtime that did not start it.
static void save(const char *language, const char *source) {
  zembed_runtime *runtime = create();
  zembed_job *job = NULL;
  zembed_buf saved = {0};
  char options[64];
  snprintf(options, sizeof options, "{\"language\":\"%s\",\"id\":\"turn-1\"}", language);
  require("spawn", zembed_runtime_spawn(runtime, str(source), str(options), &job));
  drive(job);
  require("checkpoint", zembed_job_checkpoint(job, &saved));
  zembed_job_release(job);
  shut(runtime);
  runtime = create();
  require("restore", zembed_runtime_restore_checkpoint(runtime, str(language), view(saved), str(""), &job));
  zembed_free(saved);
  for (;;) {
    zembed_buf buf = {0};
    drive(job);
    require("state", zembed_job_state(job, &buf));
    char *now = text(buf), *call = strstr(now, "\"pending\":[{");
    if (call == NULL || !strstr(now, "\"status\":\"waiting\"")) { fputs(now, stdout); free(now); break; }
    const uint32_t id = (uint32_t)strtoul(strstr(call, "\"id\":") + strlen("\"id\":"), NULL, 10);
    free(now);
    require("resolve", zembed_job_resolve(job, id, str(language[0] == 's' ? "{\"status\":0,\"stdout\":\"ok\"}" : "\"ok\""), 0.0 / 0.0));
  }
  zembed_job_release(job);
  shut(runtime);
}

static void turns(const char *source) {
  zembed_runtime *runtime = create();
  zembed_session *session = NULL;
  zembed_job *job = NULL;
  zembed_buf saved = {0};
  require("session", zembed_session_create(runtime, str("{}"), &session));
  require("turn", zembed_session_exec(session, str(source), str("{}"), &job));
  finish(job);
  require("snapshot", zembed_session_snapshot(session, &saved));
  require("close", zembed_session_close(session));
  zembed_session_release(session);
  require("restore", zembed_session_restore(runtime, view(saved), str("{}"), &session));
  zembed_free(saved);
  require("turn", zembed_session_exec(session, str(source), str("{}"), &job));
  finish(job);
  zembed_session_release(session);
  shut(runtime);
}

static void stored(const char *source) {
  const zembed_host host = {.size = sizeof host};
  zembed_store *store = NULL;
  require("store", zembed_store_memory(&store));
  for (int opened = 0; opened < 2; opened++) {
    zembed_runtime *runtime = NULL;
    zembed_job *job = NULL;
    const char *options = opened ? OPTIONS("true", ",\"id\":\"a\"") : OPTIONS("false", ",\"id\":\"a\"");
    require("open", zembed_runtime_open(str(options), &host, store, &runtime));
    files(runtime);
    require("exec", zembed_runtime_exec(runtime, str(source), str("{}"), &job));
    finish(job);
    shut(runtime);
  }
  zembed_store_release(store);
}

static void run(const char *language, const char *source) {
  zembed_runtime *runtime = create();
  zembed_job *job = NULL;
  switch (language[0]) {
  case 'f': calls(runtime); break;
  case 's': require("sh", zembed_runtime_sh(runtime, str(source), &job)); break;
  case 'p': require("py", zembed_runtime_py(runtime, str(source), str(""), &job)); break;
  default: require("exec", zembed_runtime_exec(runtime, str(source), str("{}"), &job));
  }
  if (job != NULL) finish(job);
  shut(runtime);
}

int main(int argc, char **argv) {
  if (argc != 3 && argc != 4) return 2;
  const char *kind = argv[1], *source = argv[2];
  for (long left = argc == 4 ? strtol(argv[3], NULL, 10) : 1; left > 0; left--) {
    if (strncmp(kind, "save-", 5) == 0) save(kind + 5, source);
    else if (strcmp(kind, "session") == 0) turns(source);
    else if (strcmp(kind, "store") == 0) stored(source);
    else run(kind, source);
  }
  return 0;
}
