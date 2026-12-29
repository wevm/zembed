// The system calls behind `pages.blood`. Each function keeps every byte it is lent readable and
// writable, so the caller's slices stay valid whatever the system answers. Only Linux has them,
// and every other target gets functions that do nothing.
#include <stddef.h>
#include <stdint.h>

#if defined(__linux__)
#include <elf.h>
#include <fcntl.h>
#include <link.h>
#include <string.h>
#include <sys/mman.h>
#include <unistd.h>

#define EDGE 64
#define HUGE ((uintptr_t)2 << 20)
#ifndef MADV_POPULATE_WRITE
#define MADV_POPULATE_WRITE 23
#endif

static uintptr_t page_size(void) { return (uintptr_t)sysconf(_SC_PAGESIZE); }
static uintptr_t down(uintptr_t x, uintptr_t to) { return x & ~(to - 1); }
static uintptr_t up(uintptr_t x, uintptr_t to) { return down(x + to - 1, to); }

// The start of the program's own file in memory, which the linker names.
extern const ElfW(Ehdr) __ehdr_start __attribute__((weak, visibility("hidden")));

// Finds the offset in the program's file of the `len` bytes at `at`, from the segments the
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
    const int fd = open("/proc/self/exe", O_RDONLY | O_CLOEXEC);
    if (fd < 0) return 0;
    unsigned char *at = memory + head;
    const unsigned char *want = image + head;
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
