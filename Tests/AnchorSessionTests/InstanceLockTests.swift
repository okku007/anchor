import XCTest
@testable import AnchorSession

/// Two front-ends rendering at once is inaudible nonsense and a destroyed routing
/// marker. The lock is what makes "one thing owns the devices" true rather than a
/// convention someone has to remember at 1am.
final class InstanceLockTests: XCTestCase {

    private func temporaryURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("lock-\(UUID().uuidString)")
    }

    func testAnUncontestedLockIsAcquired() {
        let lock = InstanceLock(url: temporaryURL())
        defer { lock.release() }
        XCTAssertEqual(lock.acquire(name: "the render command"), .acquired)
    }

    func testASecondLockIsRefusedAndNamesTheHolder() {
        // flock is tied to the open file description, not the process, so two locks on
        // the same path contend even from one test process.
        let url = temporaryURL()
        let first = InstanceLock(url: url)
        defer { first.release() }
        XCTAssertEqual(first.acquire(name: "the menu-bar app"), .acquired)

        let second = InstanceLock(url: url)
        defer { second.release() }
        guard case .heldBy(let holder) = second.acquire(name: "the render command") else {
            return XCTFail("second acquire should have been refused")
        }
        XCTAssertEqual(holder.name, "the menu-bar app")
        XCTAssertEqual(holder.pid, getpid())
    }

    func testReleasingLetsTheNextOneIn() {
        let url = temporaryURL()
        let first = InstanceLock(url: url)
        XCTAssertEqual(first.acquire(name: "the menu-bar app"), .acquired)
        first.release()

        let second = InstanceLock(url: url)
        defer { second.release() }
        XCTAssertEqual(second.acquire(name: "the render command"), .acquired)
    }

    /// The app re-checks the lock every time it builds a session, because the switch can
    /// be turned on long after launch. Asking the same lock twice must not make it refuse
    /// itself - flock contends per open file description, so a naive re-open would.
    func testAskingTheSameLockTwiceIsNotSelfContention() {
        let lock = InstanceLock(url: temporaryURL())
        defer { lock.release() }
        XCTAssertEqual(lock.acquire(name: "the menu-bar app"), .acquired)
        XCTAssertEqual(lock.acquire(name: "the menu-bar app"), .acquired)
    }

    /// Releasing has to actually let go, or the re-check would report a stale hold.
    func testReleasingAfterHoldingLetsAnotherLockIn() {
        let url = temporaryURL()
        let first = InstanceLock(url: url)
        XCTAssertEqual(first.acquire(name: "the menu-bar app"), .acquired)
        XCTAssertEqual(first.acquire(name: "the menu-bar app"), .acquired)
        first.release()

        let second = InstanceLock(url: url)
        defer { second.release() }
        XCTAssertEqual(second.acquire(name: "the render command"), .acquired)
    }

    func testRefusalNamesWhatToQuit() {
        let holder = LockHolder(name: "the menu-bar app", pid: 4242)
        XCTAssertEqual(lockRefusal(.heldBy(holder)),
                       "the menu-bar app is already using the audio devices (pid 4242). Quit it first.")
    }

    func testAcquiringHasNothingToSay() {
        XCTAssertNil(lockRefusal(.acquired))
    }

    func testAnUnusableLockFileSaysWhy() {
        XCTAssertEqual(lockRefusal(.unavailable("Permission denied")),
                       "Could not take the session lock: Permission denied")
    }
}
