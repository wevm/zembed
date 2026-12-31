// stack.c - runs each interpreter through include/zembed.h on a thread with a small stack.
//
//   cc -Iinclude tests/sdk/stack.c LIBRARY -lm -lpthread -o /tmp/stack && /tmp/stack [KIB] [NAME...]
//
// macOS gives a thread that a host starts 512 KiB of stack, and musl 128 KiB. The main thread's
// 8 MiB hide a large frame, so each case runs on a thread of KIB KiB, by default 384. A case runs in
// its own process, since an overflow ends the process. It prints the most stack it used, which it
// reads from the pattern the stack held, and fails when the result lacks the expected text.
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/wait.h>
#include <unistd.h>
#include "zembed.h"

typedef struct {
  // `start` runs the source to its end. `save` checkpoints it at a call without an answer, restores
  // the checkpoint in a second runtime and answers the call there.
  enum { START, SAVE } how;
  const char *name, *language, *source, *expected;
} Case;

// `@{N|TEXT}` in a source stands for TEXT written N times.
static const Case CASES[] = {
    {START, "js", "js", "const s = [3, 1, 2].sort().map(x => x * 2).join(); return s + JSON.stringify(/b+/.exec('abbb')) + new Date(0).toISOString()", "2,4,6"},
    {START, "ts", "js", "type A = { x: number }; const a: A = { x: 1 }; const f = <T,>(v: T): T => v; return f<number>(a.x) + 1", "\"value\":2"},
    {START, "sh", "sh", "echo b a | tr ' ' '\\n' | sort | sed 's/a/x/' | awk '{ print $1 NR }'; for i in 1 2; do echo $((i * 2)); done; nothing", "x1\\nb2\\n2\\n4\\n"},
    {START, "py", "py", "import json, re, dataclasses, collections\nprint(json.dumps({'a': re.sub('b+', 'c', 'abbb')}), sorted([3, 1, 2]))", "ac"},
    {START, "nested", "js", "await tools.fs.writeFile('/work/a', 'hi'); const a = await tools.sh.exec('cat /work/a; python3 -c \"print(1)\"'); const b = await tools.py.exec('print(2)'); return a.stdout + b.stdout", "hi1\\n2\\n"},
    {START, "python.child", "py", "import subprocess, sys\nprint(subprocess.run([sys.executable, '-c', 'print(6 * 7)'], capture_output=True, text=True).stdout)", "42"},
    {START, "js.recursion", "js", "let d = 0; const f = () => { d++; f() }; try { f() } catch (e) { return d + e.message }", "4095Maximum call stack size exceeded"},
    {START, "js.nesting", "js", "return @{20000|1**}@1", "\"value\":1"},
    {START, "js.new", "js", "try { @{20000|new }@Object } catch (e) { return e.message }", "not a constructor"},
    {START, "sh.nesting", "sh", "echo $((@{5000|(}@1@{5000|)}@)); echo a | grep -E '@{5000|(}@a@{5000|)}@'", "1\\n"},
    {START, "py.recursion", "py", "d = 0\ndef f():\n  global d\n  d += 1\n  f()\ntry: f()\nexcept RecursionError as e: print(d, e)", "maximum recursion depth exceeded"},
    {START, "py.nesting", "py", "print(@{90|(}@1@{90|)}@, len([@{90|[}@@{90|]}@]))", "1 1"},
    {START, "py.lambda", "py", "f = @{200|lambda: }@1\nprint(f()()()())", "lambda"},
    {START, "py.elif", "py", "x = 3\nif x == 0: pass\n@{5000|elif x == 1: pass\n}@else: print(1)", "1\\n"},
    {SAVE, "js.checkpoint", "js", "const a = await tools.ext.run('x'); await tools.fs.writeFile('/work/x', a); return a + 1", "ok1"},
    {SAVE, "sh.checkpoint", "sh", "x=$(hand status); echo $x > f; cat f", "ok"},
    {SAVE, "py.checkpoint", "py", "a = tools.ext.run('x')\nprint(a, 1)", "ok 1"},
};

static const uint64_t PAINT = 0xa5a5a5a5a5a5a5a5u;
static const Case *running;
static char result[4096];

static zembed_str str(const char *s) { return (zembed_str){(const uint8_t *)s, strlen(s)}; }

static void require(const char *what, int32_t status) {
  if (status == 0) return;
  printf("FAIL %s: %s returned %d\n", running->name, what, status);
  exit(1);
}

static char *text(zembed_buf buf) {
  char *out = calloc(buf.len + 1, 1);
  if (buf.len) memcpy(out, buf.ptr, buf.len);
  zembed_free(buf);
  return out;
}

static char *expand(const char *source) {
  size_t len = 0;
  char *out = malloc(1 << 20);
  while (*source) {
    if (strncmp(source, "@{", 2) != 0) { out[len++] = *source++; continue; }
    char *unit;
    unsigned long times = strtoul(source + 2, &unit, 10);
    const char *end = strstr(++unit, "}@");
    for (; times != 0; times--) { memcpy(out + len, unit, (size_t)(end - unit)); len += (size_t)(end - unit); }
    source = end + 2;
  }
  out[len] = 0;
  return out;
}

// Steps `job` until it ends or waits for its host. Each request for a tool gets "ok".
static void step(zembed_job *job) {
  for (bool more = true; more;) {
    zembed_buf buf = {0};
    require("step", zembed_job_step(job, &buf));
    char *progress = text(buf);
    more = strstr(progress, "\"progress\":\"slice\"") != NULL;
    for (const char *at = progress; (at = strstr(at, "\"token\":")) != NULL; more = true) {
      at += strlen("\"token\":");
      require("settle", zembed_job_settle(job, strtoull(at, NULL, 10), str("{\"value\":\"ok\"}")));
    }
    if (strstr(progress, "\"progress\":\"done\"")) more = false;
    free(progress);
  }
}

static char *state(zembed_job *job) {
  zembed_buf buf = {0};
  require("state", zembed_job_state(job, &buf));
  return text(buf);
}

static zembed_runtime *open(void) {
  static const char options[] =
      "{\"tools\":[{\"type\":\"javascript\",\"typescript\":true,\"lib\":[\"esnext\"],\"limits\":{}},{\"type\":\"sh\"},{\"type\":\"py\"},"
      "{\"type\":\"fs\",\"backend\":false,\"mounts\":[],\"readOnly\":[],\"github\":[],\"live\":[],\"liveBindings\":[],\"liveBytes\":[]},"
      "{\"type\":\"tool\",\"name\":\"hand\",\"actions\":[{\"name\":\"status\"}]}],"
      "\"files\":[],\"limits\":{\"fuel\":200000000},\"env\":[],\"lite\":false,\"cwd\":\"/work\",\"restore\":false}";
  zembed_host host = {.size = sizeof host};
  zembed_runtime *runtime = NULL;
  require("create", zembed_runtime_create(str(options), &host, &runtime));
  return runtime;
}

static void shut(zembed_runtime *runtime) { zembed_runtime_close(runtime); zembed_runtime_release(runtime); }

static char *start(const char *source) {
  zembed_runtime *runtime = open();
  zembed_job *job = NULL;
  switch (running->language[0]) {
  case 's': require("sh", zembed_runtime_sh(runtime, str(source), &job)); break;
  case 'p': require("py", zembed_runtime_py(runtime, str(source), str(""), &job)); break;
  default: require("exec", zembed_runtime_exec(runtime, str(source), str("{}"), &job));
  }
  step(job);
  zembed_buf buf = {0};
  require("result", zembed_job_result(job, &buf));
  zembed_job_release(job);
  shut(runtime);
  return text(buf);
}

static char *save(const char *source) {
  zembed_runtime *runtime = open();
  char options[128];
  zembed_job *job = NULL;
  zembed_buf saved = {0};
  snprintf(options, sizeof options, "{\"language\":\"%s\",\"id\":\"turn-1\"}", running->language);
  require("spawn", zembed_runtime_spawn(runtime, str(source), str(options), &job));
  step(job);
  require("checkpoint", zembed_job_checkpoint(job, &saved));
  zembed_job_release(job);
  shut(runtime);
  runtime = open();
  require("restore", zembed_runtime_restore_checkpoint(runtime, str(running->language), (zembed_str){saved.ptr, saved.len}, str(""), &job));
  zembed_free(saved);
  const char *answer = running->language[0] == 's' ? "{\"status\":0,\"stdout\":\"ok\"}" : "\"ok\"";
  for (;;) {
    step(job);
    char *now = state(job), *call = strstr(now, "\"pending\":[{");
    if (call == NULL || !strstr(now, "\"status\":\"waiting\"")) { zembed_job_release(job); shut(runtime); return now; }
    uint32_t id = (uint32_t)strtoul(strstr(call, "\"id\":") + strlen("\"id\":"), NULL, 10);
    free(now);
    require("resolve", zembed_job_resolve(job, id, str(answer), 0.0 / 0.0));
  }
}

static void *body(void *unused) {
  (void)unused;
  char *source = expand(running->source);
  char *out = running->how == SAVE ? save(source) : start(source);
  snprintf(result, sizeof result, "%s", out);
  return NULL;
}

// Runs `running` on a stack of `size` bytes above a guard that is wider than any frame.
static int run(size_t size) {
  const size_t guard = 1 << 20;
  uint8_t *map = mmap(NULL, guard + size, PROT_NONE, MAP_PRIVATE | MAP_ANON, -1, 0);
  uint64_t *stack = (uint64_t *)(void *)(map + guard);
  if (map == MAP_FAILED || mprotect(stack, size, PROT_READ | PROT_WRITE) != 0) return 3;
  for (size_t i = 0; i < size / sizeof *stack; i++) stack[i] = PAINT;
  pthread_attr_t attributes;
  pthread_t thread;
  pthread_attr_init(&attributes);
  if (pthread_attr_setstack(&attributes, stack, size) != 0) return 3;
  if (pthread_create(&thread, &attributes, body, NULL) != 0) return 3;
  pthread_join(thread, NULL);
  size_t unused = 0;
  while (unused < size / sizeof *stack && stack[unused] == PAINT) unused++;
  bool passed = strstr(result, running->expected) != NULL;
  printf("%s %s: %zu KiB\n", passed ? "ok  " : "FAIL", running->name, (size - unused * sizeof *stack + 1023) / 1024);
  if (!passed) printf("     expected %s in %.300s\n", running->expected, result);
  return !passed;
}

int main(int argc, char **argv) {
  size_t size = (argc > 1 ? strtoul(argv[1], NULL, 10) : 384) * 1024;
  int failed = 0;
  for (size_t i = 0; i < sizeof CASES / sizeof *CASES; i++) {
    bool wanted = argc < 3;
    for (int a = 2; a < argc; a++) wanted |= strcmp(CASES[i].name, argv[a]) == 0;
    if (!wanted) continue;
    running = &CASES[i];
    fflush(stdout);
    pid_t child = fork();
    if (child == 0) { alarm(120); exit(run(size)); }
    int status = 0;
    waitpid(child, &status, 0);
    if (WIFSIGNALED(status)) printf("FAIL %s: signal %d, which an overflow of its %zu KiB raises\n", running->name, WTERMSIG(status), size / 1024);
    failed += status != 0;
  }
  return failed != 0;
}
