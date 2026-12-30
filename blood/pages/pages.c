// The system calls behind `pages.blood`. Each function keeps every byte it is lent readable and
// writable, so the caller's slices stay valid whatever the system answers. Only Linux has them,
// and every other target gets functions that do nothing.
#define _GNU_SOURCE
#include <stddef.h>
#include <stdint.h>

#if defined(__linux__)
#include <elf.h>
#include <fcntl.h>
#include <link.h>
#include <stdatomic.h>
#include <string.h>
#include <sys/auxv.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>

#define EDGE 64
#define HUGE ((uintptr_t)2 << 20)
#ifndef MADV_POPULATE_WRITE
#define MADV_POPULATE_WRITE 23
#endif

static uintptr_t page_size(void) { return (uintptr_t)sysconf(_SC_PAGESIZE); }
static uintptr_t down(uintptr_t x, uintptr_t to) { return x & ~(to - 1); }
static uintptr_t up(uintptr_t x, uintptr_t to) { return down(x + to - 1, to); }

// The start in memory of the file that holds this code, a program or a shared object, which the
// linker names.
extern const ElfW(Ehdr) __ehdr_start __attribute__((weak, visibility("hidden")));

// Finds the offset in that file of the `len` bytes at `at`, from the segments the
// program was loaded from. Returns 0 when no segment's file bytes hold them all.
static int file_offset(uintptr_t at, size_t len, off_t *out) {
    const ElfW(Ehdr) *head = &__ehdr_start;
    if (head == NULL || memcmp(head->e_ident, ELFMAG, SELFMAG) != 0) return 0;
    const uintptr_t start = (uintptr_t)head;
    const ElfW(Phdr) *segments = (const ElfW(Phdr) *)(start + head->e_phoff);
    uintptr_t base = 0;
    int found = 0;
    for (int i = 0; i < head->e_phnum; i++) {
        if (segments[i].p_type != PT_LOAD || segments[i].p_offset != 0) continue;
        base = start - segments[i].p_vaddr;
        found = 1;
        break;
    }
    if (!found) return 0;
    for (int i = 0; i < head->e_phnum; i++) {
        const ElfW(Phdr) *s = &segments[i];
        if (s->p_type != PT_LOAD) continue;
        const uintptr_t from = base + s->p_vaddr;
        if (at < from || at - from > s->p_filesz || len > s->p_filesz - (at - from)) continue;
        *out = (off_t)(s->p_offset + (at - from));
        return 1;
    }
    return 0;
}

// Whether this code belongs to the program itself, not to a shared object it loaded.
static int in_program(void) {
    const ElfW(Ehdr) *head = &__ehdr_start;
    return getauxval(AT_PHDR) == (uintptr_t)head + head->e_phoff;
}

// The file of a shared object: the path it was loaded from, and what `fstat` answers for it as
// long as nobody writes it or puts another file there. `UNKNOWN` moves once, to `BUSY` and then to
// `KNOWN` or `ABSENT`, and `BUSY` lets one thread write the rest.
enum { UNKNOWN, BUSY, KNOWN, ABSENT };
static atomic_int object_state;
static char object_path[1024];
static struct stat object_stat;

static int same_file(const struct stat *a, const struct stat *b) {
    return a->st_dev == b->st_dev && a->st_ino == b->st_ino && a->st_size == b->st_size &&
           a->st_mtim.tv_sec == b->st_mtim.tv_sec && a->st_mtim.tv_nsec == b->st_mtim.tv_nsec &&
           a->st_ctim.tv_sec == b->st_ctim.tv_sec && a->st_ctim.tv_nsec == b->st_ctim.tv_nsec;
}

// Stores the path of the object whose program headers start at `headers`.
static int keep_path(struct dl_phdr_info *info, size_t size, void *headers) {
    (void)size;
    if (info->dlpi_phdr != headers || info->dlpi_name == NULL) return 0;
    const size_t len = strlen(info->dlpi_name);
    if (len == 0 || len >= sizeof object_path) return 0;
    memcpy(object_path, info->dlpi_name, len + 1);
    return 1;
}

// Whether the `size` bytes at `offset` of `fd` are those at `want`. A file that is too short has
// no page to read there, so the caller checks its size first.
static int holds(int fd, off_t offset, const unsigned char *want, size_t size) {
    void *got = mmap(NULL, size, PROT_READ, MAP_PRIVATE, fd, offset);
    if (got == MAP_FAILED) return 0;
    const int same = memcmp(got, want, size) == 0;
    munmap(got, size);
    return same;
}

// Opens the shared object's file, or returns -1. The first call compares the image in it with the
// one in memory, and each later call proves that the file is still that one.
static int open_object(off_t offset, const unsigned char *want, size_t size) {
    int state = atomic_load_explicit(&object_state, memory_order_acquire);
    if (state == UNKNOWN && atomic_compare_exchange_strong(&object_state, &state, BUSY)) {
        int fd = -1;
        if (dl_iterate_phdr(keep_path, (void *)((uintptr_t)&__ehdr_start + __ehdr_start.e_phoff))) {
            fd = open(object_path, O_RDONLY | O_CLOEXEC);
        }
        if (fd >= 0 && (fstat(fd, &object_stat) != 0 || object_stat.st_size < offset ||
                        (size_t)(object_stat.st_size - offset) < size || !holds(fd, offset, want, size))) {
            close(fd);
            fd = -1;
        }
        atomic_store_explicit(&object_state, fd >= 0 ? KNOWN : ABSENT, memory_order_release);
        return fd;
    }
    if (state != KNOWN) return -1;
    const int fd = open(object_path, O_RDONLY | O_CLOEXEC);
    struct stat now;
    if (fd >= 0 && (fstat(fd, &now) != 0 || !same_file(&now, &object_stat))) {
        close(fd);
        return -1;
    }
    return fd;
}

int zembed_pages_map(unsigned char *memory, size_t memory_len, const unsigned char *image, size_t len) {
    const uintptr_t page = page_size();
    const uintptr_t to = (uintptr_t)memory;
    const uintptr_t from = (uintptr_t)image;
    if (len > memory_len || to % page != from % page) return 0;
    const size_t head = up(to, page) - to;
    if (len < head + page) return 0;
    const size_t size = down(len - head, page);
    off_t offset;
    if (!file_offset(from + head, size, &offset) || (uintptr_t)offset % page != 0) return 0;
    unsigned char *at = memory + head;
    const unsigned char *want = image + head;
    const int fd = in_program() ? open("/proc/self/exe", O_RDONLY | O_CLOEXEC) : open_object(offset, want, size);
    if (fd < 0) return 0;
    void *got = mmap(at, size, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_FIXED, fd, offset);
    close(fd);
    // An install can put another file at the program's path, and only the inode it runs from has
    // the image. Both ends of the mapping therefore prove it.
    if (got == at && memcmp(at, want, EDGE) == 0 && memcmp(at + size - EDGE, want + size - EDGE, EDGE) == 0) {
        memcpy(memory, image, head);
        memcpy(at + size, want + size, len - head - size);
        return 1;
    }
    // A failed or wrong fixed mapping leaves the range unknown, so it becomes zeroed memory again.
    if (mmap(at, size, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_FIXED | MAP_ANONYMOUS, -1, 0) != at) return -1;
    return 0;
}

void zembed_pages_commit(unsigned char *bytes, size_t len) {
    if (len == 0) return;
    const uintptr_t page = page_size();
    const uintptr_t start = down((uintptr_t)bytes, page);
    const uintptr_t end = up((uintptr_t)bytes + len, page);
#if defined(__x86_64__)
    // Ask for a huge page only when the range covers the whole page. Otherwise the first write
    // can make nearly two extra MiB resident at the heap's top.
    const uintptr_t lo = up(start, HUGE);
    const uintptr_t hi = down(end, HUGE);
    if (hi > lo) madvise((void *)lo, hi - lo, MADV_HUGEPAGE);
#endif
    // Linux before 5.14 refuses the advice, and the pages then fault in as touched.
    madvise((void *)start, end - start, MADV_POPULATE_WRITE);
}

int zembed_pages_release(unsigned char *bytes, size_t len) {
    const uintptr_t page = page_size();
    const uintptr_t start = up((uintptr_t)bytes, page);
    const uintptr_t end = down((uintptr_t)bytes + len, page);
    // A failure only keeps the pages resident.
    if (end > start) madvise((void *)start, end - start, MADV_DONTNEED);
    return 1;
}

int zembed_pages_serves(void) { return 1; }

#else

int zembed_pages_map(unsigned char *memory, size_t memory_len, const unsigned char *image, size_t len) {
    (void)memory, (void)memory_len, (void)image, (void)len;
    return 0;
}
void zembed_pages_commit(unsigned char *bytes, size_t len) { (void)bytes, (void)len; }
int zembed_pages_release(unsigned char *bytes, size_t len) {
    (void)bytes, (void)len;
    return 0;
}
int zembed_pages_serves(void) { return 0; }

#endif
