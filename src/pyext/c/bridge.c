/* The C half of the bridge, from src/python/capi/bridge.zig: its state and its crossings between the
 * interpreter and C (PY-001). `pyext.blood` holds the guest's half.
 *
 * The bridge lives in the C heap the host supplies. It keeps a handle table that the collector treats
 * as roots and rewrites on every move (`Vm.extra_roots`, laws X1 and X2), a mirror table from guest
 * identities to mirrors, and a table of the C callables that guest native cells name by index. A C
 * function runs through `call`, which calls it at most once per instruction however often the
 * instruction reruns (law X4), and Python that C calls runs in a nested loop that never pauses
 * (law X5).
 *
 * Where Zig's interpreter calls into C, this one asks: `serve` answers the machine's question, and the
 * instruction then runs again and takes the answer. So no rerun flag is needed. */
#include "bridge.h"

#include "heap.c"
#include "table.c"
#include "cast.c"
#include "convert.c"
#include "types.c"
#include "invoke.c"
#include "cycles.c"
#include "datetime_guest.c"
#include "api.c"
#include "api_object.c"
#include "api_num.c"
#include "api_seq.c"
#include "api_str.c"
#include "api_buffer.c"
#include "hooks.c"

/* Questions of the machine (`python.EXT_*`): the init of extension `i`, a collection for a refused
 * allocation, and a full collection between two instructions. A lower index names a callable. */
#define ASK_INIT 0x40000000u
#define ASK_COLLECT 0x50000000u
#define ASK_PRESS 0x50000001u
/* The question is one that only the host answers. */
#define ASK_HOST 0x50000002u

static const unsigned char helpers_source[] = {
#include "helpers.inc"
};

int zembed_guard(void (*body)(void *), void *context, void **slot);

static Value value_of(const Bridge *b, u32 h) {
    assert(h != 0);
    assert(h < b->handle_top);
    return b->handles[h];
}

static void set_value(Bridge *b, u32 h, Value v) {
    assert(h != 0);
    assert(h < b->handle_top);
    if (is_ref(v)) {
        px_set_root(VM(b), h, v);
        b->handles[h] = REF | h;
        return;
    }
    if (is_ref(b->handles[h])) px_set_root(VM(b), h, NONE);
    b->handles[h] = v;
}

static bool grow_handles(Bridge *b) {
    u32 cap = b->handle_cap * 2;
    Value *fresh = heap_realloc(&b->heap, b->handles, (size_t)cap * sizeof(Value));
    if (fresh == NULL) return false;
    b->handles = fresh;
    for (u32 i = b->handle_cap; i < cap; i++) fresh[i] = NONE;
    b->handle_cap = cap;
    /* Laws X1 and X2: the collector reads and rewrites the whole table. */
    px_set_roots(VM(b), cap);
    return true;
}

/* A handle that roots `v`, or 0 when the C heap cannot grow the table. */
static u32 new_handle(Bridge *b, Value v) {
    u32 h = b->free_handle;
    if (h != 0) {
        b->free_handle = (u32)as_small(b->handles[h]);
    } else {
        if (b->handle_top == b->handle_cap && !grow_handles(b)) return 0;
        h = b->handle_top;
        b->handle_top += 1;
    }
    b->handles[h] = NONE;
    set_value(b, h, v);
    assert(b->handle_top <= b->handle_cap);
    return h;
}

/* Free a handle at once, so its guest value may die (law X3). */
static void free_handle(Bridge *b, u32 h) {
    assert(h >= FIRST_FREE_SLOT);
    set_value(b, h, small(b->free_handle));
    b->free_handle = h;
}

/* A temporary with the value of a handle that is about to change. */
static Value take_value(Bridge *b, u32 h) {
    Value v = value_of(b, h);
    if (is_ref(v)) v = px_dup(VM(b), v);
    set_value(b, h, NONE);
    return v;
}

/* Charge `n` units of fuel for an API call. The fuel stops at zero, and the instruction that called C
 * then ends the run. */
static void charge(Bridge *b, u64 n) {
    if (n >= b->cx.fuel) {
        b->cx.fuel = 0;
        b->fuel_out = true;
        return;
    }
    b->cx.fuel -= n;
}

/* The bridge of the machine whose C code runs now, or NULL outside a C call. */
static Bridge *running(void) { return current; }

static Bridge *get(void) {
    if (current == NULL) panic("a C API function ran outside a C call");
    return current;
}

/* Returns the index of a new callable, or `UINT32_MAX` when the C heap is full. The machine learns its
 * name and its type, which a repr reads. */
static u32 add_callable(Bridge *b, Callable c) {
    if (b->callable_len == b->callable_cap) {
        u32 cap = b->callable_cap == 0 ? 256 : b->callable_cap * 2;
        size_t size = (size_t)cap * sizeof(Callable);
        Callable *fresh = b->callable_cap == 0 ? heap_alloc(&b->heap, size) : heap_realloc(&b->heap, b->callables, size);
        if (fresh == NULL) return UINT32_MAX;
        b->callables = fresh;
        b->callable_cap = cap;
    }
    b->callables[b->callable_len] = c;
    b->callable_len += 1;
    px_callable(VM(b), c.name, strlen(c.name), (u64)(uintptr_t)c.ty);
    return b->callable_len - 1;
}

/* Collections. The passes of a full one run around the machine's own, as `collectCells` of gc.zig
 * runs them. */

/* Whether the frame with identity `p->frame` runs at `p->pc` on the current chain. */
static bool on_chain(Bridge *b, const Pending *p) { return px_on_chain(VM(b), p->frame, p->pc) != 0; }

static void release_pending(Bridge *b, Pending *p) {
    assert(p->used);
    if (p->value != 0) free_handle(b, p->value);
    if (p->exc != 0) free_handle(b, p->exc);
    /* The last reference runs the type's deallocator, whose C API calls need the bridge, also when a
     * collection or a top-level call releases the entry. */
    if (p->result.obj != NULL) {
        SCOPE(b);
        decref(p->result.obj);
    }
    *p = (Pending){0};
}

/* Release each entry whose instruction finished, before a collection marks: its frame left the chain
 * of running frames or moved past the call. No rerun can commit it again, and its handle would keep
 * the result alive (law X3). An entry its instruction never consumed, such as the NULL that ends a C
 * iterator, goes too, or the table fills. */
static void prune(Bridge *b) {
    for (u32 i = 0; i < MAX_PENDING; i++) {
        Pending *p = &b->pending[i];
        if (p->used && p->frame != 0 && !on_chain(b, p)) release_pending(b, p);
    }
}

/* Prepare for a collection: prune the finished results, and measure the C heap's growth from a full
 * collection on, since a minor one never reaches the twins it promoted. */
static void before_collect(Bridge *b, bool minor) {
    if (!minor) {
        sweep(&b->heap);
        b->pressure_base = b->heap.used;
        b->deferred = false;
    }
    prune(b);
}

static void collect_cells(Bridge *b, bool minor) {
    before_collect(b, minor);
    /* A full collection frees cycles through C API mirrors and C objects (law X3). */
    bool cycles = !minor && cycles_begin(b);
    px_mark_roots(VM(b), minor);
    if (cycles) cycles_mark(b); else keep_twins(b);
    px_move_cells(VM(b), minor);
    if (cycles) cycles_end(b);
}

/* A full collection, which moves and frees every cell. */
static void collect_all(Bridge *b) {
    collect_cells(b, false);
    px_settle(VM(b), false);
}

/* Run a collection inside C. C holds only handles and mirrors, so nothing it holds moves. */
static void collect(Bridge *b) {
    collect_all(b);
    px_collected(VM(b));
}

/* Collects at an allocation failure of the run loop, and records whether the next attempt can
 * succeed, as `Vm.collect` does. */
static void collect_for(Bridge *b) {
    if (px_start_collect(VM(b))) {
        collect_all(b);
    } else {
        collect_cells(b, true);
        /* A minor collection that left too little room gives way to a full one. */
        if (px_settle(VM(b), true)) collect_all(b);
    }
    px_end_collect(VM(b));
}

/* The key of a C call made now: the running frame and instruction, and the fuel left. */
static Pending key_of(Bridge *b, u32 callable) {
    Pending key = {.callable = callable, .fuel = b->cx.fuel, .used = true};
    px_frame_key(VM(b), &key.frame, &key.pc);
    return key;
}

static Pending *find_pending(Bridge *b, const Pending *key) {
    for (u32 i = 0; i < MAX_PENDING; i++) {
        Pending *p = &b->pending[i];
        if (p->used && p->frame == key->frame && p->pc == key->pc && p->callable == key->callable &&
            p->fuel == key->fuel) return p;
    }
    return NULL;
}

static Pending *free_pending(Bridge *b) {
    for (u32 i = 0; i < MAX_PENDING; i++) if (!b->pending[i].used) return &b->pending[i];
    return NULL;
}

/* A free entry, or NULL when every entry waits on a rerun. A full table first releases the entries of
 * finished instructions, and only then the oldest consumed entry, whose answer the machine keeps
 * until its instruction ends. */
static Pending *claim_pending(Bridge *b) {
    Pending *p = free_pending(b);
    if (p != NULL) return p;
    prune(b);
    p = free_pending(b);
    if (p != NULL) return p;
    for (u32 i = 0; i < MAX_PENDING; i++) {
        Pending *q = &b->pending[i];
        if (q->consumed && (p == NULL || q->age < p->age)) p = q;
    }
    if (p != NULL) release_pending(b, p);
    return p;
}

/* Whether the running instruction stored a C result that its rerun commits. Nothing may run before
 * that rerun: a finalizer would spend fuel, so the rerun's key would miss the entry and call C again
 * (law X4). */
static bool awaits_rerun(Bridge *b) {
    Pending now = {0};
    px_frame_key(VM(b), &now.frame, &now.pc);
    if (now.frame == 0) return false;
    for (u32 i = 0; i < MAX_PENDING; i++) {
        const Pending *p = &b->pending[i];
        if (p->used && !p->consumed && p->frame == now.frame && p->pc == now.pc) return true;
    }
    return false;
}

/* Takes the fuel that deallocators spent in a collection from the results that the running instruction
 * stored, so the keys still match its rerun, which starts with that much less. */
static void spend_waiting(Bridge *b, u64 spent) {
    Pending now = {0};
    px_frame_key(VM(b), &now.frame, &now.pc);
    for (u32 i = 0; i < MAX_PENDING; i++) {
        Pending *p = &b->pending[i];
        if (!p->used || p->consumed || p->frame != now.frame || p->pc != now.pc) continue;
        p->fuel -= spent < p->fuel ? spent : p->fuel;
        p->fuel_after -= spent < p->fuel_after ? spent : p->fuel_after;
    }
}

/* One call into C that a guard runs: a callable with its frame, or an extension's init. */
typedef struct {
    Bridge *b;
    Callable callable;
    Frame *frame;
    const struct zembed_rt_extension *extension;
    Ret result;
} Run;

static void run_body(void *context) {
    Run *r = context;
    if (r->frame != NULL) r->result = invoke_run(r->b, &r->callable, r->frame);
    else r->result = (Ret){.obj = init_module(r->b, r->extension)};
}

/* Run C under a guard and store its result in `slot`. An abort unwinds C to the guard: the bridge
 * restores its depth, its temporaries and the current machine, ends the nested runs that C left,
 * drops any error C set, and the call raises `SystemError`. The extension may hold half-built state
 * and leak what its frames held. */
static void guarded(Bridge *b, Run *run, Pending *slot) {
    u32 depth = b->depth, temps = b->cx.temps, nests = px_nests(VM(b));
    b->depth += 1;
    bool aborted = zembed_guard(run_body, run, &b->guard) != 0;
    b->depth = depth;
    if (!aborted) {
        slot->result = run->result;
        return;
    }
    current = b;
    b->cx.temps = temps;
    px_unnest(VM(b), nests);
    set_value(b, ERROR_SLOT, NONE);
    slot->result = (Ret){.err = true};
    slot->aborted = true;
}

/* Record what the C call left: its result, the error indicator, and the fuel. */
static void finish_call(Bridge *b, Pending *slot) {
    b->pending_age += 1;
    slot->age = b->pending_age;
    slot->fuel_after = b->cx.fuel;
    slot->limit = b->fuel_out;
    b->fuel_out = false;
    Value err = value_of(b, ERROR_SLOT);
    if (err == NONE) return;
    /* CPython refuses a result that comes with an exception set. */
    TEMPS(b);
    err = take_value(b, ERROR_SLOT);
    if (!failed(slot->result)) {
        if (slot->result.obj != NULL) decref(slot->result.obj);
        slot->result = (Ret){.err = true};
    }
    slot->exc = new_handle(b, err);
}

/* Asks for a full collection before the next instruction when the C heap grew by an eighth of its
 * buffer since the last full one began, or the finalizers ran that a full collection queued while it
 * deferred more. C objects that only a twin keeps, such as numpy's arrays, die through the twin's
 * finalizer, and the guest heap alone never fills for them, as PyPy's cpyext adds memory pressure for
 * C allocations. Only a call outside C asks. The collection waits for the instruction to end, since a
 * native that calls C several times, such as `sorted` with a C key, cannot rerun them all. */
static void press(Bridge *b) {
    bool finalized = px_finalizers(VM(b), &b->deferred) == 0;
    if (b->depth != 0) return;
    u64 grown = b->heap.used > b->pressure_base ? b->heap.used - b->pressure_base : 0;
    if (grown <= b->heap.len / 8 && !(b->deferred && finalized)) return;
    px_press(VM(b));
}

/* A NULL result with no exception: the end of an iteration for `tp_iternext`, else an error, as
 * CPython reports it. */
static Err failed_result(Bridge *b, const Pending *p) {
    if (p->callable < b->callable_len) {
        const Callable *c = &b->callables[p->callable];
        if (c->kind == C_SLOT && c->slot == S_NEXT) return px_stop_iteration(VM(b));
    }
    return px_raise(VM(b), "SystemError", "a C function returned NULL without setting an exception");
}

static Err commit_result(Bridge *b, Pending *p, Value *out) {
    /* A rerun refunded the fuel the C call spent, which belongs to the run. */
    if (b->cx.fuel > p->fuel_after) b->cx.fuel = p->fuel_after;
    if (p->limit) {
        p->consumed = true;
        return LIMIT;
    }
    if (p->aborted) {
        char message[MAX_MESSAGE + 1];
        memcpy(message, b->abort_message, b->abort_len);
        message[b->abort_len] = 0;
        Err err = px_raise(VM(b), "SystemError", message);
        if (err == RAISE) p->consumed = true;
        return err;
    }
    if (p->exc != 0) {
        p->consumed = true;
        return px_throw(VM(b), value_of(b, p->exc));
    }
    if (p->consumed) {
        *out = value_of(b, p->value);
        return OK;
    }
    if (failed(p->result)) return failed_result(b, p);
    SCOPE(b);
    Value v;
    TRY(to_guest(b, p->callable, p->result, &v));
    u32 h = new_handle(b, v);
    if (h == 0) return memory_error(b);
    if (p->result.obj != NULL) decref(p->result.obj);
    p->result = (Ret){0};
    p->value = h;
    p->consumed = true;
    *out = value_of(b, h);
    return OK;
}

/* Call the C callable `k` once for this instruction (law X4). A rerun of the instruction finds the
 * stored result and commits it without calling C again. */
static Err call(Bridge *b, u32 k, Args a, Value *out) {
    assert(k < b->callable_len);
    Pending key = key_of(b, k);
    Pending *slot = find_pending(b, &key);
    if (slot != NULL) return commit_result(b, slot, out);
    if (b->depth >= MAX_DEPTH) return px_raise(VM(b), "RecursionError", "C calls nest too deeply");
    slot = claim_pending(b);
    if (slot == NULL) return px_raise(VM(b), "RuntimeError", "too many C calls wait to complete");
    SCOPE(b);
    Frame frame = {0};
    /* Arguments become mirrors before C runs. A guest allocation among them may ask for a collection,
     * which reruns the instruction with nothing called yet. */
    Err err = invoke_prepare(b, &b->callables[k], a, &frame);
    if (err != OK) {
        invoke_release(b, &frame);
        return err;
    }
    *slot = key;
    /* Law X4: the only call of the C function for this instruction. */
    Run run = {.b = b, .callable = b->callables[k], .frame = &frame};
    guarded(b, &run, slot);
    invoke_release(b, &frame);
    finish_call(b, slot);
    px_ran(VM(b));
    press(b);
    return commit_result(b, slot, out);
}

/* Bind the C functions of `c/cython.c` that the helpers call into the helpers' module. A rerun after a
 * collection skips the functions it already bound. */
extern PyMethodDef zembed_helper_methods[];
static Err bind_helper_methods(Bridge *b) {
    for (u32 i = 0; zembed_helper_methods[i].ml_name != NULL; i++) {
        assert(i < 16);
        TEMPS(b);
        PyMethodDef *def = &zembed_helper_methods[i];
        Value key, found, f;
        TRY(px_intern(VM(b), def->ml_name, strlen(def->ml_name), &key));
        TRY(px_dict_get(VM(b), value_of(b, HELPERS_SLOT), key, &found));
        if (found != EMPTY) continue;
        u32 index = add_callable(b, (Callable){.kind = C_FUNCTION, .flags = def->ml_flags,
            .func = (void *)def->ml_meth, .def = def, .name = def->ml_name});
        if (index == UINT32_MAX) return px_raise(VM(b), "MemoryError", "");
        TRY(px_native_cell(VM(b), index, def->ml_name, strlen(def->ml_name), false, NONE, &f));
        TRY(px_dict_set(VM(b), value_of(b, HELPERS_SLOT), key, f));
    }
    return OK;
}

static Err run_helpers(Bridge *b) {
    TEMPS(b);
    Value globals, frame;
    TRY(px_module_frame(VM(b), helpers_source, sizeof helpers_source, &globals, &frame));
    set_value(b, HELPERS_SLOT, globals);
    if (run_frame_value(b, frame)) {
        set_value(b, RESULT_SLOT, NONE);
        return OK;
    }
    /* The next import runs the helpers again, where Zig's finds their dict and skips them. */
    set_value(b, HELPERS_SLOT, NONE);
    if (b->fuel_out) {
        b->fuel_out = false;
        set_value(b, ERROR_SLOT, NONE);
        return LIMIT;
    }
    return px_throw(VM(b), take_value(b, ERROR_SLOT));
}

/* Start the bridge on its first extension: compile the helpers, and bind the static types to the
 * guest's classes. It may run Python and collect. Its C reads the headers' own layouts, so it has none
 * to check. */
static Err start(Bridge *b) {
    SCOPE(b);
    if (value_of(b, HELPERS_SLOT) == NONE) TRY(run_helpers(b));
    TRY(bind_helper_methods(b));
    if (value_of(b, FUEL_SLOT) == NONE) {
        TEMPS(b);
        Value e;
        TRY(px_new_exception(VM(b), "RuntimeError", "the fuel ran out inside a C extension", &e));
        set_value(b, FUEL_SLOT, e);
    }
    TRY(types_start(b));
    if (b->last_error == NULL) {
        TEMPS(b);
        b->last_error = to_c(b, px_memory_error(VM(b)));
        if (b->last_error == NULL) return memory_error(b);
    }
    b->started = true;
    return OK;
}

/* The pseudo callable of extension `i`'s init, which keys its pending result. */
#define EXTENSION_BASE 0x80000000u

/* Import extension `index`: run its init once per machine (law X4 keeps it once per instruction too),
 * and return the module. `Vm.ext_import` records it in `sys.modules`, since the instruction resolves the
 * name again before it takes the answer. */
static Err import_extension(Bridge *b, u32 index, Value *out) {
    const struct zembed_rt_extension *ext = &zembed_rt_extensions[index];
    Value m;
    if (b->modules[index] != 0) {
        m = value_of(b, b->modules[index]);
    } else {
        /* The key holds the fuel at the instruction's start, which every rerun restores. The bridge's
         * start spends fuel only on the first pass, so a key taken after it would miss the stored
         * module, and the init would run again. */
        Pending key = key_of(b, EXTENSION_BASE + index);
        if (!b->started) {
            u64 epoch = px_epoch(VM(b));
            TRY(start(b));
            /* Zig runs the instruction again after a start that collected, with its fuel refunded. */
            if (px_epoch(VM(b)) != epoch) {
                b->cx.fuel = key.fuel;
                px_ran(VM(b));
            }
        }
        Pending *slot = find_pending(b, &key);
        if (slot == NULL) {
            slot = claim_pending(b);
            if (slot == NULL) return px_raise(VM(b), "RuntimeError", "too many C calls wait to complete");
            SCOPE(b);
            *slot = key;
            Run run = {.b = b, .extension = ext};
            guarded(b, &run, slot);
            finish_call(b, slot);
            px_ran(VM(b));
        }
        TRY(commit_result(b, slot, &m));
    }
    if (b->modules[index] == 0) b->modules[index] = new_handle(b, m);
    *out = m;
    return OK;
}

/* Set the error indicator to the exception instance `exc`. */
static void set_error(Bridge *b, Value exc) { set_value(b, ERROR_SLOT, exc); }

static void set_memory_error(Bridge *b) {
    TEMPS(b);
    set_error(b, px_memory_error(VM(b)));
}

/* Move the exception the guest raised into the error indicator. */
static void raised(Bridge *b) {
    TEMPS(b);
    Value e = px_take_raised(VM(b));
    if (e == NONE) set_memory_error(b); else set_error(b, e);
}

static void fuel_error(Bridge *b) {
    b->fuel_out = true;
    Value e = value_of(b, FUEL_SLOT);
    if (e == NONE) set_memory_error(b); else set_error(b, e);
}

/* Whether guest work that failed with `err` runs again. If not, the error indicator says why. */
static bool guest_retry(Bridge *b, Err err, u32 temps, u32 *tries) {
    b->cx.temps = temps;
    switch (err) {
    case NEED_GC:
        if (*tries == 2) {
            set_memory_error(b);
            return false;
        }
        *tries += 1;
        collect(b);
        return true;
    case RAISE:
        raised(b);
        return false;
    case LIMIT:
        fuel_error(b);
        return false;
    default:
        px_forget_tail(VM(b));
        set_memory_error(b);
        return false;
    }
}

/* Runs the C function that a native C calls asks for. A collection it needs runs in place and the call
 * goes on, where Zig prepares the native again with less fuel and may call C twice. */
static void serve_call(Bridge *b, u32 index, Args a) {
    u32 tries = 0, temps = b->cx.temps;
    Value v = NONE;
    Err err;
    u64 fuel = b->cx.fuel;
    while ((err = call(b, index, a, &v)) == NEED_GC && tries < 2) {
        tries += 1;
        b->cx.temps = temps;
        collect(b);
        b->cx.fuel = fuel;
    }
    if (err == NEED_GC) err = px_throw(VM(b), px_memory_error(VM(b)));
    px_answer(VM(b), err, v);
}

/* Prepare a call of `f` that C may enter: a plain frame or a value. Any other callee runs inside the
 * helper `call`, whose frame is plain. */
static Err prepare_outcome(Bridge *b, Value callee, const Value *args, u32 n, Value kw, int *outcome, Value *out) {
    bool plain = px_is_direct(VM(b), callee);
    for (u32 pass = plain ? 0 : 1; pass < 2; pass++) {
        Value f = callee, tuple[3] = {callee, NONE, kw};
        if (pass == 1) {
            TRY(px_new_tuple(VM(b), args, n, &tuple[1]));
            TRY(helper_value(b, "call", &f));
        }
        const Value *argv = pass == 0 ? args : tuple;
        u32 nests = px_nests(VM(b)), tries = 0;
        Err err;
        for (bool again = false;; again = true) {
            err = px_prepare(VM(b), f, argv, pass == 0 ? n : 3, pass == 0 ? kw : NONE, pass == 0, again, outcome, out);
            if (err == AGAIN) {
                /* The call keeps the answers it holds over the collection. */
                if (tries == 2) {
                    px_unnest(VM(b), nests);
                    return px_throw(VM(b), px_memory_error(VM(b)));
                }
                tries += 1;
                collect(b);
                continue;
            }
            if (err != NEED_HOST) break;
            u32 index, temps = b->cx.temps;
            Args a;
            px_asked(VM(b), &index, &a);
            if (index < ASK_INIT) serve_call(b, index, a); else b->host();
            b->cx.temps = temps;
        }
        /* A native that needs Python runs again inside the helper, as a plain call. */
        if (pass == 0 && err == TAIL_CALL) {
            px_forget_tail(VM(b));
            continue;
        }
        return err;
    }
    unreachable();
}

#define MAX_CALL_ARGS 64

static Err prepare_call(Bridge *b, Object *callable, Object *const *args, size_t n, Object *kwargs, int *outcome, Value *out) {
    if (n > MAX_CALL_ARGS) return px_raise(VM(b), "SystemError", "a C call passes too many arguments");
    Value buf[MAX_CALL_ARGS], f, kw = NONE;
    TRY(from_c(b, callable, &f));
    for (size_t i = 0; i < n; i++) TRY(from_c(b, args[i], &buf[i]));
    if (kwargs != NULL) TRY(from_c(b, kwargs, &kw));
    if (is_ref(kw) && px_kind(VM(b), kw) == G_DICT && px_len(VM(b), kw) == 0) kw = NONE;
    return prepare_outcome(b, f, buf, (u32)n, kw, outcome, out);
}

static Err prepare_helper(Bridge *b, const char *name, Object *const *args, u32 n, int *outcome, Value *out) {
    Value buf[8], f;
    assert(n <= 8);
    for (u32 i = 0; i < n; i++) TRY(from_c(b, args[i], &buf[i]));
    TRY(helper_value(b, name, &f));
    return prepare_outcome(b, f, buf, n, NONE, outcome, out);
}

/* Answers what the innermost nested run asks, from the machine or from C. */
static void serve_ask(Bridge *b) {
    TEMPS(b);
    u32 index;
    Args a;
    px_asked(VM(b), &index, &a);
    if (index == ASK_HOST) return b->host();
    if (index == ASK_COLLECT || index == ASK_PRESS) {
        px_drop_ask(VM(b), false);
        if (index == ASK_COLLECT) collect_for(b); else collect(b);
        return px_spend(VM(b));
    }
    Value v = NONE;
    Err err = index >= ASK_INIT ? import_extension(b, index - ASK_INIT, &v) : call(b, index, a, &v);
    if (err != NEED_GC) return px_answer(VM(b), err, v);
    /* The instruction asks again after the collection, and finds the result C left. */
    bool awaits = awaits_rerun(b);
    px_drop_ask(VM(b), awaits);
    u64 fuel = b->cx.fuel;
    collect_for(b);
    if (awaits) spend_waiting(b, fuel - b->cx.fuel);
    px_spend(VM(b));
}

/* Runs a prepared frame to its return in a nested loop, which never pauses (law X5), and leaves its
 * result in `out`. Returns false with the error indicator set when it raised. */
static bool run_nested(Bridge *b, Value frame, Value *out) {
    int end = px_enter(VM(b), frame, out);
    while (end == END_ASKING) {
        serve_ask(b);
        end = px_resume(VM(b), out);
    }
    switch (end) {
    case END_RETURNED: return true;
    case END_RAISED: return raised(b), false;
    case END_MEMORY: return set_memory_error(b), false;
    default: return fuel_error(b), false;
    }
}

/* Run a prepared frame and leave its result in `RESULT_SLOT`. */
static bool run_frame_value(Bridge *b, Value frame) {
    TEMPS(b);
    Value v;
    if (!run_nested(b, frame, &v)) return false;
    set_value(b, RESULT_SLOT, v);
    return true;
}

/* What a prepared call returns as a new reference, or NULL with the error indicator set. */
static Object *run_outcome(Bridge *b, int outcome, Value v) {
    if (outcome == OUT_NONE) return Py_None;
    if (outcome == OUT_FRAME && !run_nested(b, v, &v)) return NULL;
    return to_c(b, v);
}

/* Call the bridge's Python helper `name` from C, as `call_python` calls a callable. */
static Object *call_helper(Bridge *b, const char *name, Object *const *args, u32 n) {
    TEMPS(b);
    int outcome;
    Value v;
    if (!GUEST(b, prepare_helper(b, name, args, n, &outcome, &v))) return NULL;
    return run_outcome(b, outcome, v);
}

/* Call the helper `name` as `call_helper` does, and leave its result in `RESULT_SLOT` instead of
 * crossing it. Returns false with the error indicator set when it raised. */
static bool call_helper_slot(Bridge *b, const char *name, Object *const *args, u32 n) {
    TEMPS(b);
    int outcome;
    Value v;
    if (!GUEST(b, prepare_helper(b, name, args, n, &outcome, &v))) return false;
    if (outcome == OUT_FRAME) return run_frame_value(b, v);
    set_value(b, RESULT_SLOT, outcome == OUT_VALUE ? v : NONE);
    return true;
}

/* Call a guest callable from C and return a new reference to its result, or NULL with the error
 * indicator set. Python runs in a nested loop that never pauses (law X5). */
static Object *call_python(Bridge *b, Object *callable, Object *const *args, size_t n, Object *kwargs) {
    TEMPS(b);
    int outcome;
    Value v;
    if (!GUEST(b, prepare_call(b, callable, args, n, kwargs, &outcome, &v))) return NULL;
    return run_outcome(b, outcome, v);
}

/* A helper the bridge's Python module defines. */
static Err helper_value(Bridge *b, const char *name, Value *out) {
    Value key;
    TRY(px_intern(VM(b), name, strlen(name), &key));
    TRY(px_dict_get(VM(b), value_of(b, HELPERS_SLOT), key, out));
    if (*out != EMPTY) return OK;
    char text[128];
    snprintf(text, sizeof text, "C API helper %s missing", name);
    return px_raise(VM(b), "SystemError", text);
}

/* The entry points of `pyext.blood`, which holds the bridge's address as 64 bits on every target. */
#define AT(bridge) ((Bridge *)(uintptr_t)(bridge))

/* Makes a bridge in the C heap `buffer`, or returns 0 when the buffer is too small. */
u64 zembed_attach(u8 *buffer, size_t len) {
    size_t skip = -(uintptr_t)buffer & 15;
    if (len < 64 << 10) return 0;
    Heap heap;
    heap_init(&heap, buffer + skip, (len - skip) & ~(size_t)15);
    Bridge *b = heap_alloc(&heap, sizeof *b);
    if (b == NULL) return 0;
    Value *handles = heap_alloc(&heap, 256 * sizeof(Value));
    if (handles == NULL) return 0;
    memset(b, 0, sizeof *b);
    for (u32 i = 0; i < 256; i++) handles[i] = NONE;
    b->heap = heap;
    b->handles = handles;
    b->handle_cap = 256;
    b->handle_top = FIRST_FREE_SLOT;
    return (uintptr_t)b;
}

/* Whether the registry holds the extension `name` at `i`. */
bool zembed_extension(u32 i, const char *name, size_t len) {
    const char *held = zembed_rt_extensions[i].name;
    return i < MAX_EXTENSIONS && held != NULL && strlen(held) == len && memcmp(held, name, len) == 0;
}

/* Answers the machine's question, which lies in the box `vm` now. `host` answers what C and the Python it
 * calls ask the program's host for. */
void zembed_serve(u64 bridge, u64 vm, void (*host)(void)) {
    Bridge *b = AT(bridge);
    b->vm = vm;
    b->host = host;
    b->cx = (Cx){0};
    serve_ask(b);
    b->host = NULL;
}

/* Refuses every C allocation after `n` more, for the simulation. */
void zembed_fail_after(u64 bridge, u64 n) {
    Heap *h = &AT(bridge)->heap;
    h->fail_after = h->allocations + n;
}

/* Checks what the bridge keeps between C calls, for the simulation, and returns 0 or the number of the
 * broken rule. Every mirror has a C reference (law X3) and a handle that names the guest cell of its
 * identity (laws X1 and X2), no C frame is open (law X5), and the C heap stays in its buffer (X7). */
u32 zembed_verify(u64 bridge, u64 vm) {
    Bridge *b = AT(bridge);
    b->vm = vm;
    b->cx = (Cx){0};
    if (b->depth != 0) return 1;
    if (b->heap.top > b->heap.len) return 2;
    if (!heap_verify(&b->heap)) return 3;
    for (u32 i = 0; i < b->mirrors.cap; i++) {
        Slot slot = b->mirrors.slots[i];
        Object *o = (Object *)(uintptr_t)slot.value;
        if (slot.key == 0 || !contains(&b->heap, o)) continue;
        const Header *hd = header(&b->heap, o);
        if (hd->kind != MIRROR) continue;
        if (o->ob_refcnt < 1) return 4;
        if (hd->handle < FIRST_FREE_SLOT || hd->handle >= b->handle_top) return 5;
        if (!is_ref(value_of(b, hd->handle))) return 6;
        if (px_root_identity(VM(b), hd->handle) != slot.key) return 7;
    }
    return 0;
}

/* The objects in the C heap: mirrors, C instances, and the values and containers C built, for the
 * check that a program leaves none behind (law X3). */
u32 zembed_object_count(u64 bridge, u64 *allocations) {
    const Bridge *b = AT(bridge);
    *allocations = b->heap.allocations;
    u32 n = 0, walk = 16;
    for (void *p; (p = step_block(&b->heap, &walk)) != NULL;) {
        u8 kind = header(&b->heap, p)->kind;
        if (kind == MIRROR || kind == INSTANCE || kind == VALUE || kind == PENDING) n += 1;
    }
    return n;
}

/* What the bridge keeps for the guest object of identity `id`, for the protocol model's conformance.
 * Returns 0 when it has no mirror, 1 when the mirror's handle names the object, and 2 when it names
 * another. `out` takes the mirror's count, how many mirrors it references, and their identities. A run may
 * be inside C, so the call's `Cx` stays as it is. */
u32 zembed_mirror(u64 bridge, u64 vm, u32 id, u32 *out, size_t room) {
    Bridge *b = AT(bridge);
    b->vm = vm;
    Object *o = (Object *)(uintptr_t)table_get(&b->mirrors, id);
    if (o == NULL) return 0;
    const Header *hd = header(&b->heap, o);
    assert(hd->kind == MIRROR);
    assert(room >= 2);
    size_t n;
    Object **items = held_items(o, shape_of(hd), &n);
    out[0] = (u32)o->ob_refcnt;
    out[1] = (u32)n;
    for (size_t i = 0; i < n && i + 2 < room; i++) out[i + 2] = px_root_identity(VM(b), header(&b->heap, items[i])->handle);
    return px_root_identity(VM(b), hd->handle) == id ? 1 : 2;
}
