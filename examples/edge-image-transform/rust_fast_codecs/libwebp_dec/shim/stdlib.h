#ifndef FREESTANDING_STDLIB_H
#define FREESTANDING_STDLIB_H
#include <stddef.h>
void* malloc(size_t n);
void* calloc(size_t count, size_t size);
void free(void* p);
static __inline__ int abs(int x) { return x < 0 ? -x : x; }
#endif
