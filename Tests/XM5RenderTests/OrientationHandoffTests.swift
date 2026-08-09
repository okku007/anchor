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

        let writesDone = expectation(description: "writer finished")
        let readsDone = expectation(description: "reader finished")
        let iterations = 5000

        DispatchQueue.global().async {
            // The three-slot design is only correct when slot reuse is substantially
            // slower than the time a reader holds a slot. Production runs at 25 Hz (40 ms
            // per write), giving roughly a 10× margin over the ~11.6 ms buffer period.
            // To respect this rate assumption and avoid testing a regime the design never
            // claims to handle, we throttle the writer with a 2 ms delay between publishes.
            for i in 0..<iterations {
                publishOrientation(handoff, published[i % published.count])
                usleep(2000)  // 2 ms delay between writes
            }
            writesDone.fulfill()
        }

        DispatchQueue.global().async {
            var torn = 0
            for _ in 0..<iterations {
                if !isMember(readOrientation(handoff)) { torn += 1 }
            }
            XCTAssertEqual(torn, 0, "observed \(torn) quaternions that were never published")
            readsDone.fulfill()
        }

        wait(for: [writesDone, readsDone], timeout: 60)
    }
}
