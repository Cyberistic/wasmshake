#ifndef AOM_WASM_SETJMP_H
#define AOM_WASM_SETJMP_H
typedef int jmp_buf[1];
#define setjmp(env) (0)
static inline __attribute__((noreturn)) void longjmp(jmp_buf env, int val) {
  (void)env; (void)val;
  __builtin_trap();
}
#endif
