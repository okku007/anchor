import XCTest
@testable import AnchorTracking
import AnchorRender

final class CalibrationStoreTests: XCTestCase {

    private func temporaryURL() -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("calibration-\(UUID().uuidString).json")
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private func write(_ json: String) -> URL {
        let url = temporaryURL()
        try? json.data(using: .utf8)!.write(to: url)
        return url
    }

    private let tilted = Vector3(x: sin(7 * Float.pi / 180), y: 0, z: cos(7 * Float.pi / 180))

    func testRoundTripsASavedAxis() throws {
        let url = temporaryURL()
        try saveCalibration(tilted, savedAt: "9 Aug", to: url)

        let loaded = try loadCalibration(from: url)
        XCTAssertEqual(loaded.axis.x, tilted.x, accuracy: 1e-6)
        XCTAssertEqual(loaded.axis.y, tilted.y, accuracy: 1e-6)
        XCTAssertEqual(loaded.axis.z, tilted.z, accuracy: 1e-6)
        XCTAssertEqual(loaded.savedAt, "9 Aug")
    }

    func testMissingFileIsUnreadable() {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("definitely-absent-\(UUID().uuidString).json")
        XCTAssertThrowsError(try loadCalibration(from: url)) { error in
            guard case CalibrationStoreError.unreadable = error else {
                return XCTFail("expected .unreadable, got \(error)")
            }
        }
    }

    func testRejectsCorruptJSON() {
        let url = write("{ not json at all")
        XCTAssertThrowsError(try loadCalibration(from: url)) { error in
            guard case CalibrationStoreError.unreadable = error else {
                return XCTFail("expected .unreadable, got \(error)")
            }
        }
    }

    func testRejectsUnsupportedVersion() {
        let url = write("""
        {"version":99,"axisX":0,"axisY":0,"axisZ":1,"savedAt":"9 Aug"}
        """)
        XCTAssertThrowsError(try loadCalibration(from: url)) { error in
            guard case CalibrationStoreError.unsupportedVersion(99) = error else {
                return XCTFail("expected .unsupportedVersion(99), got \(error)")
            }
        }
    }

    func testRejectsNonFiniteComponents() {
        // Written by hand because the encoder will not emit a bare NaN literal.
        let url = write("""
        {"version":1,"axisX":1e999,"axisY":0,"axisZ":1,"savedAt":"9 Aug"}
        """)
        XCTAssertThrowsError(try loadCalibration(from: url)) { error in
            switch error {
            case CalibrationStoreError.notFinite, CalibrationStoreError.unreadable:
                break   // either rejection is acceptable; both refuse to trust it
            default:
                XCTFail("expected .notFinite or .unreadable, got \(error)")
            }
        }
    }

    func testRejectsNonUnitLength() {
        let url = write("""
        {"version":1,"axisX":0,"axisY":0,"axisZ":0.5,"savedAt":"9 Aug"}
        """)
        XCTAssertThrowsError(try loadCalibration(from: url)) { error in
            guard case CalibrationStoreError.notUnitLength = error else {
                return XCTFail("expected .notUnitLength, got \(error)")
            }
        }
    }

    /// BUILD_SPEC §3.3 measured the real tilt at 6-7 degrees. An axis 41 degrees off
    /// vertical is a corrupt or mis-saved file, and trusting it tilts the soundfield
    /// permanently with nothing to explain why.
    func testRejectsAnAxisTooFarFromVertical() throws {
        let url = temporaryURL()
        let wild = Vector3(x: sin(41 * Float.pi / 180), y: 0, z: cos(41 * Float.pi / 180))
        try saveCalibration(wild, savedAt: "9 Aug", to: url)

        XCTAssertThrowsError(try loadCalibration(from: url)) { error in
            guard case CalibrationStoreError.tooFarFromVertical(let degrees) = error else {
                return XCTFail("expected .tooFarFromVertical, got \(error)")
            }
            XCTAssertEqual(degrees, 41, accuracy: 0.5)
        }
    }

    func testAcceptsTheMeasuredSevenDegreeTilt() throws {
        let url = temporaryURL()
        try saveCalibration(tilted, savedAt: "9 Aug", to: url)
        XCTAssertNoThrow(try loadCalibration(from: url))
    }

    func testSaveCreatesMissingDirectories() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("anchor-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("nested/calibration.json")

        try saveCalibration(tilted, savedAt: "9 Aug", to: url)
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
    }

    /// A failed save must not report itself as a failed *read*: the two happen at
    /// opposite ends of the session and the user acts on the message.
    func testFailedSaveReportsAWriteFailure() throws {
        let blocker = temporaryURL()
        try Data("not a directory".utf8).write(to: blocker)
        let url = blocker.appendingPathComponent("calibration.json")

        XCTAssertThrowsError(try saveCalibration(tilted, savedAt: "9 Aug", to: url)) { error in
            guard case CalibrationStoreError.unwritable = error else {
                return XCTFail("expected .unwritable, got \(error)")
            }
            XCTAssertTrue("\(error)".contains("could not be saved"), "got \(error)")
        }
    }

    func testDefaultURLLivesUnderApplicationSupport() {
        let url = defaultCalibrationURL()
        XCTAssertTrue(url.path.contains("Application Support"))
        XCTAssertTrue(url.path.hasSuffix("Anchor/calibration.json"))
    }
}
