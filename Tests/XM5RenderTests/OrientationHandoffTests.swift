import XCTest
@testable import XM5Render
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
    func testConcurrentReaderNeverSeesATornQuaternion() {
        let handoff = makeOrientationHandoff()
        defer { destroyOrientationHandoff(handoff) }

        // Eight quaternions whose components are all distinct across the set, so
        // any cross-contamination between two of them is detectable.
        let published: [Quaternion] = (0..<8).map { i in
            let f = Float(i + 1)
            return Quaternion(w: f * 1000, x: f * 100, y: f * 10, z: f)
        }
        let isMember: @Sendable (Quaternion) -> Bool = { q in
            published.contains { $0.w == q.w && $0.x == q.x && $0.y == q.y && $0.z == q.z }
        }

        let deadline = Date(timeIntervalSinceNow: 1.0)
        let writesDone = expectation(description: "writer finished")
        let readsDone = expectation(description: "reader finished")

        DispatchQueue.global().async {
            // Writer: publish on a light throttle until deadline. The 25 Hz design rate
            // is 40 ms per write. A 2 ms throttle respects that envelope while creating
            // genuine concurrency with the reader.
            var i = 0
            while Date() < deadline {
                publishOrientation(handoff, published[i % published.count])
                i += 1
                usleep(2000)  // 2 ms: much faster than 40 ms design rate
            }
            writesDone.fulfill()
        }

        DispatchQueue.global().async {
            // Reader: spin reading until deadline, creating genuine concurrent window
            // with the writer.
            var torn = 0
            while Date() < deadline {
                if !isMember(readOrientation(handoff)) { torn += 1 }
            }
            XCTAssertEqual(torn, 0, "observed \(torn) quaternions that were never published")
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
    func testConcurrentReaderNeverSeesAHalfWrittenPair() {
        let handoff = makeOrientationHandoff()
        defer { destroyOrientationHandoff(handoff) }

        let writesDone = expectation(description: "writer finished")
        let readsDone = expectation(description: "reader finished")
        let iterations = 200_000

        DispatchQueue.global().async {
            for i in 0..<iterations {
                let f = Float(i % 8 + 1)
                let q = Quaternion(w: f * 1000, x: f * 100, y: f * 10, z: f)
                publishOrientationPair(handoff, q, f, q, f)
            }
            writesDone.fulfill()
        }

        DispatchQueue.global().async {
            var torn = 0
            for _ in 0..<iterations {
                let sample = readOrientationSample(handoff)
                // Reconstruct f from qPrev.z (the unscaled component).
                let f = sample.qPrev.z
                // Every float is predictable from f; check that all ten match.
                // Skip the validation if f is uninitialized (0), catching only
                // actual published reads.
                if f > 0 && (
                    sample.qPrev.w != f * 1000 ||
                    sample.qPrev.x != f * 100 ||
                    sample.qPrev.y != f * 10 ||
                    sample.qNext.w != f * 1000 ||
                    sample.qNext.x != f * 100 ||
                    sample.qNext.y != f * 10 ||
                    sample.qNext.z != f ||
                    sample.tPrev != f ||
                    sample.tNext != f) {
                    torn += 1
                }
            }
            XCTAssertEqual(torn, 0, "observed \(torn) half-written pairs")
            readsDone.fulfill()
        }

        wait(for: [writesDone, readsDone], timeout: 60)
    }
}
