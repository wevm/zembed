/* The C half of the C API bridge (PY-001), from src/python/capi at v0.46.1: one file for each
 * Zig file, with its functions under the same names in snake case. `bridge.c` includes the others,
 * so every function here is static except the C API and the entry points that Blood calls.
 *
 * The machine lies in a box of the Blood half (`pyext.blood`), and C never holds a guest offset. A
 * `Value` carries the bits of an immediate guest value, or names a guest reference by its place in
 * one of two tables that the collector marks and rewrites (laws X1 and X2):
 *
 * - `REF | h`: handle `h`, which lives until `free_handle`.
 * - `REF | TEMP | i`: temporary `i`. The `px_` functions push the references they return, and a C
 *   function that declares `TEMPS` pops the ones it made when it returns.
 *
 * A `px_` function that can fail returns an `Err`, as the Zig function it stands for does. */
#ifndef ZEMBED_BRIDGE_H
#define ZEMBED_BRIDGE_H

#include "Python.h"
#include "structmember.h"
#include "datetime.h"
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include "zembed_rt.h"

typedef uint8_t u8;
typedef uint16_t u16;
typedef uint32_t u32;
typedef uint64_t u64;
typedef int64_t i64;
typedef PyObject Object;
typedef PyTypeObject Type;
typedef Py_ssize_t Ssize;
typedef u64 Value;

/* Whether blocks carry red zones and free blocks a fill pattern: `-Dcapi-check` of the build. */
#ifndef ZEMBED_CAPI_CHECK
#define ZEMBED_CAPI_CHECK 0
#endif
#define checked (ZEMBED_CAPI_CHECK != 0)

/* Ends the process with a message, as Zig's panic does. */
_Noreturn void px_panic(const char *message, size_t len);
_Noreturn static void panic(const char *format, ...);
#undef assert
#define assert(x) ((x) ? (void)0 : panic("%s:%d: %s", __FILE__, __LINE__, #x))
#define unreachable() panic("%s:%d: unreachable", __FILE__, __LINE__)

/* The bits of a guest value (src/python/value.blood). */
#define NONE 0xFFF9000000000000ull
#define NOT_IMPLEMENTED 0xFFF9000000000001ull
#define ELLIPSIS 0xFFF9000000000002ull
#define EMPTY 0xFFF9000000000003ull
#define FALSE_ 0xFFF9100000000000ull
#define TRUE_ 0xFFF9100000000001ull
#define REF 0xFFF9300000000000ull
#define TEMP 0x80000000ull
#define MAX_SMALL 8796093022207ll

static inline bool is_ref(Value v) { return v >> 44 == 0xFFF93; }
static inline bool is_small(Value v) { return v >> 44 == 0xFFF92; }
static inline bool is_float(Value v) { return v >> 48 != 0xFFF9; }
static inline i64 as_small(Value v) { return (i64)(v << 20) >> 20; }
static inline bool fits_small(i64 i) { return i >= -MAX_SMALL - 1 && i <= MAX_SMALL; }
static inline Value small(i64 i) { return 0xFFF9200000000000ull | ((u64)i & 0xFFFFFFFFFFFull); }
static inline Value boolean_value(bool b) { return b ? TRUE_ : FALSE_; }
static inline double as_float(Value v) { double x; memcpy(&x, &v, 8); return x; }
static inline Value float_value(double x) {
    Value v;
    memcpy(&v, &x, 8);
    /* A NaN whose top bits are a tag loses bit 48, as `python.float` clears it. */
    return is_float(v) ? v : v & ~(1ull << 48);
}

/* `python.Kind`, in its order. */
enum GuestKind {
    G_STR, G_BYTES, G_BIGINT, G_RAW, G_ARRAY, G_TUPLE, G_LIST, G_DICT, G_SET, G_FROZENSET, G_FUNCTION,
    G_CODE, G_CELL, G_CLASS, G_INSTANCE, G_METHOD, G_NATIVE, G_MODULE, G_FRAME, G_GENERATOR, G_RANGE,
    G_SLICE, G_ITERATOR, G_PROPERTY, G_STATICMETHOD, G_CLASSMETHOD, G_SUPER, G_COMPLEX, G_EXCEPTION,
    G_BYTEARRAY, G_BOXED, G_MEMORYVIEW, G_VIEW, G_WEAKCELL,
    G_IMMEDIATE = 255,
};

/* Fields of a guest class (`python.K_*`) and its layout bits. */
enum { K_NAME = 0, K_BASES = 2, K_MRO = 3, K_DICT = 4, K_LAYOUT = 5 };
enum { WEAKREFABLE = 1 << 13, IMMUTABLE_CLASS = 1 << 14, DOTTED_NAME = 1 << 15 };

/* Why guest work stopped (`code` in `pyext.blood`). `AGAIN` asks for a collection before `px_prepare`
 * goes on. */
typedef enum { OK, NEED_GC, RAISE, TAIL_CALL, LIMIT, ENTERED, NEED_HOST, AGAIN } Err;

/* What C and the machine share while C runs. C's copy of the fuel is the true one then. */
typedef struct { u64 fuel; u32 temps; u32 pad; } Cx;

/* The outcome of a prepared call. */
enum { OUT_VALUE, OUT_FRAME, OUT_NONE };

/* How a nested run ended or what it waits for (`python.ExtEnd`). */
enum { END_RETURNED, END_RAISED, END_FUEL, END_MEMORY, END_ASKING };

/* heap.c */

/* What a block holds, which the bridge reads to convert a `PyObject *`. */
enum Kind {
    /* Plain C memory: a buffer, or an object a C allocator made before `PyObject_Init`. */
    RAW,
    /* A mirror of a guest object: `handle` names the guest value. */
    MIRROR,
    /* An immutable object with no guest twin, such as an int C created. */
    VALUE,
    /* A tuple, list, bytes or str that C builds, which becomes a guest value when it crosses. */
    PENDING,
    /* An instance of a C type: `handle` names a weak cell of its guest twin, or 0. */
    INSTANCE,
    /* A type C allocated, as `PyType_FromSpec` does: `handle` names its guest class. */
    CTYPE,
    /* Padding before an over-aligned payload: `handle` holds the distance to its block. */
    ALIGNED,
};

typedef struct {
    /* The block's bytes, this header included, a multiple of 16. */
    u32 size;
    /* The size of the block before, or 0 for the first block. */
    u32 prev;
    u32 handle;
    u8 kind;
    u8 flags;
    u8 used;
    u8 pad;
} Header;
_Static_assert(sizeof(Header) == 16, "a block header holds 16 bytes");

/* A flag: the object never dies, as a class mirror does. */
#define IMMORTAL 1
/* A flag: a container's borrowed list holds one reference to the object. */
#define BORROWED 2
/* A flag: `commit` has queued this object's items. */
#define VISITING 4
/* A flag: a container mirror whose items the fill loop has yet to set. */
#define UNFILLED 8

#define EXACT_BINS 64
#define BIN_COUNT (EXACT_BINS + 4 * 22)
#define QUARANTINE_LEN (checked ? 4096 : 1)

typedef struct {
    u8 *bytes;
    size_t len;
    /* Blocks start at 16, so offset 0 means no block. Bytes from `top` on are untouched. */
    u32 top;
    /* The size of the last block below `top`, which a block allocated at `top` records. */
    u32 last;
    u32 bins[BIN_COUNT];
    u64 nonempty[(BIN_COUNT + 63) / 64];
    /* The bytes of blocks in use, headers included. */
    u64 used;
    /* Refuse every allocation after this many, for the simulation. Zero is off. */
    u64 fail_after;
    u64 allocations;
    /* The offsets of the blocks in quarantine, oldest first from `quarantine_head`, as a ring, in
     * checking mode. */
    u32 quarantine[QUARANTINE_LEN];
    u32 quarantine_head;
    u32 quarantine_count;
    /* The bytes of the blocks in quarantine, which stay under a 16th of the buffer. */
    u64 quarantine_bytes;
} Heap;

/* table.c */

typedef struct { u64 key, value; } Slot;
typedef struct {
    Slot *slots;
    /* A power of two, or 0 before the first insert. */
    u32 cap;
    u32 len;
} Table;

/* invoke.c */

enum CallKind { C_FUNCTION, C_GETTER, C_SETTER, C_MEMBER_GET, C_MEMBER_SET, C_NEW, C_INIT, C_FINALIZE, C_SLOT };

/* The type slots guest dunders call, each with its C signature. */
enum SlotKind {
    /* `f(self)` returning an object: `tp_repr`, `tp_str`, `tp_iter`, `nb_negative` and kin. */
    S_UNARY,
    /* `tp_iternext`: NULL with no exception set ends the iteration. */
    S_NEXT, S_HASH, S_CALL, S_RICHCOMPARE, S_LENGTH,
    /* `f(self, other)` returning an object: `mp_subscript`, `nb_add` and kin. */
    S_BINARY,
    /* A reflected operator: `f(other, self)`. */
    S_BINARY_R, S_TERNARY, S_TERNARY_R,
    /* `sq_item` with a guest index, made positive by `sq_length` as CPython's wrapper does. */
    S_ITEM, S_SETITEM, S_DELITEM, S_SET_SEQ_ITEM, S_DEL_SEQ_ITEM, S_CONTAINS, S_INQUIRY, S_SETATTR,
    S_DELATTR, S_DESCR_GET, S_DESCR_SET, S_DESCR_DELETE,
    /* `bf_getbuffer` behind `__buffer__`: the bridge's export returns a memoryview. */
    S_BUFFER,
    /* `bf_releasebuffer` behind `__release_buffer__`, which releases that memoryview's export. */
    S_RELEASE_BUFFER,
};

/* A C function or slot that guest code calls through a native cell. */
typedef struct {
    u8 kind;
    u8 slot;
    /* A rich comparison's operator. */
    int op;
    int flags;
    void *func;
    /* The type that defines the callable, or NULL for a module function. */
    Type *ty;
    /* A getset's closure or a member's definition. */
    void *data;
    /* The second function of a slot that needs two, such as `sq_length` for `sq_item`. */
    void *aux;
    /* The definition C registered, a `PyMethodDef` or a `PyGetSetDef`, which the mirror of the
     * function or descriptor lends C. */
    void *def;
    const char *name;
} Callable;

/* What C returned: an object, or an integer for the slots that return one. `err` marks a failure by
 * the slot's convention. */
typedef struct { Object *obj; Ssize integer; bool is_int; bool err; } Ret;

#define MAX_OWNED 8
#define INLINE_ARGS 16

/* The arguments of one C call, as mirrors the bridge owns until the call returns. */
typedef struct {
    Object *self;
    /* The arguments tuple, or the single argument of `METH_O` and of slots. */
    Object *args;
    Object *kwargs;
    /* A slot's second argument, such as the value of `__setitem__`. */
    Object *extra;
    Ssize index;
    Object *vec[INLINE_ARGS];
    Object **heap_vec;
    size_t nargs;
    Object *kwnames;
    /* The identity of the twin whose finalizer runs. */
    u32 twin;
    Object *owned[MAX_OWNED];
    u32 owned_len;
} Frame;

/* The guest arguments of a C call: temporaries from `base` on, in the order the receiver, the
 * positional values, the names and the values of the keywords. */
typedef struct { u32 base; u32 count; u32 names; u32 pad; } Args;

/* cycles.c */

typedef struct {
    Object **tracked;
    Object **work;
    u32 len;
    u32 top;
    /* A pass runs, from `begin` until `end` returns, so a collection inside it skips one. */
    bool active;
} State;

/* hooks.c */

/* The files C may hold open at once. One more open returns `EMFILE`. */
#define MAX_OPEN 16
/* The longest abort message the guest's `SystemError` carries. */
#define MAX_MESSAGE 240

/* One open file: its absolute path in the C heap, its offset and its O_ flags. */
typedef struct { u8 *path; u32 path_len; u32 flags; u64 offset; } Open;

/* datetime.c */

#define MAX_FIELDS 9
/* The type mirrors of the four classes, once they exist, and the value cell of each slot. */
typedef struct { Type *types[4]; u32 cells[4][MAX_FIELDS]; } Classes;

/* bridge.c */

/* Handles the bridge reserves: the value a nested run returned, the error indicator, the dict of the
 * bridge's Python helpers, and the exception C receives when the fuel runs out inside it. */
enum { RESULT_SLOT = 1, ERROR_SLOT, HELPERS_SLOT, FUEL_SLOT, FIRST_FREE_SLOT };
/* The deepest nesting of C frames, each of which holds a stretch of the native stack. */
#define MAX_DEPTH 48
/* Results of C calls that wait for their instruction to rerun. */
#define MAX_PENDING 64
/* Extensions one build may register. */
#define MAX_EXTENSIONS 64

/* A C call's result, kept until its instruction completes (law X4). The key is the frame's identity,
 * its program counter, the callable and the fuel at entry, which a rerun restores and any later
 * execution of the instruction has spent. */
typedef struct {
    u32 frame, pc, callable;
    bool used;
    /* The guest value of the result, in a handle, once converted. */
    bool consumed;
    bool limit;
    /* The C code called `zembed_rt_abort`, whose message `Bridge.abort_message` holds. */
    bool aborted;
    u64 fuel;
    Ret result;
    u32 value, exc;
    u64 fuel_after;
    u64 age;
} Pending;

typedef struct Bridge {
    /* The box that holds the machine. */
    u64 vm;
    /* Answers the machine's question that only the program's host can. */
    void (*host)(void);
    Cx cx;
    Heap heap;
    /* What each handle holds: an immediate's bits, or `REF | h` for a reference, which the machine's
     * own table roots. A free handle holds the next free one as a small int. */
    Value *handles;
    u32 handle_cap;
    u32 free_handle;
    u32 handle_top;
    /* Guest identities to mirrors, C types and the C instances of twins. */
    Table mirrors;
    /* Addresses outside the C heap (static types and objects) to the handles of their guest
     * values. */
    Table foreign;
    Callable *callables;
    u32 callable_len, callable_cap;
    Pending pending[MAX_PENDING];
    u64 pending_age;
    /* Handles of the modules each extension's init returned, or 0. */
    u32 modules[MAX_EXTENSIONS];
    bool started;
    /* The mirror of the machine's MemoryError, made at the start as CPython makes one. C that takes the
     * exception it saw set never reads NULL, so this one stands in when the C heap has no room for it. */
    Object *last_error;
    /* C frames on the native stack (law X5). */
    u32 depth;
    /* The fuel ran out inside C, so the instruction that called C ends the run. */
    bool fuel_out;
    /* The C heap's bytes in use when the last full collection began, which `press` measures growth
     * from. */
    u64 pressure_base;
    /* A full collection deferred finalizers since the last one began. */
    bool deferred;
    /* The arrays of the cycle pass while a full collection runs it. */
    State cycles;
    /* The files C opened through the runtime (hooks.c). */
    Open files[MAX_OPEN];
    /* The jump buffer of the innermost guard, which `zembed_rt_abort` unwinds to. */
    void *guard;
    /* The message of the last abort, which its call raises as `SystemError`. */
    char abort_message[MAX_MESSAGE];
    u32 abort_len;
    /* The datetime classes' type mirrors and slot cells (datetime.c). */
    Classes datetime;
} Bridge;

/* The guest's half: `pyext.blood`. Each takes the machine's box and the shared context, which the
 * macro `VM` passes. */
#define VM(b) (b)->vm, &(b)->cx
#include "px.h"

/* The bridge of the machine whose C code runs on this thread. Every entry from the interpreter into C
 * sets it, and C reaches its machine only through it. */
static _Thread_local Bridge *current;

/* Make `b` current for a stretch of C, and restore the previous one after. */
typedef struct { Bridge *prev; } Scope;
static inline void leave_scope(Scope *s) { current = s->prev; }
static inline Scope enter_scope(Bridge *b) {
    Scope s = {current};
    current = b;
    return s;
}
#define SCOPE(b) __attribute__((cleanup(leave_scope), unused)) Scope scope_ = enter_scope(b)

/* Pops the temporaries a function made when it returns. */
typedef struct { Bridge *b; u32 top; } Temps;
static inline void pop_temps(Temps *t) { t->b->cx.temps = t->top; }
#define TEMPS(b) __attribute__((cleanup(pop_temps), unused)) Temps temps_ = {(b), (b)->cx.temps}

/* A reference that its block drops, as Zig's `defer convert.decref(o)`. */
static void decref(Object *o);
static inline void drop_object(Object **o) { if (*o) decref(*o); }
#define OWNED __attribute__((cleanup(drop_object))) Object *

/* Returns the error of guest work that failed, as Zig's `try`. */
#define TRY(x) do { Err err_ = (x); if (err_ != OK) return err_; } while (0)

/* heap.c */
static void heap_init(Heap *h, u8 *buffer, size_t len);
static bool contains(const Heap *h, const void *p);
static Header *header(const Heap *h, const void *p);
static void *heap_alloc(Heap *h, size_t n);
static void *alloc_aligned(Heap *h, size_t n, size_t alignment);
static void *heap_realloc(Heap *h, void *p, size_t n);
static void heap_free(Heap *h, void *p);
static void sweep(const Heap *h);
static void *step_block(const Heap *h, u32 *walk);
static bool heap_verify(const Heap *h);

/* table.c */
static u64 table_get(const Table *t, u64 key);
static bool table_put(Table *t, Heap *heap, u64 key, u64 value);
static void table_remove(Table *t, u64 key);

/* bridge.c */
static Bridge *running(void);
static Bridge *get(void);
static Value value_of(const Bridge *b, u32 h);
static void set_value(Bridge *b, u32 h, Value v);
static Value take_value(Bridge *b, u32 h);
static u32 new_handle(Bridge *b, Value v);
static void free_handle(Bridge *b, u32 h);
static void collect(Bridge *b);
static void charge(Bridge *b, u64 n);
static u32 add_callable(Bridge *b, Callable c);
static void set_error(Bridge *b, Value exc);
static void set_memory_error(Bridge *b);
static bool guest_retry(Bridge *b, Err err, u32 temps, u32 *tries);
static Object *call_helper(Bridge *b, const char *name, Object *const *args, u32 n);
static bool call_helper_slot(Bridge *b, const char *name, Object *const *args, u32 n);
static Object *call_python(Bridge *b, Object *callable, Object *const *args, size_t n, Object *kwargs);
static Err prepare_outcome(Bridge *b, Value callee, const Value *args, u32 n, Value kw, int *outcome, Value *out);
static Err helper_value(Bridge *b, const char *name, Value *out);
static bool run_frame_value(Bridge *b, Value frame);
static void serve_ask(Bridge *b);

/* Runs the guest work `x`, an `Err`, inside C. A collection it needs runs in place and the work
 * repeats, since C holds only handles and mirrors. An exception moves to the error indicator, and the
 * macro is then false. */
#define GUEST(b, x) ({ \
    u32 tries_ = 0, temps_at_ = (b)->cx.temps; \
    Err guest_; \
    while ((guest_ = (x)) != OK && guest_retry((b), guest_, temps_at_, &tries_)) {} \
    guest_ == OK; })

/* Calls a helper of helpers.py with the objects given. */
#define HELPER(b, name, ...) ({ \
    Object *helper_args_[] = {__VA_ARGS__}; \
    call_helper((b), (name), helper_args_, sizeof helper_args_ / sizeof *helper_args_); })

/* convert.c */
enum Shape { PLAIN, SHAPE_TUPLE, SHAPE_LIST, SHAPE_DICT, SHAPE_MODULE, SHAPE_NATIVE, SHAPE_BYTEARRAY };
/* The fields a dict mirror keeps after its `PyDictObject`: the values it lent C through
 * `PyDict_GetItem`, each holding one reference until the dict mirror dies. */
typedef struct { Object **lent; u32 lent_len, lent_cap; } DictExtra;
/* The fields a module mirror keeps after its `PyObject`: its definition and its state. */
typedef struct { PyModuleDef *def; void *state; } ModuleExtra;

static enum Shape shape_of(const Header *hd);
static DictExtra *dict_extra(Object *o);
static ModuleExtra *module_extra(Object *o);
static bool is_immortal(const Object *o);
static void incref(Object *o);
static void dealloc(Object *o);
static Object *new_object(Bridge *b, size_t size, Type *ty, enum Kind kind);
static Object *to_c(Bridge *b, Value v);
static Object *no_memory(Bridge *b);
static Object *new_tuple(Bridge *b, u32 n, Type *ty, enum Kind kind);
static size_t tuple_len(Object *o);
static Object **tuple_items(Object *o);
static Object *new_list(Bridge *b, u32 n, Type *ty, enum Kind kind);
static size_t list_len(Object *o);
static Object **list_items(Object *o);
static bool sync_list(Bridge *b, Object *o);
static bool sync_byte_array(Bridge *b, Object *o);
static Object *new_long(Bridge *b, i64 i);
static Object *long_from_u64(Bridge *b, u64 mag, bool negative, Type *ty, enum Kind kind);
static Object *new_float(Bridge *b, double x);
static Object *new_bytes(Bridge *b, size_t n, Type *ty, enum Kind kind);
static char *bytes_data(Object *o);
static Object *str_mirror(Bridge *b, const u8 *bytes, size_t len, u32 chars, Type *ty);
static Object *new_str(Bridge *b, size_t chars, u32 max, size_t utf8_len, Type *ty, enum Kind kind);
static u32 str_kind(Object *o);
static void *str_data(Object *o);
static u32 str_char(Object *o, size_t i);
static size_t str_len(Object *o);
static void decode_into(Object *o, const u8 *bytes, size_t len, u32 chars);
static bool fill_str(Bridge *b, Object *o, Object *holder);
static Err from_c(Bridge *b, Object *o, Value *out);
static Err bind_twin(Bridge *b, Object *o, Value obj);
static void dealloc_mirror(Bridge *b, Object *o);
static bool lend(Bridge *b, Object *d, Object *item);
static Err memory_error(Bridge *b);

/* types.c */
static Err types_start(Bridge *b);
static bool class_value(Bridge *b, Type *ty, Value *out);
static Err class_of_ready(Bridge *b, Type *ty, Value *out);
static bool is_c_type(Bridge *b, Type *ty);
static Type *type_of(Bridge *b, Value cls);
static int ready(Bridge *b, Type *ty);
static const char *short_name(const char *full);

/* invoke.c */
static Err invoke_prepare(Bridge *b, const Callable *c, Args a, Frame *f);
static void invoke_release(Bridge *b, Frame *f);
static Ret invoke_run(Bridge *b, const Callable *c, Frame *f);
static bool failed(Ret r);
static Err to_guest(Bridge *b, u32 k, Ret r, Value *out);

/* cycles.c */
static bool cycles_begin(Bridge *b);
static void cycles_mark(Bridge *b);
static void keep_twins(Bridge *b);
static void cycles_end(Bridge *b);

/* datetime.c */
static void datetime_register(Bridge *b, Type *t, Value cls);
static int datetime_kind(const Bridge *b, Type *ty);
static Object *datetime_mirror(Bridge *b, Value v, Type *ty, int kind);

/* api.c */
static Bridge *enter(void);
static void raise_msg(Bridge *b, const char *cls, const char *msg);
static void raise_fmt(Bridge *b, const char *cls, const char *format, ...);
static bool guest_value(Bridge *b, Object *o, Value *out);
static Object *init_module(Bridge *b, const struct zembed_rt_extension *ext);
static int register_doc(Bridge *b, const char *owner, const char *name, const char *doc);
static Object *member_get(Bridge *b, Object *o, const PyMemberDef *m);
static int member_set(Bridge *b, Object *o, const PyMemberDef *m, Object *v);
static void drop_twin(Bridge *b, Object *o, u32 twin);

/* api_buffer.c */
static bool has_bytes_layout(Object *o);

/* api_object.c */
static Object *helper(const char *name, Object *const *args, u32 n);
static int helper_bool(const char *name, Object *const *args, u32 n);
static int helper_void(const char *name, Object *const *args, u32 n);
#define LIST_(...) (Object *[]){__VA_ARGS__}, sizeof((Object *[]){__VA_ARGS__}) / sizeof(Object *)
#define HELP(name, ...) helper((name), LIST_(__VA_ARGS__))
#define HELP_BOOL(name, ...) helper_bool((name), LIST_(__VA_ARGS__))
#define HELP_VOID(name, ...) helper_void((name), LIST_(__VA_ARGS__))

#endif
