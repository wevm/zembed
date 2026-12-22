/* The guard the bridge takes before each call into C, which zembed_rt_abort unwinds to.
 *
 * zembed_guard runs body(context) under a jump buffer on its own stack, and keeps the
 * innermost buffer in *slot, the bridge's field, so nested C calls form a chain. An abort
 * longjmps to the innermost buffer: the C frames and the bridge frames above it never
 * resume, and their locals and any references they held are lost. */
#include <setjmp.h>

/* Returns 0 after body returns, or 1 when an abort unwound it. */
int zembed_guard(void (*body)(void *), void *context, void **slot)
{
    jmp_buf env;
    void *outer = *slot;
    if (setjmp(env)) {
        *slot = outer;
        return 1;
    }
    *slot = &env;
    body(context);
    *slot = outer;
    return 0;
}

/* Unwinds to the guard whose jump buffer is env. */
_Noreturn void zembed_guard_unwind(void *env)
{
    longjmp(*(jmp_buf *)env, 1);
}
