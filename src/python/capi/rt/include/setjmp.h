#ifndef _SETJMP_H
#define _SETJMP_H
#ifdef __cplusplus
extern "C" {
#endif
/* Room for aarch64's callee-saved registers, the largest set a target saves. */
typedef unsigned long long jmp_buf[22];
__attribute__((__returns_twice__)) int setjmp(jmp_buf);
_Noreturn void longjmp(jmp_buf, int);
#define _setjmp setjmp
#define _longjmp longjmp
#ifdef __cplusplus
}
#endif
#endif
