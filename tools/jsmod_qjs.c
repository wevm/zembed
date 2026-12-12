// quickjs-ng's side of `zig build jsmod` (tools/jsmod.zig): runs a module graph whose sources
// the Zig side supplies by name, with quickjs-ng's own module loader and name normalization,
// and returns what the graph printed. Integers, pointers, and lengths cross, as in
// src/cell/qjs.c.

#include <stdlib.h>
#include <string.h>

#include "quickjs.h"

typedef const char *(*jsmod_load_fn)(void *ctx, const char *name, size_t *len);

typedef struct Host {
    jsmod_load_fn load;
    void *ctx;
} Host;

static JSValue eval_text(JSContext *ctx, const char *src, size_t len, const char *name, int flags) {
    // JS_Eval reads up to a NUL after the source.
    char *buf = malloc(len + 1);
    if (buf == NULL) return JS_ThrowOutOfMemory(ctx);
    memcpy(buf, src, len);
    buf[len] = 0;
    JSValue v = JS_Eval(ctx, buf, len, name, flags);
    free(buf);
    return v;
}

static JSModuleDef *load_module(JSContext *ctx, const char *name, void *opaque) {
    Host *host = opaque;
    size_t len = 0;
    const char *src = host->load(host->ctx, name, &len);
    if (src == NULL) {
        JS_ThrowReferenceError(ctx, "could not load module '%s'", name);
        return NULL;
    }
    JSValue v = eval_text(ctx, src, len, name, JS_EVAL_TYPE_MODULE | JS_EVAL_FLAG_COMPILE_ONLY);
    if (JS_IsException(v)) return NULL;
    JSModuleDef *m = JS_VALUE_GET_PTR(v);
    JS_FreeValue(ctx, v);
    return m;
}

static void call_global(JSContext *ctx, const char *fn, JSValue arg) {
    JSValue global = JS_GetGlobalObject(ctx);
    JSValue f = JS_GetPropertyStr(ctx, global, fn);
    JSValue r = JS_Call(ctx, f, JS_UNDEFINED, 1, &arg);
    JS_FreeValue(ctx, r);
    JS_FreeValue(ctx, f);
    JS_FreeValue(ctx, global);
}

// Runs `prelude` as a script, then module `main.js`, then every job. Writes what the graph
// printed to `out`, cut to `cap` bytes, and returns its length.
size_t jsmod_qjs_run(jsmod_load_fn load, void *load_ctx, const char *prelude, size_t prelude_len, char *out, size_t cap) {
    Host host = {.load = load, .ctx = load_ctx};
    JSRuntime *rt = JS_NewRuntime();
    JSContext *ctx = JS_NewContext(rt);
    JS_SetModuleLoaderFunc(rt, NULL, load_module, &host);
    JS_FreeValue(ctx, eval_text(ctx, prelude, prelude_len, "<prelude>", JS_EVAL_TYPE_GLOBAL | JS_EVAL_FLAG_STRICT));
    size_t len = 0;
    const char *src = load(load_ctx, "main.js", &len);
    JSValue promise = eval_text(ctx, src, len, "main.js", JS_EVAL_TYPE_MODULE);
    if (JS_IsException(promise)) {
        JSValue e = JS_GetException(ctx);
        call_global(ctx, "__threw", e);
        JS_FreeValue(ctx, e);
    } else call_global(ctx, "__watch", promise);
    JS_FreeValue(ctx, promise);
    JSContext *job_ctx;
    while (JS_ExecutePendingJob(rt, &job_ctx) > 0) {
    }
    JSValue printed = eval_text(ctx, "__out.join('\\n')", 16, "<out>", JS_EVAL_TYPE_GLOBAL);
    size_t n = 0;
    const char *s = JS_ToCStringLen(ctx, &n, printed);
    if (s != NULL) {
        if (n > cap) n = cap;
        memcpy(out, s, n);
        JS_FreeCString(ctx, s);
    }
    JS_FreeValue(ctx, printed);
    JS_FreeContext(ctx);
    JS_FreeRuntime(rt);
    return n;
}
