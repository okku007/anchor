import XCTest
@testable import AnchorLatency

final class RoutingMarkerStoreTests: XCTestCase {

    private func temporaryURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("routing-\(UUID().uuidString).json")
    }

    func testASavedMarkerRoundTrips() throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let store = RoutingMarkerStore(url: url)

        try store.save(RoutingMarker(previousDeviceUID: "BuiltInSpeakerDevice"))

        XCTAssertEqual(store.load(), RoutingMarker(previousDeviceUID: "BuiltInSpeakerDevice"))
    }

    func testNoFileMeansNoMarker() {
        XCTAssertNil(RoutingMarkerStore(url: temporaryURL()).load())
    }

    func testClearRemovesIt() throws {
        let url = temporaryURL()
        let store = RoutingMarkerStore(url: url)
        try store.save(RoutingMarker(previousDeviceUID: "BuiltInSpeakerDevice"))

        store.clear()

        XCTAssertNil(store.load())
    }

    func testGarbageOnDiskReadsAsNoMarker() throws {
        // A truncated write from a crash must not throw on the next launch. Losing
        // the marker costs one manual output change; throwing costs the launch.
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url) }
        try Data("{not json".utf8).write(to: url)

        XCTAssertNil(RoutingMarkerStore(url: url).load())
    }
}
