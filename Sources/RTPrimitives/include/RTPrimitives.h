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

/// Real-time safety trap.
///
/// Installs a process-wide malloc hook that counts any allocation or free
/// performed on a thread that has been marked real-time. Allocation on an audio
/// thread is not merely slow: freeing takes the malloc lock, so it can block
/// unboundedly and cause priority inversion.
///
/// Install and uninstall from the main thread. Marking and counting are
/// real-time safe.
void     rt_trap_install(void);
void     rt_trap_uninstall(void);

/// Registers the calling thread as real-time. Idempotent and allocation-free;
/// safe to call at the top of every IOProc invocation. Up to 8 threads; past
/// that, further distinct threads go untracked and rt_trap_overflowed()
/// latches true. See rt_trap_overflowed().
void     rt_trap_mark_current_thread_realtime(void);

uint32_t rt_trap_violation_count(void);

/// True if more than the fixed-size thread table's capacity (8) has called
/// rt_trap_mark_current_thread_realtime() since the last rt_trap_reset().
/// A true result means at least one real-time thread went untracked, so
/// rt_trap_violation_count() may undercount: a zero reading must not be
/// reported as a clean pass while this is true.
bool     rt_trap_overflowed(void);

/// Zeroes the violation counter, clears the marked-thread table, and clears
/// the overflow flag. Main thread only.
void     rt_trap_reset(void);

#endif /* RT_PRIMITIVES_H */
