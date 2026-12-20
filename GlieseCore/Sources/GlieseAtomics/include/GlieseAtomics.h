#ifndef GLIESE_ATOMICS_H
#define GLIESE_ATOMICS_H

#include <stdatomic.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct {
    _Atomic uint32_t value;
} gliese_atomic_u32;

void gliese_atomic_u32_init(gliese_atomic_u32 *target, uint32_t initial);
uint32_t gliese_atomic_u32_load_relaxed(const gliese_atomic_u32 *target);
void gliese_atomic_u32_store_relaxed(gliese_atomic_u32 *target, uint32_t value);

#ifdef __cplusplus
}
#endif

#endif
