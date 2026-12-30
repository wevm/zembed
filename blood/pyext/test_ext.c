/* The test extension of the Zig bridge, and the registry that src/build/capi.zig writes. */
#include "../../tests/python/capi/ext/_capi_test/_capi_test.c"

const struct { const char *name; PyObject *(*init)(void); } zembed_rt_extensions[] = {
    {"_capi_test", PyInit__capi_test}, {0, 0}};
