#ifndef _FENV_H
#define _FENV_H
/* A cell has one rounding mode and no floating-point exception flags. */
#define FE_ALL_EXCEPT 0
#define FE_TONEAREST 0
typedef unsigned long fexcept_t;
typedef struct { unsigned long __cw; } fenv_t;
#define FE_DFL_ENV ((const fenv_t *)-1)
static inline int feclearexcept(int excepts) { (void)excepts; return 0; }
static inline int fetestexcept(int excepts) { (void)excepts; return 0; }
static inline int feraiseexcept(int excepts) { (void)excepts; return 0; }
static inline int fegetexceptflag(fexcept_t *flags, int excepts) { (void)excepts; *flags = 0; return 0; }
static inline int fesetexceptflag(const fexcept_t *flags, int excepts) { (void)flags; (void)excepts; return 0; }
static inline int fegetround(void) { return FE_TONEAREST; }
static inline int fesetround(int round) { return round == FE_TONEAREST ? 0 : -1; }
static inline int fegetenv(fenv_t *env) { env->__cw = 0; return 0; }
static inline int fesetenv(const fenv_t *env) { (void)env; return 0; }
static inline int feholdexcept(fenv_t *env) { env->__cw = 0; return 0; }
static inline int feupdateenv(const fenv_t *env) { (void)env; return 0; }
#endif
