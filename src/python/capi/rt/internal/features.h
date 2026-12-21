#ifndef FEATURES_H
#define FEATURES_H
#define weak __attribute__((__weak__))
#define hidden __attribute__((__visibility__("hidden")))
#if !defined(__ELF__) && !defined(__wasm__)
/* Mach-O objects hold no alias attribute, so the alias is a second label on the same code. */
#define weak_alias(old, new) \
	__asm__(".globl _" #new "\n_" #new " = _" #old)
#else
#define weak_alias(old, new) \
	extern __typeof(old) new __attribute__((__weak__, __alias__(#old)))
#endif
#endif
