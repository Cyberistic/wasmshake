// Override unused stdio/exit functions so zig's wasi-musl libc links with ZERO WASI imports!
#include <stddef.h>
#include <stdint.h>
#include <stdarg.h>
#include <stdio.h>

int fprintf(FILE *stream, const char *fmt, ...) { (void)stream; (void)fmt; return 0; }
int vfprintf(FILE *stream, const char *fmt, va_list ap) { (void)stream; (void)fmt; (void)ap; return 0; }
int printf(const char *fmt, ...) { (void)fmt; return 0; }
int fputs(const char *s, FILE *stream) { (void)s; (void)stream; return 0; }
int fputc(int c, FILE *stream) { (void)c; (void)stream; return c; }
int puts(const char *s) { (void)s; return 0; }
size_t fwrite(const void *ptr, size_t size, size_t nmemb, FILE *stream) { (void)ptr; (void)size; (void)stream; return nmemb; }
size_t fread(void *ptr, size_t size, size_t nmemb, FILE *stream) { (void)ptr; (void)size; (void)nmemb; (void)stream; return 0; }
FILE *fopen(const char *path, const char *mode) { (void)path; (void)mode; return NULL; }
int fclose(FILE *stream) { (void)stream; return 0; }
int fflush(FILE *stream) { (void)stream; return 0; }
void _Exit(int code) { (void)code; __builtin_trap(); }
void exit(int code) { (void)code; __builtin_trap(); }
void abort(void) { __builtin_trap(); }
// Prevent WASI preopen / stdio constructor pull-in
void __wasilibc_populate_preopens(void) {}
