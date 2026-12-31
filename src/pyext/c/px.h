/* The guest's half of the bridge, which `pyext.blood` exports. Each function takes the machine's box and
 * the shared context, which the macro `VM` passes, and a slice is a pointer and a length. The
 * inline functions at the end take C strings. */
#ifndef ZEMBED_PX_H
#define ZEMBED_PX_H

#define GUEST_ARGS u64 vm, Cx *cx

/* Values. */
Value px_dup(GUEST_ARGS, Value v);
Value px_temp(GUEST_ARGS, u32 i);
u32 px_identity(GUEST_ARGS, Value v, u32 *kind);
u32 px_kind(GUEST_ARGS, Value v);
Value px_class_of(GUEST_ARGS, Value v);
Value px_field(GUEST_ARGS, Value v, u32 i);
Value px_cell(GUEST_ARGS, Value v, u32 cell);
u32 px_len(GUEST_ARGS, Value v);
void px_items(GUEST_ARGS, Value v, u32 from, Value *out, size_t count);
u32 px_text(GUEST_ARGS, Value v, u8 *out, size_t len, u32 *chars);
u32 px_max_char(GUEST_ARGS, Value v);
u32 px_digits(GUEST_ARGS, Value v, u32 *out, size_t count, u32 *negative);
bool px_to_i64(GUEST_ARGS, Value v, i64 *out);
bool px_same(GUEST_ARGS, Value x, Value y);
bool px_is_str(GUEST_ARGS, Value v);
bool px_is_exception(GUEST_ARGS, Value v);
bool px_finalized(GUEST_ARGS, Value v);
u32 px_dict_entry(GUEST_ARGS, Value d, u32 pos, Value *key, Value *value);
Value px_module_dict(GUEST_ARGS, Value m);
u32 px_module_name(GUEST_ARGS, Value m, u8 *out, size_t len);
u32 px_type_name(GUEST_ARGS, Value v, u8 *out, size_t len);
u32 px_native_index(GUEST_ARGS, Value f);

/* Classes. */
bool px_is_class(GUEST_ARGS, Value v);
bool px_is_builtin(GUEST_ARGS, Value cls, const char *name, size_t len);
bool px_is_subclass(GUEST_ARGS, Value cls, Value base);
bool px_is_instance(GUEST_ARGS, Value v, Value cls);
bool px_matches(GUEST_ARGS, Value given, Value exc);
bool px_has_dunder(GUEST_ARGS, Value cls, const char *name, size_t len);
u32 px_layout_kind(GUEST_ARGS, Value cls);
bool px_is_datetime(GUEST_ARGS, Value cls, const char *name, size_t len);
u32 px_slot_cell(GUEST_ARGS, Value cls, const char *name, size_t len);
Err px_binding(GUEST_ARGS, const char *name, size_t len, Value *out);
void px_own_class(GUEST_ARGS, Value cls, u32 bits, u64 ty, u32 handle);

/* New values. */
Err px_from_i64(GUEST_ARGS, i64 i, Value *out);
Err px_new_big(GUEST_ARGS, const u32 *digits, size_t count, bool negative, Value *out);
Err px_new_complex(GUEST_ARGS, double re, double im, Value *out);
Err px_new_str(GUEST_ARGS, const char *text, size_t len, u32 chars, Value *out);
Err px_intern(GUEST_ARGS, const char *text, size_t len, Value *out);
Err px_new_bytes(GUEST_ARGS, const char *data, size_t len, Value *out);
Err px_new_tuple(GUEST_ARGS, const Value *items, size_t count, Value *out);
Err px_new_list(GUEST_ARGS, const Value *items, size_t count, Value *out);
Err px_new_dict(GUEST_ARGS, u32 capacity, Value *out);
Err px_dict_get(GUEST_ARGS, Value d, Value key, Value *out);
Err px_dict_set(GUEST_ARGS, Value d, Value key, Value value);
Err px_frozenset_add(GUEST_ARGS, Value set, Value key);
Err px_ensure_dict(GUEST_ARGS, Value v, Value *out);
Err px_new_instance(GUEST_ARGS, Value cls, Value *out);
Err px_box_as(GUEST_ARGS, Value cls, Value payload, Value *out);
Err px_new_weak(GUEST_ARGS, Value v, Value *out);
Err px_native_cell(GUEST_ARGS, u32 index, const char *name, size_t len, bool method, Value self, Value *out);
Err px_wrap(GUEST_ARGS, bool is_static, Value inner, Value *out);
Err px_property(GUEST_ARGS, Value get_, Value set, const char *name, size_t len, Value *out);
void px_callable(GUEST_ARGS, const char *name, size_t len, u64 ty);
Err pxn_module(GUEST_ARGS, const char *name, size_t len, const char *doc, size_t doc_len, bool has_doc, Value *out);
Err px_module_frame(GUEST_ARGS, const u8 *source, size_t len, Value *globals, Value *frame);

/* Exceptions. */
Err pxn_raise(GUEST_ARGS, const char *cls, size_t cls_len, const char *msg, size_t len);
Err pxn_exception(GUEST_ARGS, const char *cls, size_t cls_len, const char *msg, size_t len, Value *out);
Err px_stop_iteration(GUEST_ARGS);
Err px_throw(GUEST_ARGS, Value e);
Value px_take_raised(GUEST_ARGS);
Value px_memory_error(GUEST_ARGS);
Value px_handled(GUEST_ARGS);
void px_set_handled(GUEST_ARGS, Value e);
Err px_add_traceback(GUEST_ARGS, Value e, Value frame);

/* Handles, twins and collections. */
void px_set_roots(GUEST_ARGS, u32 count);
void px_set_root(GUEST_ARGS, u32 h, Value v);
u32 px_root_identity(GUEST_ARGS, u32 h);
void px_unroot(GUEST_ARGS, u32 h);
void px_reroot(GUEST_ARGS, u32 h);
Value px_live_twin(GUEST_ARGS, Value weak);
u32 px_twin(GUEST_ARGS, Value v, bool on);
bool px_has_twin(GUEST_ARGS, u32 h);
void px_mark(GUEST_ARGS, u32 h, bool twin);
bool px_is_marked(GUEST_ARGS, u32 h, bool twin);
bool px_finalize_twin(GUEST_ARGS, u32 h);
void px_drain(GUEST_ARGS);
bool px_start_collect(GUEST_ARGS);
void px_mark_roots(GUEST_ARGS, bool minor);
void px_move_cells(GUEST_ARGS, bool minor);
bool px_settle(GUEST_ARGS, bool minor);
void px_end_collect(GUEST_ARGS);
void px_collected(GUEST_ARGS);
u64 px_epoch(GUEST_ARGS);
u32 px_finalizers(GUEST_ARGS, bool *deferred);
void px_press(GUEST_ARGS);

/* The run. */
void px_frame_key(GUEST_ARGS, u32 *frame, u32 *pc);
bool px_on_chain(GUEST_ARGS, u32 frame, u32 pc);
bool px_is_direct(GUEST_ARGS, Value f);
Err px_prepare(GUEST_ARGS, Value f, const Value *args, size_t n, Value kw, bool direct, bool again, int *outcome, Value *out);
void px_forget_tail(GUEST_ARGS);
int px_enter(GUEST_ARGS, Value frame, Value *out);
int px_resume(GUEST_ARGS, Value *out);
u32 px_nests(GUEST_ARGS);
void px_unnest(GUEST_ARGS, u32 count);
void px_asked(GUEST_ARGS, u32 *index, Args *args);
void px_ran(GUEST_ARGS);
void px_answer(GUEST_ARGS, Err err, Value v);
void px_drop_ask(GUEST_ARGS, bool awaits);
void px_spend(GUEST_ARGS);

/* The host (`host.blood`). */
i64 px_ticks(GUEST_ARGS);
u32 px_cwd(GUEST_ARGS, u8 *out, size_t len);
u32 px_stdin(GUEST_ARGS, u8 *out, size_t len);
int px_write(GUEST_ARGS, u32 fd, const u8 *data, size_t len);
/* What the C runtime asks the host for. */
enum { ASK_READ, ASK_STAT, ASK_CREATE, ASK_CLOCK };
bool px_ask(GUEST_ARGS, u32 op, const u8 *path, size_t len, u64 a, u64 b);
bool px_ask_write(GUEST_ARGS, const u8 *path, size_t len, u64 from, const u8 *data, size_t size);
bool px_writes_at(GUEST_ARGS);
int px_reply(GUEST_ARGS);
i64 px_reply_value(GUEST_ARGS, u32 *directory);
u32 px_reply_bytes(GUEST_ARGS, u64 from, u8 *out, size_t len);

static inline Err px_raise(GUEST_ARGS, const char *cls, const char *msg) {
    return pxn_raise(vm, cx, cls, strlen(cls), msg, strlen(msg));
}
static inline Err px_new_exception(GUEST_ARGS, const char *cls, const char *msg, Value *out) {
    return pxn_exception(vm, cx, cls, strlen(cls), msg, strlen(msg), out);
}
static inline Err px_new_module(GUEST_ARGS, const char *name, const char *doc, Value *out) {
    return pxn_module(vm, cx, name, strlen(name), doc, doc != NULL ? strlen(doc) : 0, doc != NULL, out);
}

#endif
