#ifndef RT_PRIMITIVES_H
#define RT_PRIMITIVES_H

#include <stdint.h>
#include <stdbool.h>

/// Opaque single 64-bit atomic cell. Allocate on the main thread; the
/// accessors below are real-time safe and may be called from an IOProc.
typedef struct rt_atomic_u64 rt_atomic_u64;

rt_atomic_u64 *rt_atomic_alloc(uint64_t initial);
void           rt_atomic_free(rt_atomic_u64 *cell);

void     rt_atomic_store_release(rt_atomic_u64 *cell, uint64_t value);
uint64_t rt_atomic_load_acquire(const rt_atomic_u64 *cell);
uint64_t rt_atomic_load_relaxed(const rt_atomic_u64 *cell);
void     rt_atomic_add_relaxed(rt_atomic_u64 *cell, uint64_t delta);

#endif /* RT_PRIMITIVES_H */
