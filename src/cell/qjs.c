// A flat C surface over quickjs-ng for src/cell/qjs.zig: integers, pointers, and lengths only,
// so the Zig side declares a handful of externs instead of mirroring JSValue, whose layout
// changes with JS_NAN_BOXING between 64-bit hosts and wasm32. Cell semantics live in
// prelude.js and cell.zig. This file only moves bytes and runs the job queue.

#include <stdint.h>
#include <stdlib.h>
#include <string.h>

#include "quickjs.h"

enum { cell_waiting = 0, cell_done = 1, cell_failed = 2 };

typedef struct ZcCell {
    JSRuntime *rt;
    JSContext *ctx;
    JSValue module;    // the module's evaluation promise
    JSValue exit_mark; // the value exit() throws, uncatchable
    uint64_t checks;   // interrupt handler calls in this cell
    uint64_t max_checks;
    int interrupted;
    int exited; // exit() ran while the module evaluated synchronously
    int state;
    char *report;
    size_t report_len;
} ZcCell;

static int on_interrupt(JSContext *ctx, void *opaque) {
    (void)ctx;
    ZcCell *cell = opaque;
    cell->checks += 1;
    if (cell->max_checks != 0 && cell->checks > cell->max_checks) {
        cell->interrupted = 1;
        return 1;
    }
    return 0;
}

static JSValue js_exit(JSContext *ctx, JSValueConst this_val, int argc, JSValueConst *argv) {
    (void)this_val;
    (void)argc;
    (void)argv;
    ZcCell *cell = JS_GetContextOpaque(ctx);
    JSValue mark = JS_DupValue(ctx, cell->exit_mark);
    JS_SetUncatchableError(ctx, mark);
    return JS_Throw(ctx, mark);
}

static void set_report(ZcCell *cell, const char *bytes, size_t len) {
    free(cell->report);
    cell->report = NULL;
    cell->report_len = 0;
    char *copy = malloc(len + 1);
    if (copy == NULL) return;
    memcpy(copy, bytes, len);
    copy[len] = 0;
    cell->report = copy;
    cell->report_len = len;
}

// The prelude's report of what the cell did before it failed, its output and stored values,
// so a failure keeps them, or an empty object when the prelude cannot report.
static JSValue report_base(JSContext *ctx) {
    JSValue base = JS_UNDEFINED;
    JSValue global = JS_GetGlobalObject(ctx);
    JSValue zc = JS_GetPropertyStr(ctx, global, "__zc");
    if (JS_IsObject(zc)) {
        JSValue report_fn = JS_GetPropertyStr(ctx, zc, "report");
        JSValue report = JS_Call(ctx, report_fn, zc, 0, NULL);
        size_t len = 0;
        const char *bytes = JS_IsString(report) ? JS_ToCStringLen(ctx, &len, report) : NULL;
        if (bytes != NULL) {
            base = JS_ParseJSON(ctx, bytes, len, "<report>");
            JS_FreeCString(ctx, bytes);
        }
        JS_FreeValue(ctx, report);
        JS_FreeValue(ctx, report_fn);
    }
    JS_FreeValue(ctx, zc);
    JS_FreeValue(ctx, global);
    if (!JS_IsObject(base)) {
        JS_FreeValue(ctx, base);
        // A failed call or parse leaves an exception, which must not outlive this report.
        JS_FreeValue(ctx, JS_GetException(ctx));
        base = JS_NewObject(ctx);
    }
    return base;
}

// The exception's text: its stack for an Error that has one, else its string form.
static void report_exception(ZcCell *cell, JSValue exception) {
    JSContext *ctx = cell->ctx;
    const char *text = NULL;
    if (cell->interrupted) {
        static const char budget[] = "{\"error\":\"the cell ran past its step budget\"}";
        set_report(cell, budget, sizeof budget - 1);
        return;
    }
    const char *head = JS_ToCString(ctx, exception);
    JSValue stack = JS_IsError(exception) ? JS_GetPropertyStr(ctx, exception, "stack") : JS_UNDEFINED;
    const char *trace = JS_IsString(stack) ? JS_ToCString(ctx, stack) : NULL;
    char *joined = NULL;
    if (head != NULL && trace != NULL && trace[0] != 0) {
        size_t a = strlen(head), b = strlen(trace);
        joined = malloc(a + 1 + b + 1);
        if (joined != NULL) {
            memcpy(joined, head, a);
            joined[a] = '\n';
            memcpy(joined + a + 1, trace, b + 1);
        }
    }
    JSValue wrap = report_base(ctx);
    text = joined != NULL ? joined : head;
    JS_SetPropertyStr(ctx, wrap, "error", JS_NewString(ctx, text != NULL ? text : "unknown error"));
    free(joined);
    if (head != NULL) JS_FreeCString(ctx, head);
    if (trace != NULL) JS_FreeCString(ctx, trace);
    JS_FreeValue(ctx, stack);
    JSValue json = JS_JSONStringify(ctx, wrap, JS_UNDEFINED, JS_UNDEFINED);
    size_t len = 0;
    const char *bytes = JS_ToCStringLen(ctx, &len, json);
    if (bytes != NULL) {
        set_report(cell, bytes, len);
        JS_FreeCString(ctx, bytes);
    }
    JS_FreeValue(ctx, json);
    JS_FreeValue(ctx, wrap);
}

// Runs every queued job, then settles the cell's state from the module promise and the calls
// the cell still waits on, and writes the report the host reads next.
static int settle(ZcCell *cell) {
    JSContext *ctx = cell->ctx;
    for (;;) {
        JSContext *job_ctx = NULL;
        int ran = JS_ExecutePendingJob(cell->rt, &job_ctx);
        if (ran == 0) break;
        if (ran > 0) continue;
        // An uncatchable error in a job, from exit() or the step budget, unwinds the async
        // module without rejecting its promise, so it surfaces here instead.
        JSValue exception = JS_GetException(ctx);
        if (JS_IsUncatchableError(exception) && JS_IsSameValue(ctx, exception, cell->exit_mark)) {
            JS_FreeValue(ctx, exception);
            cell->exited = 1;
            break;
        }
        report_exception(cell, exception);
        JS_FreeValue(ctx, exception);
        cell->state = cell_failed;
        return cell->state;
    }
    JSPromiseStateEnum promise = cell->exited ? JS_PROMISE_FULFILLED : JS_PromiseState(ctx, cell->module);
    if (promise == JS_PROMISE_REJECTED) {
        JSValue reason = JS_PromiseResult(ctx, cell->module);
        int exited = JS_IsUncatchableError(reason) && JS_IsSameValue(ctx, reason, cell->exit_mark);
        if (!exited) {
            report_exception(cell, reason);
            JS_FreeValue(ctx, reason);
            cell->state = cell_failed;
            return cell->state;
        }
        JS_FreeValue(ctx, reason);
        promise = JS_PROMISE_FULFILLED;
    }
    JSValue global = JS_GetGlobalObject(ctx);
    JSValue zc = JS_GetPropertyStr(ctx, global, "__zc");
    JSValue report_fn = JS_GetPropertyStr(ctx, zc, "report");
    JSValue report = JS_Call(ctx, report_fn, zc, 0, NULL);
    size_t len = 0;
    const char *bytes = JS_ToCStringLen(ctx, &len, report);
    if (bytes != NULL) {
        set_report(cell, bytes, len);
        JS_FreeCString(ctx, bytes);
    }
    JS_FreeValue(ctx, report);
    JS_FreeValue(ctx, report_fn);
    JS_FreeValue(ctx, zc);
    JS_FreeValue(ctx, global);
    /* A cell that awaits a promise nothing settles waits with no calls until its observer
       yields or a `wait` terminates it. */
    cell->state = promise == JS_PROMISE_FULFILLED ? cell_done : cell_waiting;
    return cell->state;
}

ZcCell *zc_cell_new(size_t memory_limit, uint64_t max_checks) {
    ZcCell *cell = calloc(1, sizeof *cell);
    if (cell == NULL) return NULL;
    cell->rt = JS_NewRuntime();
    if (cell->rt == NULL) {
        free(cell);
        return NULL;
    }
    JS_SetMemoryLimit(cell->rt, memory_limit);
    JS_SetInterruptHandler(cell->rt, on_interrupt, cell);
    cell->max_checks = max_checks;
    cell->ctx = JS_NewContext(cell->rt);
    if (cell->ctx == NULL) {
        JS_FreeRuntime(cell->rt);
        free(cell);
        return NULL;
    }
    JS_SetContextOpaque(cell->ctx, cell);
    cell->module = JS_UNDEFINED;
    // `quickjs` marks only Error objects uncatchable.
    cell->exit_mark = JS_NewError(cell->ctx);
    return cell;
}

void zc_cell_free(ZcCell *cell) {
    if (cell == NULL) return;
    free(cell->report);
    JS_FreeValue(cell->ctx, cell->module);
    JS_FreeValue(cell->ctx, cell->exit_mark);
    JS_FreeContext(cell->ctx);
    JS_FreeRuntime(cell->rt);
    free(cell);
}

// Runs the prelude as a script, then the cell as a module, and settles. Returns the state.
int zc_cell_start(ZcCell *cell, const char *prelude, size_t prelude_len, const char *context, size_t context_len, const char *source, size_t source_len) {
    JSContext *ctx = cell->ctx;
    JSValue global = JS_GetGlobalObject(ctx);
    JS_SetPropertyStr(ctx, global, "__zc_exit", JS_NewCFunction(ctx, js_exit, "exit", 0));
    JS_SetPropertyStr(ctx, global, "__zc_context", JS_NewStringLen(ctx, context, context_len));
    JSValue done = JS_Eval(ctx, prelude, prelude_len, "<prelude>", JS_EVAL_TYPE_GLOBAL | JS_EVAL_FLAG_STRICT);
    JSAtom exit_atom = JS_NewAtom(ctx, "__zc_exit"), context_atom = JS_NewAtom(ctx, "__zc_context");
    JS_DeleteProperty(ctx, global, exit_atom, 0);
    JS_DeleteProperty(ctx, global, context_atom, 0);
    JS_FreeAtom(ctx, exit_atom);
    JS_FreeAtom(ctx, context_atom);
    JS_FreeValue(ctx, global);
    if (JS_IsException(done)) {
        JSValue exception = JS_GetException(ctx);
        report_exception(cell, exception);
        JS_FreeValue(ctx, exception);
        cell->state = cell_failed;
        return cell->state;
    }
    JS_FreeValue(ctx, done);
    // JS_Eval reads up to a NUL after the source, and a host's slice may have none.
    char *terminated = js_malloc(ctx, source_len + 1);
    if (!terminated) {
        cell->state = cell_failed;
        return cell->state;
    }
    memcpy(terminated, source, source_len);
    terminated[source_len] = 0;
    cell->module = JS_Eval(ctx, terminated, source_len, "<cell>", JS_EVAL_TYPE_MODULE);
    js_free(ctx, terminated);
    if (JS_IsException(cell->module)) {
        JSValue exception = JS_GetException(ctx);
        cell->module = JS_UNDEFINED;
        int exited = JS_IsUncatchableError(exception) && JS_IsSameValue(ctx, exception, cell->exit_mark);
        if (!exited) {
            report_exception(cell, exception);
            JS_FreeValue(ctx, exception);
            cell->state = cell_failed;
            return cell->state;
        }
        JS_FreeValue(ctx, exception);
        cell->exited = 1;
    }
    return settle(cell);
}

// Settles nested call `id` with a JSON value, as a rejection when `failed`, and settles the cell.
// Returns the state, or -1 when the cell waits on no call with that id or the JSON does not parse.
int zc_cell_resolve(ZcCell *cell, uint32_t id, const char *json, size_t json_len, int failed) {
    JSContext *ctx = cell->ctx;
    char *text = malloc(json_len + 1);
    if (text == NULL) return -1;
    memcpy(text, json, json_len);
    text[json_len] = 0;
    JSValue value = JS_ParseJSON(ctx, text, json_len, "<result>");
    free(text);
    if (JS_IsException(value)) {
        JS_FreeValue(ctx, JS_GetException(ctx));
        return -1;
    }
    JSValue global = JS_GetGlobalObject(ctx);
    JSValue zc = JS_GetPropertyStr(ctx, global, "__zc");
    JSValue resolve_fn = JS_GetPropertyStr(ctx, zc, "resolve");
    JSValue args[3] = { JS_NewUint32(ctx, id), value, JS_NewBool(ctx, failed != 0) };
    JSValue known = JS_Call(ctx, resolve_fn, zc, 3, args);
    int threw = JS_IsException(known);
    int ok = threw ? 0 : JS_ToBool(ctx, known);
    JS_FreeValue(ctx, known);
    JS_FreeValue(ctx, value);
    JS_FreeValue(ctx, resolve_fn);
    JS_FreeValue(ctx, zc);
    JS_FreeValue(ctx, global);
    if (threw) {
        // A timer's callback threw, or called exit(), while it ran inside resolve.
        JSValue exception = JS_GetException(ctx);
        if (JS_IsUncatchableError(exception) && JS_IsSameValue(ctx, exception, cell->exit_mark)) {
            JS_FreeValue(ctx, exception);
            cell->exited = 1;
            return settle(cell);
        }
        report_exception(cell, exception);
        JS_FreeValue(ctx, exception);
        cell->state = cell_failed;
        return cell->state;
    }
    if (ok != 1) return -1;
    return settle(cell);
}

// The report of the last start or resolve: JSON with `calls` and `output`, or with `error`.
// Valid until the next call on the cell.
const char *zc_cell_report(const ZcCell *cell, size_t *len) {
    *len = cell->report_len;
    return cell->report;
}
