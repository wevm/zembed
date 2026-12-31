// The memory of the library that a wasm32 program links, which `abi.c` includes with
// ZEMBED_LIBRARY. The program's own allocator owns the memory above `__heap_base`, so each block
// comes from the host's `zembed_block_*`, as in src/cell/cell.zig, and `tools/wasm/link.zig`
// sends the calls of Blood's allocator here.
//
// The host takes a block back with its length, so 16 bytes before each address hold both.
#define ENV(name) __attribute__((import_module("env"), import_name(#name))) name
uint8_t *ENV(zembed_block_alloc)(size_t len);
void ENV(zembed_block_free)(uint8_t *block, size_t len);
uint8_t *ENV(zembed_block_realloc)(uint8_t *block, size_t len, size_t new_len);
#undef ENV

struct heap_block { uint8_t *block; size_t len; uint32_t unused[2]; };
static_assert(sizeof(struct heap_block) == 16);

// The host aligns a block to 16 bytes, so a stricter address leaves room below it.
void *zembed_heap_alloc(size_t size, size_t align) {
  size_t room = sizeof(struct heap_block) + (align > 16 ? align : 0);
  if (size > 0x7fffffffu || room > 0x7fffffffu) return NULL;
  uint8_t *block = zembed_block_alloc(size + room);
  if (block == NULL) return NULL;
  uintptr_t at = (uintptr_t)block + sizeof(struct heap_block);
  if (align > 16) at = (at + align - 1) & ~(uintptr_t)(align - 1);
  struct heap_block *head = (struct heap_block *)at - 1;
  head->block = block;
  head->len = size + room;
  return (void *)at;
}

// The host's block may hold a freed block's bytes, so this zeroes all of it.
void *zembed_heap_zeroed(size_t count, size_t size) {
  size_t len;
  if (__builtin_mul_overflow(count, size, &len)) return NULL;
  void *at = zembed_heap_alloc(len, 16);
  if (at != NULL) __builtin_memset(at, 0, len);
  return at;
}

void zembed_heap_free(void *ptr) {
  if (ptr == NULL) return;
  struct heap_block *head = (struct heap_block *)ptr - 1;
  zembed_block_free(head->block, head->len);
}

void *zembed_heap_realloc(void *ptr, size_t size) {
  if (ptr == NULL) return zembed_heap_alloc(size, 16);
  if (size > 0x7fffffffu) return NULL;
  struct heap_block *head = (struct heap_block *)ptr - 1;
  size_t below = (size_t)((uint8_t *)ptr - head->block);
  if (below == sizeof(struct heap_block)) {
    uint8_t *block = zembed_block_realloc(head->block, head->len, size + below);
    if (block == NULL) return NULL;
    head = (struct heap_block *)block;
    head->block = block;
    head->len = size + below;
    return head + 1;
  }
  void *moved = zembed_heap_alloc(size, 16);
  if (moved == NULL) return NULL;
  size_t held = head->len - below;
  __builtin_memcpy(moved, ptr, held < size ? held : size);
  zembed_heap_free(ptr);
  return moved;
}
