#include "RTPrimitives.h"

#include <stdatomic.h>
#include <stdlib.h>

struct rt_atomic_u64 {
    _Atomic uint64_t v;
};

rt_atomic_u64 *rt_atomic_alloc(uint64_t initial) {
    rt_atomic_u64 *cell = calloc(1, sizeof(rt_atomic_u64));
    if (cell) {
        atomic_store_explicit(&cell->v, initial, memory_order_relaxed);
    }
    return cell;
}

void rt_atomic_free(rt_atomic_u64 *cell) {
    free(cell);
}

void rt_atomic_store_release(rt_atomic_u64 *cell, uint64_t value) {
    atomic_store_explicit(&cell->v, value, memory_order_release);
}

uint64_t rt_atomic_load_acquire(const rt_atomic_u64 *cell) {
    return atomic_load_explicit(&cell->v, memory_order_acquire);
}

uint64_t rt_atomic_load_relaxed(const rt_atomic_u64 *cell) {
    return atomic_load_explicit(&cell->v, memory_order_relaxed);
}

void rt_atomic_add_relaxed(rt_atomic_u64 *cell, uint64_t delta) {
    atomic_fetch_add_explicit(&cell->v, delta, memory_order_relaxed);
}
