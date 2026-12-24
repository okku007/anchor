import XCTest
@testable import AnchorRender
import RTPrimitives

final class OrientationHandoffTests: XCTestCase {

    func testStartsAtIdentity() {
        let handoff = makeOrientationHandoff()
        defer { destroyOrientationHandoff(handoff) }

        let q = readOrientation(handoff)
        XCTAssertEqual(q.w, 1)
        XCTAssertEqual(q.x, 0)
        XCTAssertEqual(q.y, 0)
        XCTAssertEqual(q.z, 0)
    }

    func testPublishThenReadReturnsTheSameQuaternion() {
        let handoff = makeOrientationHandoff()
        defer { destroyOrientationHandoff(handoff) }

        let sent = Quaternion(w: 0.5, x: -0.5, y: 0.5, z: -0.5)
        publishOrientation(handoff, sent)
        let got = readOrientation(handoff)

        XCTAssertEqual(got.w, sent.w)
        XCTAssertEqual(got.x, sent.x)
        XCTAssertEqual(got.y, sent.y)
        XCTAssertEqual(got.z, sent.z)
    }

    func testIndexCyclesThroughThreeSlots() {
        let handoff = makeOrientationHandoff()
        defer { destroyOrientationHandoff(handoff) }

        var observed: [UInt64] = []
        for _ in 0..<4 {
            publishOrientation(handoff, .identity)
            observed.append(rt_atomic_load_acquire(handoff.index))
        }
        // Starts at slot 0, so the first publish lands on 1.
        XCTAssertEqual(observed, [1, 2, 0, 1])
    }

    /// A torn read produces a quaternion assembled from two different writes,
    /// which is a value that was never published. Asserting membership in the
    /// published set therefore detects tearing without having to catch it live.
    ///
    /// This test guards memory-visibility: that the release-acquire pairing on the
    /// index makes all four slot writes visible as an atomic unit to the reader.
    /// It does NOT guard slot count; `testIndexCyclesThroughThreeSlots` is the
    /// deterministic test for that. The split exists because a throttle light enough
    /// to reliably catch a slot-count regression reintroduces false positives from
    /// OS scheduling jitter — a regime the three-slot design never claims to handle.
    ///
    /// **Its power against a real visibility bug is low, and that was measured, not
    /// assumed.** Moving the index's release store to *before* the ten payload
    /// writes — the exact bug this test is named for — was caught in only one run of
    /// five, and after this test was corrected, in none of five. The reason is
    /// structural: a reader that observes the new index too early almost always sees
    /// the slot's previous contents, which are a *complete, previously published*
    /// quaternion and therefore a member. Only a read landing inside the handful of
    /// nanoseconds during which the payload is half-written is detectable at all.
    ///
    /// So treat a pass here as a smoke test, not as proof the handoff is race-free.
    /// The release-acquire pairing is upheld by review of `publishOrientationPair`
    /// and `readOrientationSample`, and by the rate argument in the handoff's own doc
    /// comment — not by this test.
    func testConcurrentReaderNeverSeesATornQuaternion() {
        let handoff = makeOrientationHandoff()
        defer { destroyOrientationHandoff(handoff) }

        // Eight quaternions whose components are all distinct across the set, so
        // any cross-contamination between two of them is detectable.
        let published: [Quaternion] = (0..<8).map { i in
            let f = Float(i + 1)
            return Quaternion(w: f * 1000, x: f * 100, y: f * 10, z: f)
        }
        // Identity counts as legitimately observable, and leaving it out is what made
        // this test fail about one run in ten: `makeOrientationHandoff` deliberately
        // fills every slot with identity so that a reader arriving before the first
        // publish gets "no rotation" rather than an all-zero quaternion. The reader
        // below starts concurrently with the writer, so whenever it wins the race to
        // the first read it saw exactly that, and counted the documented initial
        // state as tearing. The signature was unmistakable in hindsight: always
        // exactly one offender, at read #1, out of millions of reads.
        //
        // Allowing it costs no detection power. Every published component above is
        // non-zero and none is 1, so no mixture of two published quaternions can
        // produce (1, 0, 0, 0). A torn read still cannot pass this filter.
        let isMember: @Sendable (Quaternion) -> Bool = { q in
            if q.w == 1 && q.x == 0 && q.y == 0 && q.z == 0 { return true }
            return published.contains { $0.w == q.w && $0.x == q.x && $0.y == q.y && $0.z == q.z }
        }

        let deadline = Date(timeIntervalSinceNow: 1.0)
        let writesDone = expectation(description: "writer finished")
        let readsDone = expectation(description: "reader finished")

        DispatchQueue.global().async {
            // 2 ms, against a 40 ms design rate, purely to maximise the number of
            // publishes racing the reader.
            //
            // If this test ever flakes again, read the offending value before
            // touching the handoff. A mixture of two *published* quaternions means
            // the writer lapped the reader — three slots are recycled every third
            // publish, so 2 ms per write leaves only a 6 ms window, and a reader
            // descheduled longer than that can assemble a value from two writes.
            // That is a regime `OrientationHandoff` explicitly does not claim to
            // survive (its doc comment rests correctness on the sensor's ~25 Hz),
            // so the fix would be to slow this writer to 40 ms, not to change the
            // handoff. Production has the full 120 ms margin against a ten-float
            // read, which is why the design gets away without a seqlock.
            var i = 0
            while Date() < deadline {
                publishOrientation(handoff, published[i % published.count])
                i += 1
                usleep(2_000)
            }
            writesDone.fulfill()
        }

        DispatchQueue.global().async {
            // Reader: spin reading until deadline, creating genuine concurrent window
            // with the writer.
            var torn = 0
            var firstOffender: Quaternion? = nil
            while Date() < deadline {
                let q = readOrientation(handoff)
                if !isMember(q) {
                    torn += 1
                    if firstOffender == nil { firstOffender = q }
                }
            }
            XCTAssertEqual(torn, 0,
                           "observed \(torn) quaternions that were never published; "
                           + "first was \(String(describing: firstOffender))")
            readsDone.fulfill()
        }

        wait(for: [writesDone, readsDone], timeout: 5)
    }

    func testPairPublishRoundTrips() {
        let handoff = makeOrientationHandoff()
        defer { destroyOrientationHandoff(handoff) }

        let previous = Quaternion(w: 0.5, x: -0.5, y: 0.5, z: -0.5)
        let next = Quaternion(w: 0.1, x: 0.2, y: 0.3, z: 0.4)
        publishOrientationPair(handoff, previous, 1.25, next, 1.75)

        let sample = readOrientationSample(handoff)
        XCTAssertEqual(sample.qPrev.w, previous.w)
        XCTAssertEqual(sample.qPrev.z, previous.z)
        XCTAssertEqual(sample.qNext.w, next.w)
        XCTAssertEqual(sample.qNext.z, next.z)
        XCTAssertEqual(sample.tPrev, 1.25)
        XCTAssertEqual(sample.tNext, 1.75)
    }

    func testSingleQuaternionPublishFillsBothEndpoints() {
        // The keyboard path still calls publishOrientation. Interpolating between
        // a sample and itself must degenerate to a constant, not to garbage.
        let handoff = makeOrientationHandoff()
        defer { destroyOrientationHandoff(handoff) }

        let q = Quaternion(w: 0.5, x: -0.5, y: 0.5, z: -0.5)
        publishOrientation(handoff, q)

        let sample = readOrientationSample(handoff)
        XCTAssertEqual(sample.qPrev.w, q.w)
        XCTAssertEqual(sample.qNext.w, q.w)
        XCTAssertEqual(sample.qPrev.z, q.z)
        XCTAssertEqual(sample.qNext.z, q.z)
    }

    func testTimebaseStartsNearZeroAndAdvances() {
        let handoff = makeOrientationHandoff()
        defer { destroyOrientationHandoff(handoff) }

        let first = handoffSeconds(handoff)
        XCTAssertLessThan(first, 1.0, "the origin is captured at construction")
        usleep(20_000)
        let second = handoffSeconds(handoff)
        XCTAssertGreaterThan(second, first)
        XCTAssertLessThan(second - first, 1.0)
    }

    /// The widened payload is 10 floats, so a torn read can now mix halves of two
    /// different publishes. The writer always publishes a pair whose endpoints are
    /// equal, so any read where they differ is a tear.
    ///
    /// **The `usleep` below is the precondition under test, not an accident — do not
    /// delete it.** `OrientationHandoff`'s tear-freedom is a rate claim, not an
    /// unconditional one: see "Correctness rests on a rate argument" at
    /// `OrientationHandoff.swift:19-33`. It holds only because a slot is reused no
    /// faster than every ~120 ms (the sensor's ~25 Hz), ten times slower than the
    /// reader's ~11.6 ms hold time on the real-time-scheduled audio thread. This test
    /// used to publish 200,000 times with no delay at all, reusing a slot every few
    /// nanoseconds — far *below* even an uncontended read — so it tore on roughly 1
    /// in 100,000 reads. That is the design working exactly as documented at a rate
    /// it never promised to survive, not a bug, and no amount of tightening the
    /// assertion, adding a seqlock, or relaxing the tear count fixes a test that
    /// violates its own subject's precondition. Throttling the writer to the design's
    /// actual envelope is the fix.
    func testConcurrentReaderNeverSeesAHalfWrittenPair() {
        let handoff = makeOrientationHandoff()
        defer { destroyOrientationHandoff(handoff) }

        let writesDone = expectation(description: "writer finished")
        let readsDone = expectation(description: "reader finished")

        // 1 ms between publishes reuses a slot every ~3 ms (three slots, round-robin).
        // The reader's own cost — one acquire load plus ten plain float reads — is
        // tens of nanoseconds, so this margin is ~1e5x, well past the 10x the design
        // claims. 2,000 publishes cycles every slot ~650 times over while keeping the
        // run near a couple of seconds.
        //
        // This reader thread carries no real-time scheduling guarantee, unlike the
        // audio thread the design's 11.6 ms bound describes, so under deliberately
        // induced heavy CPU contention (e.g. saturating every core) it can still be
        // preempted long enough to tear no matter how generous the throttle — that is
        // the OS-scheduling-jitter regime `testConcurrentReaderNeverSeesATornQuaternion`'s
        // doc comment above already calls out as one "the three-slot design never
        // claims to handle." This test verifies tear-freedom at the rate the design
        // assumes, under ordinary system load, not under adversarial core saturation.
        let publishCount = 2_000
        // Boxed the same way `OrientationHandoff` boxes its own raw pointers: the
        // pointer is safe to share because it is only ever touched through the
        // atomic release/acquire pair below, but the compiler can't see that.
        struct AtomicFlag: @unchecked Sendable { let cell: OpaquePointer }
        let writerDone = AtomicFlag(cell: rt_atomic_alloc(0))
        defer { rt_atomic_free(writerDone.cell) }

        DispatchQueue.global().async {
            for i in 0..<publishCount {
                let f = Float(i % 8 + 1)
                let q = Quaternion(w: f * 1000, x: f * 100, y: f * 10, z: f)
                publishOrientationPair(handoff, q, f, q, f)
                usleep(1000)  // 1 ms — see the doc comment above; load-bearing, not incidental.
            }
            rt_atomic_store_release(writerDone.cell, 1)
            writesDone.fulfill()
        }

        DispatchQueue.global().async {
            // Spin until the writer signals done, rather than a fixed read count, so
            // the reader keeps covering the entire run regardless of how long it takes.
            var torn = 0
            var observedPublished = 0
            while rt_atomic_load_acquire(writerDone.cell) == 0 {
                let sample = readOrientationSample(handoff)
                // Reconstruct f from qPrev.z (the unscaled component).
                let f = sample.qPrev.z
                // Every float is predictable from f; check that all ten match.
                // Skip the validation if f is uninitialized (0), catching only
                // actual published reads.
                guard f > 0 else { continue }
                observedPublished += 1
                if sample.qPrev.w != f * 1000 ||
                    sample.qPrev.x != f * 100 ||
                    sample.qPrev.y != f * 10 ||
                    sample.qNext.w != f * 1000 ||
                    sample.qNext.x != f * 100 ||
                    sample.qNext.y != f * 10 ||
                    sample.qNext.z != f ||
                    sample.tPrev != f ||
                    sample.tNext != f {
                    torn += 1
                }
            }
            XCTAssertEqual(torn, 0, "observed \(torn) half-written pairs")
            // A read count near zero would let this test pass by reading nothing.
            XCTAssertGreaterThan(observedPublished, 10_000,
                                 "reader observed too few published samples to be a meaningful check")
            readsDone.fulfill()
        }

        wait(for: [writesDone, readsDone], timeout: 30)
    }
}
