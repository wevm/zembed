/* The C heap, from src/python/capi/cheap.zig: a bounded allocator over the machine's second buffer,
 * which never moves a block. Every C-side object, every `malloc` of the C runtime and every bridge
 * table lives here.
 *
 * Each block starts with a 16-byte `Header`, so a payload is 16-byte aligned and the bridge reads an
 * object's handle and kind just before its `PyObject`. Free blocks sit in segregated lists: one exact
 * class per 16 bytes up to 1 KiB, then four classes per power of two. A free coalesces with both
 * neighbours through the size fields, and a block that ends at `top` returns to the untouched tail,
 * so the heap touches only bytes C used. Exhaustion returns NULL and never writes past the buffer
 * (law X7).
 *
 * In checking mode each block in use ends in a red zone: a fill pattern after the payload and the
 * payload's requested size in the last four bytes. A free block holds another pattern after its
 * links. `free`, `realloc`, `take` and `verify` check both and panic with the block's offset. A freed
 * block first waits in a quarantine of the last `QUARANTINE_LEN` frees, at most a 16th of the buffer,
 * filled except for an object's type, so a stale write names the type it hit. */

/* The bytes a red zone adds to a block: the requested size and at least 12 bytes of fill. */
#define RED (checked ? 16u : 0u)
/* The fill after a payload in use. */
#define RED_BYTE 0xfd
/* The fill of a free block after its links. It stays below 0x80, so a stale `Py_DECREF` reads a
 * positive count and writes it, where a negative one reads as immortal. */
#define DEAD_BYTE 0x6b
/* The `pad` of a block in quarantine. */
#define HELD 0x5a
/* The smallest block: a header and room for the two free-list links. */
#define MIN_BLOCK 32u

_Noreturn static void panic(const char *format, ...) {
    char text[512];
    va_list args;
    va_start(args, format);
    int n = vsnprintf(text, sizeof text, format, args);
    va_end(args);
    px_panic(text, n < 0 ? 0 : (size_t)n < sizeof text ? (size_t)n : sizeof text - 1);
}

static void heap_init(Heap *h, u8 *buffer, size_t len) {
    assert(len <= UINT32_MAX);
    assert(len % 16 == 0);
    assert((uintptr_t)buffer % 16 == 0);
    memset(h, 0, sizeof *h);
    h->bytes = buffer;
    h->len = len;
    h->top = 16;
}

static bool contains(const Heap *h, const void *p) {
    uintptr_t a = (uintptr_t)p, base = (uintptr_t)h->bytes;
    return a >= base + 32 && a < base + h->top;
}

/* The header before the payload `p`, which `contains` accepts. */
static Header *header(const Heap *h, const void *p) {
    assert(contains(h, p));
    uintptr_t a = (uintptr_t)p - 16;
    assert(a % 16 == 0);
    return (Header *)a;
}

static Header *at(const Heap *h, u32 off) {
    assert(off >= 16);
    assert(off < h->top);
    return (Header *)&h->bytes[off];
}

static u32 offset_of(const Heap *h, const Header *hd) {
    u32 off = (u32)((uintptr_t)hd - (uintptr_t)h->bytes);
    assert(off % 16 == 0);
    return off;
}

static u32 *links(const Heap *h, u32 off) { return (u32 *)&h->bytes[off + 16]; }

static u32 bin_of(u32 size) {
    assert(size >= MIN_BLOCK);
    if (size <= 1024) return size / 16 - 1;
    u32 log = 31 - (u32)__builtin_clz(size);
    u32 mantissa = (size >> (log - 2)) & 3;
    u32 bin = EXACT_BINS + (log - 10) * 4 + mantissa;
    assert(bin < BIN_COUNT);
    return bin;
}

static void push(Heap *h, u32 off) {
    Header *hd = at(h, off);
    assert(hd->used == 0);
    u32 bin = bin_of(hd->size), head = h->bins[bin];
    links(h, off)[0] = head;
    links(h, off)[1] = 0;
    if (head != 0) links(h, head)[1] = off;
    h->bins[bin] = off;
    h->nonempty[bin / 64] |= 1ull << (bin % 64);
}

static void unlink_block(Heap *h, u32 off) {
    Header *hd = at(h, off);
    assert(hd->used == 0);
    u32 bin = bin_of(hd->size), next = links(h, off)[0], prev = links(h, off)[1];
    if (prev != 0) links(h, prev)[0] = next; else h->bins[bin] = next;
    if (next != 0) links(h, next)[1] = prev;
    if (h->bins[bin] == 0) h->nonempty[bin / 64] &= ~(1ull << (bin % 64));
}

/* The payload bytes the block at `off` holds: its requested size in checking mode. */
static u32 limit(const Heap *h, u32 off) {
    u32 size = at(h, off)->size, n;
    if (!checked) return size - 16;
    memcpy(&n, h->bytes + off + size - 4, 4);
    return n;
}

static bool filled(const Heap *h, u32 from, u32 to, u8 byte) {
    for (u32 i = from; i < to; i++) if (h->bytes[i] != byte) return false;
    return true;
}

/* Fill the red zone of the block at `off` after a payload of `n` bytes. */
static void seal(Heap *h, u32 off, u32 n) {
    u32 end = off + at(h, off)->size;
    assert(n + 16 + RED <= at(h, off)->size);
    memset(h->bytes + off + 16 + n, RED_BYTE, end - 4 - (off + 16 + n));
    memcpy(h->bytes + end - 4, &n, 4);
}

/* Whether the red zone of the block in use at `off` holds its fill. */
static bool sealed(const Heap *h, u32 off) {
    u32 size = at(h, off)->size, n = limit(h, off);
    if (n > size - 16 - RED) return false;
    return filled(h, off + 16 + n, off + size - 4, RED_BYTE);
}

/* Whether the free block at `off` holds its fill after its links. */
static bool dead(const Heap *h, u32 off) {
    assert(at(h, off)->used == 0);
    u32 size = at(h, off)->size;
    if (size < MIN_BLOCK || size % 16 != 0 || size > h->top - off) return false;
    return filled(h, off + 24, off + size, DEAD_BYTE);
}

static bool is_object(u8 kind) { return kind != RAW && kind != ALIGNED; }

/* Whether the block in quarantine at `off` still holds its fill. */
static bool still(const Heap *h, u32 off) {
    const Header *hd = at(h, off);
    assert(hd->pad == HELD);
    if (hd->size < MIN_BLOCK || hd->size % 16 != 0 || hd->size > h->top - off) return false;
    u32 keep = is_object(hd->kind) ? 16 : 0;
    return filled(h, off + 16, off + 16 + keep / 2, DEAD_BYTE) && filled(h, off + 16 + keep, off + hd->size, DEAD_BYTE);
}

/* The `tp_name` of the type an object in quarantine kept. */
static const char *block_type(const Heap *h, u32 off) {
    const Type *ty;
    memcpy(&ty, h->bytes + off + 16 + sizeof(Py_ssize_t), sizeof ty);
    if (ty == NULL || (uintptr_t)ty % sizeof(void *) != 0 || (u64)(uintptr_t)ty >> 47 != 0) return "?";
    return ty->tp_name ? ty->tp_name : "?";
}

/* The block whose end is `off`, found by a walk from the first block, or 16. */
static u32 block_before(const Heap *h, u32 off) {
    u32 from = 16;
    for (u32 steps = 0; from < off && steps < 1u << 24; steps++) {
        u32 size = at(h, from)->size;
        if (size < MIN_BLOCK || from + size >= off) return from;
        from += size;
    }
    return 16;
}

/* Stop on a broken red zone or free fill: C wrote past a block or into a freed one. The report names
 * the first changed byte and, for an object in quarantine, its type. */
_Noreturn static void fault(const Heap *h, u32 off, const char *what) {
    const Header *hd = at(h, off);
    u32 size = hd->size > MIN_BLOCK ? hd->size : MIN_BLOCK;
    u32 end = size < h->top - off ? off + size : h->top;
    /* A payload in use, a free block's links and a held object's type word hold no fill. */
    u32 from = 16, to = 24;
    if (hd->pad == HELD) {
        from = is_object(hd->kind) ? 24 : 16;
        to = is_object(hd->kind) ? 32 : 16;
    } else if (hd->used == 1) {
        u32 n = limit(h, off), most = hd->size > 16 ? hd->size - 16 : 0;
        to = 16 + (n < most ? n : most);
    }
    u32 first = off + 16;
    while (first < end) {
        bool skipped = first >= off + from && first < off + to;
        if (!skipped && h->bytes[first] != RED_BYTE && h->bytes[first] != DEAD_BYTE) break;
        first++;
    }
    u64 word = 0;
    if (first + 8 <= h->top) memcpy(&word, h->bytes + first, 8);
    static const char *const kinds[] = {"raw", "mirror", "value", "pending", "instance", "ctype", "aligned"};
    const char *name = hd->pad == HELD && is_object(hd->kind) ? block_type(h, off) : "?";
    u32 before = block_before(h, off);
    const Header *bh = at(h, before);
    const char *bname = bh->used == 1 && is_object(bh->kind) ? block_type(h, before) : "?";
    panic("C heap: %s at offset %u (%u bytes, kind %s, handle %u, type %s): byte %u holds %llx. The block "
          "before at %u: %u bytes, used %u, payload %u, type %s",
          what, off, hd->size, hd->kind <= ALIGNED ? kinds[hd->kind] : "?", hd->handle, name,
          first > off + 16 ? first - (off + 16) : 0, (unsigned long long)word, before, bh->size, bh->used,
          limit(h, before), bname);
}

static u32 take_free(Heap *h, u32 size) {
    u32 bin = bin_of(size);
    if (bin >= EXACT_BINS) {
        u32 off = h->bins[bin];
        for (u32 steps = 0; off != 0 && steps < 64; steps++) {
            if (at(h, off)->size >= size) {
                unlink_block(h, off);
                return off;
            }
            off = links(h, off)[0];
        }
    } else if (h->bins[bin] != 0) {
        u32 off = h->bins[bin];
        unlink_block(h, off);
        return off;
    }
    bin += 1;
    while (bin < BIN_COUNT) {
        u64 word = h->nonempty[bin / 64] >> (bin % 64);
        if (word == 0) {
            bin = (bin / 64 + 1) * 64;
            continue;
        }
        bin += (u32)__builtin_ctzll(word);
        u32 off = h->bins[bin];
        assert(off != 0);
        assert(at(h, off)->size >= size);
        unlink_block(h, off);
        return off;
    }
    return 0;
}

/* A free block of at least `size` bytes from the lists, unlinked, or 0. In checking mode the block
 * must still hold its fill. */
static u32 take(Heap *h, u32 size) {
    u32 off = take_free(h, size);
    if (checked && off != 0 && !dead(h, off)) fault(h, off, "a freed block was written");
    return off;
}

/* Record the size of the block at `off` in the block after it. */
static void fix_next(Heap *h, u32 off) {
    u32 next = off + at(h, off)->size;
    if (next < h->top) at(h, next)->prev = at(h, off)->size; else h->last = at(h, off)->size;
}

/* Mark the block at `off` used, splitting off a tail when it holds more than `size`. */
static void claim(Heap *h, u32 off, u32 size) {
    Header *hd = at(h, off);
    assert(hd->size >= size);
    u32 rest = hd->size - size;
    if (rest >= MIN_BLOCK) {
        hd->size = size;
        u32 tail = off + size;
        *at(h, tail) = (Header){.size = rest, .prev = size};
        fix_next(h, tail);
        push(h, tail);
    }
    *hd = (Header){.size = hd->size, .prev = hd->prev, .kind = RAW, .used = 1};
    h->used += hd->size;
}

/* A payload of `n` bytes, 16-byte aligned, or NULL when the heap is full. */
static void *heap_alloc(Heap *h, size_t n) {
    h->allocations += 1;
    if (h->fail_after != 0 && h->allocations > h->fail_after) return NULL;
    if (n > h->len) return NULL;
    u32 size = ((u32)n + 16 + RED + 15) & ~15u;
    if (size < MIN_BLOCK) size = MIN_BLOCK;
    u32 off = take(h, size);
    if (off == 0) {
        /* Law X7: the heap grows into its tail only while the block fits the buffer. */
        if (size > h->len - h->top) return NULL;
        off = h->top;
        h->top += size;
        *at(h, off) = (Header){.size = size, .prev = h->last};
        h->last = size;
    }
    claim(h, off, size);
    if (checked) seal(h, off, (u32)n);
    assert(h->top <= h->len);
    return h->bytes + off + 16;
}

/* The payload of the block that holds `p`, which may follow an alignment pad. */
static void *block_of(const Heap *h, void *p) {
    const Header *hd = header(h, p);
    if (hd->kind != ALIGNED) return p;
    return (u8 *)p - hd->handle;
}

/* The bytes the payload at `p` may hold. */
static size_t capacity(const Heap *h, void *p) {
    void *block = block_of(h, p);
    uintptr_t end = (uintptr_t)block + limit(h, offset_of(h, header(h, block)));
    assert(end >= (uintptr_t)p);
    return end - (uintptr_t)p;
}

/* A payload of `n` bytes aligned to `alignment`, a power of two, or NULL. */
static void *alloc_aligned(Heap *h, size_t n, size_t alignment) {
    assert(alignment != 0 && (alignment & (alignment - 1)) == 0);
    if (alignment <= 16) return heap_alloc(h, n);
    void *raw = heap_alloc(h, n + alignment + 16);
    if (raw == NULL) return NULL;
    uintptr_t base = (uintptr_t)raw;
    uintptr_t p = (base + 16 + alignment - 1) & ~(uintptr_t)(alignment - 1);
    *(Header *)(p - 16) = (Header){.handle = (u32)(p - base), .kind = ALIGNED, .used = 1};
    assert(p + n <= base + capacity(h, raw));
    return (void *)p;
}

/* Return the block in use at `start` to the free lists or the untouched tail. */
static void release_block(Heap *h, u32 start) {
    Header *hd = at(h, start);
    assert(hd->used == 1);
    u32 off = start;
    h->used -= hd->size;
    hd->used = 0;
    hd->kind = RAW;
    /* Coalesce with the next block, then with the previous one. */
    u32 next = off + hd->size;
    if (next < h->top && at(h, next)->used == 0) {
        if (checked && !dead(h, next)) fault(h, next, "a freed block was written");
        unlink_block(h, next);
        hd->size += at(h, next)->size;
    }
    if (hd->prev != 0 && at(h, off - hd->prev)->used == 0) {
        u32 before = off - hd->prev;
        if (checked && !dead(h, before)) fault(h, before, "a freed block was written");
        unlink_block(h, before);
        at(h, before)->size += hd->size;
        off = before;
    }
    if (off + at(h, off)->size == h->top) {
        /* The block returns to the untouched tail. */
        h->last = at(h, off)->prev;
        h->top = off;
        return;
    }
    fix_next(h, off);
    if (checked) memset(h->bytes + off + 24, DEAD_BYTE, at(h, off)->size - 24);
    push(h, off);
}

/* Return the oldest block in quarantine to the free lists, once its fill holds. */
static void evict(Heap *h) {
    assert(h->quarantine_count > 0);
    u32 off = h->quarantine[h->quarantine_head];
    h->quarantine_head = (h->quarantine_head + 1) % QUARANTINE_LEN;
    h->quarantine_count -= 1;
    if (!still(h, off)) fault(h, off, "a freed block was written");
    h->quarantine_bytes -= at(h, off)->size;
    at(h, off)->pad = 0;
    release_block(h, off);
}

/* Fill the block in use at `off` and hold it in quarantine, after the oldest blocks leave it to make
 * room. An object keeps its type word. */
static void hold(Heap *h, u32 off) {
    Header *hd = at(h, off);
    assert(hd->used == 1);
    assert(hd->pad != HELD);
    while (h->quarantine_count == QUARANTINE_LEN || h->quarantine_bytes + hd->size > h->len / 16) evict(h);
    hd->pad = HELD;
    u32 keep = is_object(hd->kind) ? 16 : 0;
    memset(h->bytes + off + 16, DEAD_BYTE, keep / 2);
    memset(h->bytes + off + 16 + keep, DEAD_BYTE, hd->size - 16 - keep);
    h->quarantine[(h->quarantine_head + h->quarantine_count) % QUARANTINE_LEN] = off;
    h->quarantine_count += 1;
    h->quarantine_bytes += hd->size;
}

static void heap_free(Heap *h, void *p) {
    void *block = block_of(h, p);
    Header *hd = header(h, block);
    assert(hd->used == 1);
    u32 off = offset_of(h, hd);
    if (!checked) return release_block(h, off);
    if (hd->pad == HELD) fault(h, off, "a block was freed twice");
    if (!sealed(h, off)) fault(h, off, "a block was written past its end");
    /* A block too large for the quarantine returns at once, filled as free. */
    if (hd->size > h->len / 16) return release_block(h, off);
    hold(h, off);
}

/* Resize the payload at `p`, moving it when it cannot grow in place, or return NULL and leave it as
 * it was. */
static void *heap_realloc(Heap *h, void *p, size_t n) {
    if (!checked && n <= capacity(h, p)) return p;
    if (checked) {
        void *block = block_of(h, p);
        u32 off = offset_of(h, header(h, block));
        if (!sealed(h, off)) fault(h, off, "a block was written past its end");
        size_t start = (size_t)((u8 *)p - (u8 *)block);
        if (n <= h->len && start + n + 16 + RED <= at(h, off)->size) {
            seal(h, off, (u32)(start + n));
            return p;
        }
    }
    void *fresh = heap_alloc(h, n);
    if (fresh == NULL) return NULL;
    size_t old = capacity(h, p);
    memcpy(fresh, p, n < old ? n : old);
    Header keep = *header(h, block_of(h, p));
    heap_free(h, p);
    Header *hd = header(h, fresh);
    hd->kind = keep.kind == ALIGNED ? RAW : keep.kind;
    hd->handle = keep.handle;
    hd->flags = keep.flags;
    return fresh;
}

/* Stop at the first block whose red zone or fill broke. Checking mode sweeps the heap before each
 * full collection, so a write past a block that C never frees stops too. */
static void sweep(const Heap *h) {
    if (!checked) return;
    u32 off = 16;
    for (u32 n = 0; off < h->top; n++) {
        assert(n <= h->len / MIN_BLOCK);
        const Header *hd = at(h, off);
        assert(hd->size >= MIN_BLOCK);
        if (hd->used == 1 && hd->pad != HELD) {
            if (!sealed(h, off)) fault(h, off, "a block was written past its end");
        } else if (hd->used == 0 ? !dead(h, off) : !still(h, off)) {
            fault(h, off, "a freed block was written");
        }
        off += hd->size;
    }
}

/* The payload of the next block in use, or NULL after the last. A walk starts with `*walk` at 16, and
 * nothing may allocate or free in the heap while it runs. */
static void *step_block(const Heap *h, u32 *walk) {
    while (*walk < h->top) {
        const Header *hd = at(h, *walk);
        assert(hd->size >= MIN_BLOCK);
        void *p = h->bytes + *walk + 16;
        *walk += hd->size;
        if (hd->used == 1 && hd->pad != HELD) return p;
    }
    assert(*walk == h->top);
    return NULL;
}

/* Check every block's size links and the free lists, for the simulation. */
static bool heap_verify(const Heap *h) {
    u32 off = 16, prev = 0;
    u64 used = 0;
    while (off < h->top) {
        const Header *hd = at(h, off);
        if (hd->size < MIN_BLOCK || hd->size % 16 != 0) return false;
        if (hd->prev != prev) return false;
        if (hd->size > h->top - off) return false;
        if (checked && hd->used == 1 && !(hd->pad == HELD ? still(h, off) : sealed(h, off))) return false;
        if (checked && hd->used == 0 && !dead(h, off)) return false;
        if (hd->used == 1) used += hd->size;
        prev = hd->size;
        off += hd->size;
    }
    if (off != h->top || h->last != prev) return false;
    return used == h->used && h->top <= h->len;
}
