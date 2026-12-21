/* The C runtime's contract with the Python core.
 *
 * C extensions and the runtime under them reach the host only through these hooks, which the
 * bridge implements in Zig. The runtime never calls the host's libc, clock, entropy or
 * allocator. Error results are negated values of the codes in the runtime's <errno.h>.
 */
#ifndef ZEMBED_RT_H
#define ZEMBED_RT_H

#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

/* Returns size bytes aligned to align, or NULL when the C heap is full. */
void *zembed_rt_alloc(size_t size, size_t align);
/* Resizes a block from zembed_rt_alloc, or returns NULL and leaves it intact. */
void *zembed_rt_realloc(void *p, size_t size);
void zembed_rt_free(void *p);
/* Opens a path with O_ flags from <fcntl.h>, and returns an fd or -errno. */
int zembed_rt_open(const char *path, int flags, int mode);
/* Reads from fd, where fd 0 is the guest's stdin. Returns the count, 0 at the end, or -errno. */
long zembed_rt_read(int fd, void *buf, unsigned long n);
/* Writes to fd, where fds 1 and 2 are the guest's stdout and stderr. */
long zembed_rt_write(int fd, const void *buf, unsigned long n);
/* Moves fd's offset with SEEK_ whence, and returns the new offset or -errno. */
long long zembed_rt_seek(int fd, long long offset, int whence);
int zembed_rt_close(int fd);
/* Returns nanoseconds of clock 0 (realtime, since the epoch) or 1 (monotonic). */
long long zembed_rt_time_ns(int clock);
/* Stops the running C code and raises SystemError in the guest with message. */
_Noreturn void zembed_rt_abort(const char *message);

/* Returns the parameter count of a function whose address an extension took, or -1. Wasm
 * traps on a call through a pointer of the wrong type, so the bridge calls a callback cast to
 * another signature with the count this returns. Native targets return -1. */
int zembed_rt_arity(void (*fn)(void));

/* One extension module linked into the core: its dotted name and its PyInit function. */
struct zembed_rt_extension {
    const char *name;
    struct _object *(*init)(void); /* PyObject *PyInit_<name>(void) */
};

/* The extensions a build links, ending in an entry whose name is NULL. */
extern const struct zembed_rt_extension zembed_rt_extensions[];

#ifdef __cplusplus
}
#endif

#endif
