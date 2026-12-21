/* setjmp and longjmp. On wasm the compiler lowers both to __wasm_setjmp and __wasm_longjmp,
 * which Zig's copy of wasi-libc defines. Natively they save and restore the callee-saved
 * registers, as musl's assembly does, written as naked functions so ELF and Mach-O share
 * one source. */
#include <setjmp.h>

#if defined(__x86_64__)

__attribute__((naked)) int setjmp(jmp_buf env)
{
	__asm__(
		"mov %rbx, (%rdi)\n"
		"mov %rbp, 8(%rdi)\n"
		"mov %r12, 16(%rdi)\n"
		"mov %r13, 24(%rdi)\n"
		"mov %r14, 32(%rdi)\n"
		"mov %r15, 40(%rdi)\n"
		"lea 8(%rsp), %rdx\n"
		"mov %rdx, 48(%rdi)\n"
		"mov (%rsp), %rdx\n"
		"mov %rdx, 56(%rdi)\n"
		"xor %eax, %eax\n"
		"ret\n");
}

__attribute__((naked)) _Noreturn void longjmp(jmp_buf env, int value)
{
	__asm__(
		"xor %eax, %eax\n"
		"cmp $1, %esi\n"
		"adc %esi, %eax\n"
		"mov (%rdi), %rbx\n"
		"mov 8(%rdi), %rbp\n"
		"mov 16(%rdi), %r12\n"
		"mov 24(%rdi), %r13\n"
		"mov 32(%rdi), %r14\n"
		"mov 40(%rdi), %r15\n"
		"mov 48(%rdi), %rsp\n"
		"jmp *56(%rdi)\n");
}

#elif defined(__aarch64__)

__attribute__((naked)) int setjmp(jmp_buf env)
{
	__asm__(
		"stp x19, x20, [x0, #0]\n"
		"stp x21, x22, [x0, #16]\n"
		"stp x23, x24, [x0, #32]\n"
		"stp x25, x26, [x0, #48]\n"
		"stp x27, x28, [x0, #64]\n"
		"stp x29, x30, [x0, #80]\n"
		"mov x2, sp\n"
		"str x2, [x0, #104]\n"
		"stp d8, d9, [x0, #112]\n"
		"stp d10, d11, [x0, #128]\n"
		"stp d12, d13, [x0, #144]\n"
		"stp d14, d15, [x0, #160]\n"
		"mov x0, #0\n"
		"ret\n");
}

__attribute__((naked)) _Noreturn void longjmp(jmp_buf env, int value)
{
	__asm__(
		"ldp x19, x20, [x0, #0]\n"
		"ldp x21, x22, [x0, #16]\n"
		"ldp x23, x24, [x0, #32]\n"
		"ldp x25, x26, [x0, #48]\n"
		"ldp x27, x28, [x0, #64]\n"
		"ldp x29, x30, [x0, #80]\n"
		"ldr x2, [x0, #104]\n"
		"mov sp, x2\n"
		"ldp d8, d9, [x0, #112]\n"
		"ldp d10, d11, [x0, #128]\n"
		"ldp d12, d13, [x0, #144]\n"
		"ldp d14, d15, [x0, #160]\n"
		"cmp w1, 0\n"
		"csinc w0, w1, wzr, ne\n"
		"br x30\n");
}

#elif !defined(__wasm__)
#error "setjmp has no implementation for this architecture"
#endif
