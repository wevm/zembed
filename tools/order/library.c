// library.c - one call through include/zembed.h, whose functions `order.zig` lists for the library:
//
//   library LANGUAGE SOURCE
//
// LANGUAGE is `fs`, which ignores SOURCE and makes each binary file call, or `sh`, `js` or `py`.
#define _GNU_SOURCE
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "zembed.h"

static const char OPTIONS[] =
    "{\"tools\":[{\"type\":\"javascript\",\"typescript\":true,\"lib\":[\"esnext\"],\"limits\":{}},{\"type\":\"sh\"},{\"type\":\"py\"},"
    "{\"type\":\"fs\",\"backend\":false,\"mounts\":[],\"readOnly\":[],\"github\":[],\"live\":[],\"liveBindings\":[],\"liveBytes\":[]}],"
    "\"files\":[],\"limits\":{\"fuel\":10000000000},\"env\":[],\"lite\":false,\"cwd\":\"/work\",\"restore\":false}";

static zembed_str str(const char *s) { return (zembed_str){(const uint8_t *)s, strlen(s)}; }

static void require(const char *what, int32_t status) {
  if (status == 0) return;
  fprintf(stderr, "library: %s returned %d\n", what, status);
  exit(1);
}

static uint8_t *allocate(void *context, uint32_t len) { return len <= 64 ? context : NULL; }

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

static void drive(zembed_job *job) {
  bool more = true;
  while (more) {
    zembed_buf work = {0};
    require("step", zembed_job_step(job, &work));
    more = work.len > 0 && memmem(work.ptr, work.len, "\"slice\"", 7) != NULL;
    zembed_free(work);
  }
  zembed_buf result = {0};
  require("result", zembed_job_result(job, &result));
  fwrite(result.ptr, 1, result.len, stdout);
  zembed_free(result);
  zembed_job_release(job);
}

int main(int argc, char **argv) {
  if (argc != 3) return 2;
  zembed_host host = {.size = sizeof host};
  zembed_runtime *runtime = NULL;
  zembed_job *job = NULL;
  const zembed_str source = str(argv[2]);
  require("create", zembed_runtime_create(str(OPTIONS), &host, &runtime));
  switch (argv[1][0]) {
  case 'f': files(runtime); break;
  case 's': require("sh", zembed_runtime_sh(runtime, source, &job)); break;
  case 'p': require("py", zembed_runtime_py(runtime, source, str(""), &job)); break;
  default: require("exec", zembed_runtime_exec(runtime, source, str("{}"), &job));
  }
  if (job != NULL) drive(job);
  zembed_runtime_close(runtime);
  zembed_runtime_release(runtime);
  return 0;
}
