/* The C API bridge's cycle pass, from src/python/capi/cycles.zig (PY-001, law X3). A list mirror holds
 * references to its items' mirrors, and each mirror's handle roots its guest object, so a cycle
 * through mirrors or C objects keeps itself alive after C drops its last reference from outside. A full
 * collection runs this pass around its mark, as CPython's collector subtracts the references its
 * containers hold from their counts:
 *
 * 1. `cycles_begin` tracks every mirror of a guest cell, every C instance and every container C builds.
 *    It subtracts each reference a tracked object holds on another (list, tuple and dict mirror items,
 *    `tp_traverse`, and the twin's reference to its C instance) from the target's count. An object
 *    whose count stays above zero has a reference from outside, such as C's stack or statics, and is
 *    reached. The rest are internal: the counts are restored, and each internal mirror's handle stops
 *    rooting its guest object.
 * 2. `cycles_mark` reaches internal objects from the guest's marks and the reached objects: a mirror
 *    whose guest cell is marked, an instance whose twin is marked, and each target of a reached object.
 *    A reached mirror roots its guest object again, and a reached instance marks its twin, so the twin
 *    lives while its instance does. When nothing more is reached, each unmarked twin of an unreached
 *    instance joins the finalizer queue, as the sweep would queue it, and keeps its instance with all
 *    that it reaches. Each mirror still unreached loses its handle and its entry, so its guest object
 *    dies with it.
 * 3. `cycles_end` runs after the cells moved. It holds each unreached object, clears its references
 *    (`tp_clear` for an instance), then drops the holds, which frees them.
 *
 * A twin's instance dies only through the twin's finalizer, so a cycle through a twin frees over two
 * collections: the first queues the finalizer, the next frees the rest. The pass takes its arrays from
 * the C heap, and skips the collection when the heap cannot hold them.
 *
 * Between `px_mark_roots` and `px_move_cells` a `px_` function neither moves nor allocates, and a
 * handle keeps naming its cell while the machine's root for it is off. */

/* What the pass knows of an object, in its block header's `pad`. */
enum { UNTRACKED, UNREACHED, REACHED };

/* What a visit of one reference does to its target. */
enum Mode { SUBTRACT, RESTORE, REACH };

/* The context of `visit`, which C's `tp_traverse` passes back unchanged. */
typedef struct { Bridge *b; enum Mode mode; } Visit;

/* Whether the pass tracks the object at `p`, a block of the C heap. */
static bool trackable(const Bridge *b, void *p) {
    const Header *hd = header(&b->heap, p);
    Object *o = p;
    if ((hd->flags & IMMORTAL) != 0 || !is_object(hd->kind) || is_immortal(o)) return false;
    /* A dead instance that its type keeps in a freelist, as Cython's freelists do, has no count, and
     * the pass must not free it a second time. */
    if (o->ob_refcnt == 0) return false;
    switch (hd->kind) {
    case MIRROR: return hd->handle != 0 && hd->handle < b->handle_top && is_ref(b->handles[hd->handle]);
    case INSTANCE: return Py_TYPE(o) != NULL && hd->handle < b->handle_top;
    case PENDING: return shape_of(hd) == SHAPE_TUPLE || shape_of(hd) == SHAPE_LIST;
    default: return false;
    }
}

/* Reach `o`: a mirror's handle roots its guest cell again, and `o` waits on the work stack for its
 * guest cell to be marked and its references followed. Each object enters once. */
static void reach(Bridge *b, Object *o) {
    State *st = &b->cycles;
    Header *hd = header(&b->heap, o);
    assert(hd->pad == UNREACHED);
    hd->pad = REACHED;
    if (hd->kind == MIRROR) px_reroot(VM(b), hd->handle);
    assert(st->top < st->len);
    st->work[st->top] = o;
    st->top += 1;
}

/* One reference to `o`, which counts only when `o` is tracked. */
static void visit_one(const Visit *v, Object *o) {
    if (o == NULL || !contains(&v->b->heap, o)) return;
    const Header *hd = header(&v->b->heap, o);
    if (hd->pad == UNTRACKED) return;
    assert(hd->pad == UNREACHED || hd->pad == REACHED);
    switch (v->mode) {
    case SUBTRACT: o->ob_refcnt -= 1; break;
    case RESTORE: o->ob_refcnt += 1; break;
    case REACH: if (hd->pad == UNREACHED) reach(v->b, o);
    }
}

static int visit(Object *target, void *arg) {
    visit_one(arg, target);
    return 0;
}

/* The references a mirror holds. */
static Object **held_items(Object *o, enum Shape shape, size_t *n) {
    switch (shape) {
    case SHAPE_TUPLE: return *n = tuple_len(o), tuple_items(o);
    case SHAPE_LIST: return *n = list_len(o), list_items(o);
    case SHAPE_DICT: return *n = dict_extra(o)->lent_len, dict_extra(o)->lent;
    default: return *n = 0, NULL;
    }
}

/* Follow every reference `o` holds on a tracked object, as `mode` asks. */
static void references(Bridge *b, Object *o, enum Mode mode) {
    Visit v = {b, mode};
    const Header *hd = header(&b->heap, o);
    assert(hd->pad != UNTRACKED);
    size_t n;
    Object **items = held_items(o, shape_of(hd), &n);
    for (size_t i = 0; i < n; i++) visit_one(&v, items[i]);
    if (hd->kind != INSTANCE) return;
    const Type *ty = Py_TYPE(o);
    if ((ty->tp_flags & Py_TPFLAGS_HAVE_GC) != 0 && ty->tp_traverse != NULL) CALL3(ty->tp_traverse, o, visit, &v);
    /* The twin holds one reference to its instance, which the twin's finalizer drops. */
    if (mode != REACH && hd->handle != 0 && px_has_twin(VM(b), hd->handle)) visit_one(&v, o);
}

/* Start a pass before a full collection marks, and return whether it runs. */
static bool cycles_begin(Bridge *b) {
    State *st = &b->cycles;
    if (st->active) return false;
    u32 n = 0, walk = 16;
    for (void *p; (p = step_block(&b->heap, &walk)) != NULL;) n += trackable(b, p);
    if (n == 0) return false;
    Object **all = heap_alloc(&b->heap, (size_t)n * 2 * sizeof(Object *));
    if (all == NULL) return false;
    *st = (State){.tracked = all, .work = all + n, .active = true};
    walk = 16;
    for (void *p; (p = step_block(&b->heap, &walk)) != NULL;) {
        if (!trackable(b, p)) continue;
        header(&b->heap, p)->pad = UNREACHED;
        st->tracked[st->len++] = p;
    }
    assert(st->len == n);
    SCOPE(b);
    for (u32 i = 0; i < n; i++) references(b, st->tracked[i], SUBTRACT);
    for (u32 i = 0; i < n; i++) if (st->tracked[i]->ob_refcnt > 0) reach(b, st->tracked[i]);
    for (u32 i = 0; i < n; i++) references(b, st->tracked[i], RESTORE);
    for (u32 i = 0; i < n; i++) {
        const Header *hd = header(&b->heap, st->tracked[i]);
        if (hd->pad == UNREACHED && hd->kind == MIRROR) px_unroot(VM(b), hd->handle);
    }
    return true;
}

/* Pop the work stack: mark each reached mirror's guest cell and reach what each holds. A reached
 * instance keeps its twin, since CPython's object stays one object while any reference holds it. */
static void follow(Bridge *b) {
    State *st = &b->cycles;
    for (u32 steps = 0; st->top > 0; steps++) {
        assert(steps <= st->len);
        st->top -= 1;
        Object *o = st->work[st->top];
        const Header *hd = header(&b->heap, o);
        if (hd->handle != 0) px_mark(VM(b), hd->handle, hd->kind == INSTANCE);
        references(b, o, REACH);
    }
}

/* Reach each internal mirror whose guest cell is marked and each instance whose twin is, and return
 * how many. */
static u32 scan(Bridge *b) {
    State *st = &b->cycles;
    u32 found = 0;
    for (u32 i = 0; i < st->len; i++) {
        const Header *hd = header(&b->heap, st->tracked[i]);
        if (hd->pad != UNREACHED || hd->handle == 0) continue;
        if (!px_is_marked(VM(b), hd->handle, hd->kind == INSTANCE)) continue;
        reach(b, st->tracked[i]);
        found += 1;
    }
    return found;
}

/* Queue the finalizer of each unmarked twin of an unreached instance, as the sweep would, and keep it
 * with its instance. A full queue keeps the twin unqueued for a later collection, which `deferred` asks
 * for. Returns how many instances it reached. */
static u32 resurrect(Bridge *b) {
    State *st = &b->cycles;
    u32 found = 0;
    for (u32 i = 0; i < st->len; i++) {
        const Header *hd = header(&b->heap, st->tracked[i]);
        if (hd->pad != UNREACHED || hd->kind != INSTANCE || hd->handle == 0) continue;
        if (px_finalize_twin(VM(b), hd->handle)) b->deferred = true;
        /* An instance with a handle dies only through its twin, so the pass never frees it. */
        reach(b, st->tracked[i]);
        found += 1;
    }
    return found;
}

/* Free the handle and the entry of each mirror left unreached, so its guest cell dies in this
 * collection. Its block waits for `cycles_end`. */
static void condemn(Bridge *b) {
    State *st = &b->cycles;
    for (u32 i = 0; i < st->len; i++) {
        Object *o = st->tracked[i];
        Header *hd = header(&b->heap, o);
        if (hd->pad != UNREACHED) continue;
        assert(hd->kind != INSTANCE || hd->handle == 0);
        if (hd->kind != MIRROR) continue;
        /* A materialized value can share its guest cell with a mirror the table names. */
        u32 id = px_root_identity(VM(b), hd->handle);
        if (table_get(&b->mirrors, id) == (uintptr_t)o) table_remove(&b->mirrors, id);
        free_handle(b, hd->handle);
        hd->handle = 0;
    }
}

/* Reach every internal object that the guest's marks or a reached object keeps, and queue the
 * finalizers of twins that only garbage keeps. Then free the handles of the mirrors left unreached. */
static void cycles_mark(Bridge *b) {
    State *st = &b->cycles;
    assert(st->active);
    SCOPE(b);
    bool resurrected = false;
    /* Each round that goes on reaches at least one more object. */
    for (u32 rounds = 0;; rounds++) {
        assert(rounds <= st->len + 1);
        follow(b);
        px_drain(VM(b));
        if (scan(b) != 0) continue;
        if (resurrected) break;
        resurrected = true;
        if (resurrect(b) == 0) break;
    }
    assert(st->top == 0);
    condemn(b);
}

/* Mark the twin of each C instance that a reference besides its twin's holds, in a collection without
 * the pass. Only the pass can tell a reference from outside from one that garbage holds, so until it
 * runs a twin lives while its instance has another holder. */
static void keep_twins(Bridge *b) {
    u32 walk = 16;
    for (void *p; (p = step_block(&b->heap, &walk)) != NULL;) {
        const Header *hd = header(&b->heap, p);
        if (hd->kind != INSTANCE || hd->handle == 0) continue;
        Object *o = p;
        if (is_immortal(o) || o->ob_refcnt <= 1) continue;
        px_mark(VM(b), hd->handle, true);
    }
    px_drain(VM(b));
}

static void drop_slot(Object **slot) {
    Object *item = *slot;
    if (item == NULL) return;
    assert(item->ob_refcnt != 0);
    *slot = NULL;
    decref(item);
}

/* Drop the references `o` holds: a container's items, a dict mirror's lent values, or what an
 * instance's `tp_clear` clears. */
static void clear(Bridge *b, Object *o) {
    const Header *hd = header(&b->heap, o);
    assert(hd->pad == UNTRACKED);
    assert(o->ob_refcnt > 0);
    enum Shape shape = shape_of(hd);
    size_t n;
    Object **items = held_items(o, shape, &n);
    for (size_t i = 0; i < n; i++) drop_slot(&items[i]);
    if (shape == SHAPE_LIST) ((PyVarObject *)o)->ob_size = 0;
    if (shape == SHAPE_DICT) dict_extra(o)->lent_len = 0;
    if (hd->kind != INSTANCE) return;
    const Type *ty = Py_TYPE(o);
    if ((ty->tp_flags & Py_TPFLAGS_HAVE_GC) != 0 && ty->tp_clear != NULL) CALL1(ty->tp_clear, o);
}

/* Hold each garbage object, clear the references it holds, then drop the holds. Each object keeps its
 * hold until its own drop, so a free that a clear or a drop sets off never reaches an object still in
 * the list. */
static void release_garbage(Bridge *b, Object **garbage, u32 n) {
    if (n == 0) return;
    SCOPE(b);
    b->depth += 1;
    for (u32 i = 0; i < n; i++) incref(garbage[i]);
    for (u32 i = 0; i < n; i++) clear(b, garbage[i]);
    for (u32 i = 0; i < n; i++) decref(garbage[i]);
    b->depth -= 1;
}

/* End the pass after the cells moved: clear and free the objects it left unreached. */
static void cycles_end(Bridge *b) {
    State *st = &b->cycles;
    assert(st->active);
    u32 n = 0;
    for (u32 i = 0; i < st->len; i++) {
        Header *hd = header(&b->heap, st->tracked[i]);
        if (hd->pad == UNREACHED) st->tracked[n++] = st->tracked[i];
        hd->pad = UNTRACKED;
    }
    release_garbage(b, st->tracked, n);
    heap_free(&b->heap, st->tracked);
    *st = (State){0};
}
