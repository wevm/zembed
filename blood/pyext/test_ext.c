/* The test extension of the Zig bridge, and the registry that src/build/capi.zig writes. */
#include <stdlib.h>
_Noreturn void zembed_rt_abort(const char *message);
/* The runtime's libc (src/python/capi/rt/libc.c) makes `abort` unwind to the guard. */
#define abort() zembed_rt_abort("abort() called from C or C++ code")
#include "../../tests/python/capi/ext/_capi_test/_capi_test.c"

const struct { const char *name; PyObject *(*init)(void); } zembed_rt_extensions[] = {
    {"_capi_test", PyInit__capi_test}, {0, 0}};
