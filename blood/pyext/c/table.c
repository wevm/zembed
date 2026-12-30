/* An open-addressing table of nonzero `u64` keys to nonzero `u64` values in the C heap, from
 * src/python/capi/table.zig, with linear probing and backward-shift deletion, so lookups never scan
 * the whole table. The bridge keeps two: guest identities to mirrors, and foreign addresses to
 * handles. */

static u32 table_index(const Table *t, u64 key) {
    assert(t->cap != 0);
    u64 mixed = key * 0x9E3779B97F4A7C15ull;
    return (u32)((mixed >> 32) & (t->cap - 1));
}

/* The value of `key`, or 0. */
static u64 table_get(const Table *t, u64 key) {
    assert(key != 0);
    if (t->cap == 0) return 0;
    u32 i = table_index(t, key);
    for (u32 probes = 0; probes < t->cap; probes++) {
        Slot s = t->slots[i];
        if (s.key == key) return s.value;
        if (s.key == 0) return 0;
        i = (i + 1) & (t->cap - 1);
    }
    return 0;
}

static bool table_grow(Table *t, Heap *heap) {
    u32 cap = t->cap == 0 ? 64 : t->cap * 2;
    Slot *fresh = heap_alloc(heap, (size_t)cap * sizeof(Slot));
    if (fresh == NULL) return false;
    memset(fresh, 0, (size_t)cap * sizeof(Slot));
    Slot *old = t->slots;
    u32 old_cap = t->cap;
    *t = (Table){.slots = fresh, .cap = cap};
    for (u32 i = 0; i < old_cap; i++) {
        if (old[i].key == 0) continue;
        bool put = table_put(t, heap, old[i].key, old[i].value);
        assert(put);
    }
    if (old_cap != 0) heap_free(heap, old);
    assert(t->len * 4 <= t->cap * 3);
    return true;
}

/* Insert or replace `key`. Returns false when the C heap cannot grow the table. */
static bool table_put(Table *t, Heap *heap, u64 key, u64 value) {
    assert(key != 0);
    assert(value != 0);
    if ((t->len + 1) * 4 > t->cap * 3 && !table_grow(t, heap)) return false;
    u32 i = table_index(t, key);
    for (u32 probes = 0; probes < t->cap; probes++) {
        Slot *s = &t->slots[i];
        if (s->key == key) {
            s->value = value;
            return true;
        }
        if (s->key == 0) {
            *s = (Slot){key, value};
            t->len += 1;
            return true;
        }
        i = (i + 1) & (t->cap - 1);
    }
    unreachable();
}

static void table_remove(Table *t, u64 key) {
    assert(key != 0);
    if (t->cap == 0) return;
    u32 i = table_index(t, key), probes = 0;
    while (t->slots[i].key != key) {
        if (t->slots[i].key == 0 || ++probes == t->cap) return;
        i = (i + 1) & (t->cap - 1);
    }
    /* Shift each later entry of the run back into the hole it may fill. */
    u32 hole = i, j = (i + 1) & (t->cap - 1);
    for (u32 steps = 0; t->slots[j].key != 0 && steps < t->cap; steps++) {
        u32 home = table_index(t, t->slots[j].key);
        u32 from_hole = (j - hole) & (t->cap - 1), from_home = (j - home) & (t->cap - 1);
        if (from_home >= from_hole) {
            t->slots[hole] = t->slots[j];
            hole = j;
        }
        j = (j + 1) & (t->cap - 1);
    }
    t->slots[hole] = (Slot){0, 0};
    t->len -= 1;
}
