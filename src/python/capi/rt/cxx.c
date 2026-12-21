/* What C++ code needs from the C runtime: the image handle, static destructors that never
 * run, and on wasm the tags that C++ exceptions and longjmp throw. */
#include <stddef.h>

void *__dso_handle = &__dso_handle;

/* A cell never unloads the core, so destructors of statics have no moment to run. */
int __cxa_atexit(void (*destructor)(void *), void *argument, void *handle)
{
	(void)destructor;
	(void)argument;
	(void)handle;
	return 0;
}

#if defined(__wasm__)
__asm__(".weak __cpp_exception\n.tagtype __cpp_exception i32\n__cpp_exception:\n");
__asm__(".weak __c_longjmp\n.tagtype __c_longjmp i32\n__c_longjmp:\n");
#endif
