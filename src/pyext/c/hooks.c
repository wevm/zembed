/* The C runtime's host hooks (`src/python/capi/rt/zembed_rt.h`) beyond its allocator, from
 * src/python/capi/hooks.zig: file descriptors on the machine's volume, the clock, and the abort that
 * raises `SystemError` in the guest. The runtime reaches the host only through these, so C sees the same
 * volume, grants, standard streams and clock as the guest's Python code.
 *
 * Descriptors 0 to 2 are the guest's stdin, stdout and stderr. A descriptor from 3 on names a path on
 * the volume, an offset and the flags it opened with. Each read and write goes to the host at once,
 * unbuffered. An `ask_` function returns 0 or an errno value. */

/* The first descriptor a C open returns. */
#define FIRST_FD 3
/* The longest path an open accepts, after the working directory joins it. */
#define MAX_PATH_LEN 1024

/* The errno values of the runtime's <errno.h> that these hooks return, which are Linux's. */
enum { E_BADF = 9, E_NOENT = 2, E_NOMEM = 12, E_ACCES = 13, E_EXIST = 17, E_ISDIR = 21, E_INVAL = 22, E_MFILE = 24, E_SPIPE = 29,
    E_NAMETOOLONG = 36 };

/* The O_ flags of the runtime's <fcntl.h>. */
enum { O_ACCESS = 3, O_READ = 0, O_WRITE = 1, O_CREATE = 0x40, O_EXCLUSIVE = 0x80, O_TRUNCATE = 0x200, O_ATEND = 0x400 };

/* The open file behind `fd`, or NULL when `fd` names none. */
static Open *lookup(Bridge *b, int fd) {
    if (fd < FIRST_FD || fd >= FIRST_FD + MAX_OPEN) return NULL;
    Open *f = &b->files[fd - FIRST_FD];
    return f->path == NULL ? NULL : f;
}

/* Join `path` to the machine's working directory into `out`, and return its length, or 0 when it is too
 * long. */
static u32 absolute(Bridge *b, const char *path, u8 out[MAX_PATH_LEN]) {
    size_t n = strlen(path);
    u32 at = 0;
    if (path[0] != '/') {
        at = px_cwd(VM(b), out, MAX_PATH_LEN);
        while (at > 0 && out[at - 1] == '/') at -= 1;
        if (at == MAX_PATH_LEN) return 0;
        out[at++] = '/';
    }
    if (n > MAX_PATH_LEN - at) return 0;
    memcpy(out + at, path, n);
    return at + (u32)n;
}

/* Asks the host for `op` on the file `path`. A machine without files denies it. */
static int ask_file(Bridge *b, u32 op, const u8 *path, u32 len, u64 from, u64 size) {
    if (!px_ask(VM(b), op, path, len, from, size)) return E_ACCES;
    b->host();
    return px_reply(VM(b));
}

/* The size of the file `path`, and whether it is a directory. */
static int ask_stat(Bridge *b, const u8 *path, u32 len, u32 *directory, u64 *size) {
    int err = ask_file(b, ASK_STAT, path, len, 0, 0);
    if (err == 0) *size = (u64)px_reply_value(VM(b), directory);
    return err;
}

/* Writes `data` at the offset of `f`, through a whole file for a host without ranges. */
static int ask_write(Bridge *b, const Open *f, const u8 *data, size_t size) {
    int err = px_writes_at(VM(b)) ? 0 : ask_file(b, ASK_READ, f->path, f->path_len, 0, UINT32_MAX);
    if (err != 0) return err;
    if (!px_ask_write(VM(b), f->path, f->path_len, f->offset, data, size)) return E_NOMEM;
    b->host();
    return px_reply(VM(b));
}

/* Checks `path` against the flags and creates or empties its file. */
static int open_path(Bridge *b, const u8 *path, u32 len, u32 flags) {
    u32 directory = 0;
    u64 size = 0;
    int err = ask_stat(b, path, len, &directory, &size);
    if (err != 0 && err != E_NOENT) return err;
    bool found = err == 0, writes = (flags & O_ACCESS) != O_READ;
    if (found && (flags & O_CREATE) != 0 && (flags & O_EXCLUSIVE) != 0) return E_EXIST;
    if (found && directory && writes) return E_ISDIR;
    if (!found && (flags & O_CREATE) == 0) return E_NOENT;
    return !found || (writes && (flags & O_TRUNCATE) != 0) ? ask_file(b, ASK_CREATE, path, len, 0, 0) : 0;
}

int zembed_rt_open(const char *path, int flags, int mode) {
    (void)mode;
    Bridge *b = get();
    u8 text[MAX_PATH_LEN];
    u32 len = absolute(b, path, text), at = 0;
    if (len == 0) return -E_NAMETOOLONG;
    while (at < MAX_OPEN && b->files[at].path != NULL) at += 1;
    if (at == MAX_OPEN) return -E_MFILE;
    int err = open_path(b, text, len, (u32)flags);
    if (err != 0) return -err;
    u8 *copy = heap_alloc(&b->heap, len);
    if (copy == NULL) return -E_NOMEM;
    memcpy(copy, text, len);
    b->files[at] = (Open){.path = copy, .path_len = len, .flags = (u32)flags};
    return FIRST_FD + (int)at;
}

static u32 count_of(unsigned long n) { return n < UINT32_MAX ? (u32)n : UINT32_MAX; }

long zembed_rt_read(int fd, void *out, unsigned long n) {
    Bridge *b = get();
    u32 count = count_of(n);
    if (fd == 0) return px_stdin(VM(b), out, count);
    Open *f = lookup(b, fd);
    if (f == NULL || (f->flags & O_ACCESS) == O_WRITE) return -E_BADF;
    int err = ask_file(b, ASK_READ, f->path, f->path_len, f->offset, count);
    if (err != 0) return -err;
    count = px_reply_bytes(VM(b), f->offset, out, count);
    f->offset += count;
    return count;
}

long zembed_rt_write(int fd, const void *data, unsigned long n) {
    Bridge *b = get();
    u32 count = count_of(n), directory;
    if (fd == 1 || fd == 2) return px_write(VM(b), (u32)fd, data, count) == 0 ? (long)count : -E_NOMEM;
    Open *f = lookup(b, fd);
    if (f == NULL || (f->flags & O_ACCESS) == O_READ) return -E_BADF;
    int err = (f->flags & O_ATEND) != 0 ? ask_stat(b, f->path, f->path_len, &directory, &f->offset) : 0;
    if (err == 0) err = ask_write(b, f, data, count);
    if (err != 0) return -err;
    f->offset += count;
    return count;
}

long long zembed_rt_seek(int fd, long long offset, int whence) {
    Bridge *b = get();
    if (fd >= 0 && fd < FIRST_FD) return -E_SPIPE;
    Open *f = lookup(b, fd);
    if (f == NULL) return -E_BADF;
    u64 base = 0;
    u32 directory;
    if (whence < 0 || whence > 2) return -E_INVAL;
    if (whence == 1) base = f->offset;
    if (whence == 2) {
        int err = ask_stat(b, f->path, f->path_len, &directory, &base);
        if (err != 0) return -err;
    }
    long long target;
    if (__builtin_add_overflow((long long)base, offset, &target) || target < 0) return -E_INVAL;
    f->offset = (u64)target;
    return target;
}

int zembed_rt_close(int fd) {
    Bridge *b = get();
    if (fd >= 0 && fd < FIRST_FD) return 0;
    Open *f = lookup(b, fd);
    if (f == NULL) return -E_BADF;
    heap_free(&b->heap, f->path);
    *f = (Open){0};
    return 0;
}

/* Without a host the clocks read as the guest's `time` reads them. */
long long zembed_rt_time_ns(int clock) {
    Bridge *b = get();
    u32 unused = 0;
    if (!px_ask(VM(b), ASK_CLOCK, NULL, 0, clock != 0, 0)) return clock == 0 ? 0 : px_ticks(VM(b));
    b->host();
    return px_reply_value(VM(b), &unused);
}

/* Unwinds C to the innermost guard of `src/python/capi/c/guard.c`. */
_Noreturn void zembed_guard_unwind(void *env);

/* Stop the running C code: keep its message and unwind to the guard the bridge took before the C call,
 * which then raises `SystemError`. C past the guard never resumes. */
_Noreturn void zembed_rt_abort(const char *message) {
    Bridge *b = get();
    size_t n = strlen(message);
    b->abort_len = n < MAX_MESSAGE ? (u32)n : MAX_MESSAGE;
    memcpy(b->abort_message, message, b->abort_len);
    if (b->guard == NULL) panic("%s", message);
    zembed_guard_unwind(b->guard);
}
