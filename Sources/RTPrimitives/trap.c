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
static _Atomic bool rt_mark_overflowed = false;
// Read from rt_hook on any real-time thread, written from rt_trap_install()/
// rt_trap_uninstall() on the main thread: both must be atomic so a
// concurrent read never tears or gets re-fetched between a null check and a
// call (the latter would be a TOCTOU against a concurrent uninstall()).
static _Atomic(malloc_logger_t *) rt_saved_logger = NULL;
static _Atomic bool rt_fatal = false;
static bool rt_installed = false;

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
    // Every slot is taken: this thread cannot be tracked, so any allocation
    // it makes will go uncounted. Latch that rather than let the count read
    // as a silent, indistinguishable-from-clean zero. Allocation-free,
    // lock-free — safe on this (real-time) path.
    atomic_store_explicit(&rt_mark_overflowed, true, memory_order_relaxed);
}

static void rt_hook(uint32_t type, uintptr_t a1, uintptr_t a2, uintptr_t a3,
                    uintptr_t result, uint32_t skip) {
    // Loaded first, with acquire ordering: this synchronizes-with
    // rt_trap_install()'s release store below, so everything install() (and
    // any rt_trap_reset() that ran before it, on the same calling thread)
    // wrote prior to arming the hook — the violation counter, the thread
    // table, rt_fatal — is guaranteed visible to every read that follows in
    // this function, on whichever real-time thread lands here.
    malloc_logger_t *saved = atomic_load_explicit(&rt_saved_logger, memory_order_acquire);

    if (rt_current_thread_is_realtime()) {
        atomic_fetch_add_explicit(&rt_violations, 1, memory_order_relaxed);
        if (atomic_load_explicit(&rt_fatal, memory_order_relaxed)) {
            __builtin_trap();
        }
    }
    if (saved) {
        saved(type, a1, a2, a3, result, skip);
    }
}

void rt_trap_install(void) {
    if (rt_installed) return;
    // Must run before malloc_logger is wired up, so the detector never
    // observes its own setup allocation (getenv can allocate).
    atomic_store_explicit(&rt_fatal, getenv("RT_TRAP_FATAL") != NULL, memory_order_relaxed);
    // Release: pairs with rt_hook's acquire load above and is the last
    // atomic write before the plain malloc_logger store, so it also carries
    // forward everything sequenced before it on this thread (including a
    // preceding rt_trap_reset()'s counter/table clear) to any real-time
    // thread that observes it.
    atomic_store_explicit(&rt_saved_logger, malloc_logger, memory_order_release);
    malloc_logger = rt_hook;
    rt_installed = true;
}

void rt_trap_uninstall(void) {
    if (!rt_installed) return;
    malloc_logger = atomic_load_explicit(&rt_saved_logger, memory_order_relaxed);
    atomic_store_explicit(&rt_saved_logger, NULL, memory_order_relaxed);
    rt_installed = false;
}

uint32_t rt_trap_violation_count(void) {
    return atomic_load_explicit(&rt_violations, memory_order_relaxed);
}

bool rt_trap_overflowed(void) {
    return atomic_load_explicit(&rt_mark_overflowed, memory_order_relaxed);
}

void rt_trap_reset(void) {
    atomic_store_explicit(&rt_violations, 0, memory_order_relaxed);
    for (int i = 0; i < RT_MAX_RT_THREADS; i++) {
        atomic_store_explicit(&rt_thread_ids[i], 0, memory_order_relaxed);
    }
    atomic_store_explicit(&rt_mark_overflowed, false, memory_order_relaxed);
}
