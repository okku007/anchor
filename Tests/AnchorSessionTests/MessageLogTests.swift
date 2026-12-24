import XCTest
@testable import AnchorSession

/// The log is what makes a stranger's bug report usable, so it keeps the NEWEST
/// entries - a session that has been up for a week must not be a week of memory, and
/// must not be a week of history nobody can reach either.
final class MessageLogTests: XCTestCase {

    private func messages(_ texts: [String]) -> [SessionMessage] {
        texts.map { SessionMessage(text: $0) }
    }

    func testEntriesAppendInOrder() {
        let log = capped(messages(["one"]), adding: messages(["two"]), limit: 10)
        XCTAssertEqual(log.map(\.text), ["one", "two"])
    }

    func testTheOldestEntriesAreDroppedAtTheLimit() {
        let log = capped(messages(["one", "two", "three"]),
                         adding: messages(["four"]), limit: 3)
        XCTAssertEqual(log.map(\.text), ["two", "three", "four"])
    }

    func testABurstLargerThanTheLimitKeepsOnlyItsTail() {
        let log = capped(messages(["old"]),
                         adding: messages(["a", "b", "c", "d"]), limit: 2)
        XCTAssertEqual(log.map(\.text), ["c", "d"])
    }

    func testAddingNothingChangesNothing() {
        let log = capped(messages(["one"]), adding: [], limit: 3)
        XCTAssertEqual(log.map(\.text), ["one"])
    }
}
