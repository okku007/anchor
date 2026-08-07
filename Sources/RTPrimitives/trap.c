#include "RTPrimitives.h"

#include <pthread.h>
#include <stdatomic.h>
#include <stdlib.h>

#define RT_MAX_RT_THREADS 8

/// libmalloc calls through this global on every allocation and free when it is
/// non-NULL. This is the same mechanism MallocStackLogging uses.
typedef void (malloc_logger_t)(uint32_t type, uintptr_t arg1, uintptr_t arg2,
                               uintptr_t arg3, uintptr_t result,
                               uint32_t num_hot_frames_to_skip);
extern malloc_logger_t *malloc_logger;

static _Atomic uint64_t rt_thread_ids[RT_MAX_RT_THREADS];
static _Atomic uint32_t rt_violations = 0;
static malloc_logger_t *rt_saved_logger = NULL;
static bool rt_installed = false;
static bool rt_fatal = false;

static bool rt_current_thread_is_realtime(void) {
    uint64_t tid = 0;
    pthread_threadid_np(NULL, &tid);
    for (int i = 0; i < RT_MAX_RT_THREADS; i++) {
        if (atomic_load_explicit(&rt_thread_ids[i], memory_order_relaxed) == tid) {
            return true;
        }
    }
    return false;
}

void rt_trap_mark_current_thread_realtime(void) {
    uint64_t tid = 0;
    pthread_threadid_np(NULL, &tid);
    for (int i = 0; i < RT_MAX_RT_THREADS; i++) {
        if (atomic_load_explicit(&rt_thread_ids[i], memory_order_relaxed) == tid) {
            return;  // already registered
        }
    }
    // Thread-specific storage is deliberately not used here: the first
    // pthread_setspecific for a thread can itself allocate, which would be a
    // violation caused by the detector.
    for (int i = 0; i < RT_MAX_RT_THREADS; i++) {
        uint64_t expected = 0;
        if (atomic_compare_exchange_strong_explicit(&rt_thread_ids[i], &expected, tid,
                                                    memory_order_relaxed,
                                                    memory_order_relaxed)) {
            return;
        }
    }
}

static void rt_hook(uint32_t type, uintptr_t a1, uintptr_t a2, uintptr_t a3,
                    uintptr_t result, uint32_t skip) {
    if (rt_current_thread_is_realtime()) {
        atomic_fetch_add_explicit(&rt_violations, 1, memory_order_relaxed);
        if (rt_fatal) {
            __builtin_trap();
        }
    }
    if (rt_saved_logger) {
        rt_saved_logger(type, a1, a2, a3, result, skip);
    }
}

void rt_trap_install(void) {
    if (rt_installed) return;
    rt_fatal = getenv("RT_TRAP_FATAL") != NULL;
    rt_saved_logger = malloc_logger;
    malloc_logger = rt_hook;
    rt_installed = true;
}

void rt_trap_uninstall(void) {
    if (!rt_installed) return;
    malloc_logger = rt_saved_logger;
    rt_saved_logger = NULL;
    rt_installed = false;
}

uint32_t rt_trap_violation_count(void) {
    return atomic_load_explicit(&rt_violations, memory_order_relaxed);
}

void rt_trap_reset(void) {
    atomic_store_explicit(&rt_violations, 0, memory_order_relaxed);
}
