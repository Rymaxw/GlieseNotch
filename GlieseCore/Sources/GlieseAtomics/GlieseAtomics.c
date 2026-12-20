#include "GlieseAtomics.h"

void gliese_atomic_u32_init(gliese_atomic_u32 *target, uint32_t initial) {
    atomic_init(&target->value, initial);
}

uint32_t gliese_atomic_u32_load_relaxed(const gliese_atomic_u32 *target) {
    return atomic_load_explicit(&target->value, memory_order_relaxed);
}

void gliese_atomic_u32_store_relaxed(gliese_atomic_u32 *target, uint32_t value) {
    atomic_store_explicit(&target->value, value, memory_order_relaxed);
}
