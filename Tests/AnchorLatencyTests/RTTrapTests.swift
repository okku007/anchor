import Darwin
import RTPrimitives
import XCTest

/// Exercises the malloc-hook real-time safety trap directly through its C
/// API. Deliberately hardware-independent: the trap counts allocations on
/// threads explicitly marked real-time, so a plain background `Thread`
/// stands in for an IOProc thread here — there is no need for a CoreAudio
/// device, and no test in this file may invoke the `passthrough`
/// subcommand or open an audio stream.
///
/// Several things make the trap awkward to test precisely, and are handled
/// deliberately:
///
/// - The hook is process-wide (a single `malloc_logger` global), so every
///   test resets first (clearing both the counter and the marked-thread
///   table a previous test may have left behind), installs, and uninstalls
///   via `defer` so a failed assertion can never leave the process armed
///   for whatever test runs next.
/// - Marking is per kernel thread ID, not global. This cuts both ways for
///   test design: this file's own XCTest thread must NEVER be marked,
///   because doing so would make the trap start counting XCTest's own
///   framework allocations rather than only the `malloc`/`free` calls
///   under test. Conversely, a sibling thread's allocations are expected
///   NOT to count unless that specific thread marks itself — that is the
///   leak test's whole point.
/// - Every alloc/free under test runs on a dedicated `Thread`
///   (`Thread`/`Thread.detachNewThread`), never `DispatchQueue.global()`
///   and never via a `for`/`while` loop on the marked thread. Both turned
///   out to matter empirically, not just stylistically: `DispatchQueue`'s
///   shared worker pool can hand a still-marked thread unrelated queued
///   work from elsewhere in the process, and — more surprisingly — a bare
///   `for i in 0..<n` loop is *not* allocation-free in an unoptimized
///   (`-Onone`, i.e. debug/test) Swift build, where `Range<Int>` iteration
///   and closure-captured `var` mutation go through unspecialized generic
///   machinery that itself allocates. Both were confirmed by isolating the
///   trap in a plain, non-XCTest `swift run` harness where straight-line
///   code (no loop, no XCTest API call) on a marked thread produced
///   exactly the expected count, while the same code wrapped in a `for`
///   loop did not. Every test below is straight-line on the marked thread:
///   no loops, and no XCTest assertion/expectation call while marked —
///   results are captured into a small `@unchecked Sendable` box and
///   asserted back on this file's own (always-unmarked) thread instead.
/// - Even with all of the above, an *exact* literal violation count for a
///   single alloc/free pair is not portable to every environment this test
///   might run in: if the process already had some other `malloc_logger`
///   installed before `rt_trap_install()` ran (e.g. by the Xcode/xctest
///   test host's own leak or zombie instrumentation), `rt_hook` correctly
///   chains through to it (see trap.c), and that chained logger's own
///   bookkeeping can itself allocate — which, if it lands on this same
///   still-marked thread, is legitimately re-entered and counted too. That
///   is not a bug in the trap; it is a faithful count of everything that
///   actually allocated on this thread. Tests that need an exact count
///   assert `0` (always exactly true: chaining cannot manufacture a count
///   on a thread the trap does not consider real-time, and once
///   uninstalled `rt_hook` is not being called at all); tests that
///   characterize a single alloc/free pair assert that the count strictly
///   increases at each step instead of pinning a literal delta.
private final class RTTrapResultBox: @unchecked Sendable {
    var a: UInt32 = 0
    var b: UInt32 = 0
    var c: UInt32 = 0
}

final class RTTrapTests: XCTestCase {

    override func setUp() {
        super.setUp()
        rt_trap_reset()
    }

    override func tearDown() {
        rt_trap_uninstall()
        super.tearDown()
    }

    func testUnmarkedThreadIsNotCounted() {
        rt_trap_install()
        defer { rt_trap_uninstall() }

        let ptr = malloc(16)
        free(ptr)
        XCTAssertEqual(rt_trap_violation_count(), 0,
                       "this (XCTest) thread never called rt_trap_mark_current_thread_realtime()")
    }

    func testMarkedThreadCountsAllocAndFree() {
        rt_trap_install()
        defer { rt_trap_uninstall() }

        let box = RTTrapResultBox()
        let done = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            rt_trap_mark_current_thread_realtime()
            box.a = rt_trap_violation_count()  // baseline, right after marking
            let ptr = malloc(16)
            box.b = rt_trap_violation_count()
            free(ptr)
            box.c = rt_trap_violation_count()
            done.signal()
        }
        done.wait()

        XCTAssertGreaterThan(box.b, box.a, "the allocation itself should increase the count")
        XCTAssertGreaterThan(box.c, box.b, "the free should increase the count further")
    }

    func testMarkingDoesNotLeakToOtherThreads() {
        rt_trap_install()
        defer { rt_trap_uninstall() }

        // Thread A marks itself, then blocks on a semaphore rather than
        // returning — so no thread-teardown activity of its own can land
        // inside the before/after window measured on thread B below.
        let marked = DispatchSemaphore(value: 0)
        let releaseA = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            rt_trap_mark_current_thread_realtime()
            marked.signal()
            releaseA.wait()
        }
        marked.wait()

        // Thread B never marks itself. before/after are captured into the
        // box and asserted back on this (always-unmarked) thread.
        let box = RTTrapResultBox()
        let done = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            box.a = rt_trap_violation_count()
            let ptr = malloc(16)
            free(ptr)
            box.b = rt_trap_violation_count()
            done.signal()
        }
        done.wait()
        releaseA.signal()

        XCTAssertEqual(box.a, box.b,
                       "a different, unmarked thread's allocations must not be counted, " +
                       "even though a sibling thread in this process is marked")
    }

    func testUninstallStopsCounting() {
        rt_trap_install()

        let box = RTTrapResultBox()
        let firstRound = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            rt_trap_mark_current_thread_realtime()
            let ptr = malloc(16)
            free(ptr)
            box.a = rt_trap_violation_count()
            firstRound.signal()
        }
        firstRound.wait()
        XCTAssertGreaterThan(box.a, 0, "installed and marked: alloc/free should be counted")

        // Clear the marked-thread table before uninstalling. Round 1's
        // thread has signaled completion but is not guaranteed to have
        // fully terminated — its own thread-exit teardown can still be
        // running, and while it remains in the table any allocation that
        // teardown performs would still count. box.a has already captured
        // what this test needs from round 1, so resetting here does not
        // affect the assertion above; it only removes that source of
        // nondeterminism from round 2's assertion below.
        rt_trap_reset()
        rt_trap_uninstall()

        let secondRound = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            rt_trap_mark_current_thread_realtime()  // marked or not, the hook is gone
            let ptr = malloc(16)
            free(ptr)
            box.b = rt_trap_violation_count()
            secondRound.signal()
        }
        secondRound.wait()

        XCTAssertEqual(box.b, 0,
                       "no further violations should be counted once uninstalled")
    }

    func testResetZeroesCounterAndClearsThreadTable() {
        rt_trap_install()
        defer { rt_trap_uninstall() }

        // A single Thread, driven by two semaphores, runs for its whole
        // lifetime on one dedicated kernel thread and performs two rounds
        // written out straight-line (no loop — see the file-level note on
        // why a loop on the marked thread is not safe to use here), so the
        // exact same thread ID is marked once and then reused across the
        // rt_trap_reset() boundary below. That proves reset clears that
        // specific thread's table entry, not merely that some other,
        // never-marked thread reads as unmarked (which would be true
        // trivially).
        let proceed = DispatchSemaphore(value: 0)
        let stepDone = DispatchSemaphore(value: 0)
        let box = RTTrapResultBox()
        let worker = Thread {
            rt_trap_mark_current_thread_realtime()

            proceed.wait()
            let p1 = malloc(16)
            free(p1)
            box.a = rt_trap_violation_count()
            stepDone.signal()

            proceed.wait()
            let p2 = malloc(16)
            free(p2)
            box.b = rt_trap_violation_count()
            stepDone.signal()
        }
        worker.start()

        proceed.signal()
        stepDone.wait()
        XCTAssertGreaterThan(box.a, 0,
                             "first round: the marked thread's alloc/free are counted")

        rt_trap_reset()
        XCTAssertEqual(rt_trap_violation_count(), 0, "reset must zero the counter")

        proceed.signal()
        stepDone.wait()
        XCTAssertEqual(box.b, 0,
                       "reset must clear the marked-thread table: the same physical thread's " +
                       "allocations must not resume counting without re-marking")
    }

    func testOverflowFlagsPastTableCapacity() {
        rt_trap_install()
        defer { rt_trap_uninstall() }

        XCTAssertFalse(rt_trap_overflowed())

        // The table holds 8 threads. Mark 12 distinct real threads (never
        // this test's own thread) so the 9th through 12th are guaranteed to
        // find every slot already taken.
        let group = DispatchGroup()
        for _ in 0..<12 {
            group.enter()
            Thread.detachNewThread {
                rt_trap_mark_current_thread_realtime()
                group.leave()
            }
        }
        XCTAssertEqual(group.wait(timeout: .now() + 5), .success)

        XCTAssertTrue(rt_trap_overflowed(),
                      "marking more threads than the table can hold must set the overflow flag")
    }
}
