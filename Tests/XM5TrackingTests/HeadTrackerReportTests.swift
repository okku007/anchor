import XCTest
@testable import XM5Tracking
import XM5Render

final class HeadTrackerReportTests: XCTestCase {

    /// Builds a report the way the device does: report ID, three little-endian
    /// int16 rotation-vector components, six zero gyro bytes, a reset counter.
    private func makeReport(x: Int16, y: Int16, z: Int16, resetCounter: UInt8 = 7) -> [UInt8] {
        var bytes: [UInt8] = [0x01]
        for value in [x, y, z] {
            let raw = UInt16(bitPattern: value)
            bytes.append(UInt8(raw & 0xFF))
            bytes.append(UInt8(raw >> 8))
        }
        bytes.append(contentsOf: [UInt8](repeating: 0, count: 6))   // gyro, always zero
        bytes.append(resetCounter)
        return bytes
    }

    private func decode(_ bytes: [UInt8]) throws -> HeadTrackerReport {
        try bytes.withUnsafeBufferPointer {
            try decodeHeadTrackerReport($0.baseAddress!, bytes.count)
        }
    }

    func testDecodesAKnownReport() throws {
        // 32767 is full scale = pi radians (BUILD_SPEC 2.5).
        let report = try decode(makeReport(x: 32767, y: 0, z: -16384))
        XCTAssertEqual(report.vx, .pi, accuracy: 1e-4)
        XCTAssertEqual(report.vy, 0, accuracy: 1e-6)
        XCTAssertEqual(report.vz, -.pi / 2, accuracy: 1e-3)
        XCTAssertEqual(report.resetCounter, 7)
    }

    /// BUILD_SPEC 2.5's off-by-one warning: parsing from offset 0 instead of 1
    /// yields plausible-but-wrong noise rather than an obvious failure. This pins
    /// the offset by making the two readings disagree.
    func testPayloadStartsAtOffsetOneNotZero() throws {
        var bytes = makeReport(x: 0, y: 0, z: 0)
        bytes[1] = 0xFF
        bytes[2] = 0x7F      // x = 32767 -> pi
        let report = try decode(bytes)
        XCTAssertEqual(report.vx, .pi, accuracy: 1e-4,
                       "x must come from bytes 1..2; reading from byte 0 folds the report ID in")
    }

    func testDecodesNegativeComponents() throws {
        let report = try decode(makeReport(x: -32768, y: -1, z: 1))
        XCTAssertLessThan(report.vx, 0)
        XCTAssertLessThan(report.vy, 0)
        XCTAssertGreaterThan(report.vz, 0)
    }

    func testRejectsShortReport() {
        let bytes = [UInt8](repeating: 0, count: 7)
        XCTAssertThrowsError(try decode(bytes)) { error in
            guard case HeadTrackerReportError.tooShort(7) = error else {
                return XCTFail("expected .tooShort(7), got \(error)")
            }
        }
    }

    func testRejectsWrongReportID() {
        var bytes = makeReport(x: 0, y: 0, z: 0)
        bytes[0] = 0x02
        XCTAssertThrowsError(try decode(bytes)) { error in
            guard case HeadTrackerReportError.wrongReportID(0x02) = error else {
                return XCTFail("expected .wrongReportID(2), got \(error)")
            }
        }
    }

    func testZeroRotationVectorBecomesIdentity() throws {
        let report = try decode(makeReport(x: 0, y: 0, z: 0))
        let q = quaternion(from: report)
        XCTAssertEqual(q.w, 1, accuracy: 1e-6)
        XCTAssertEqual(q.x, 0, accuracy: 1e-6)
    }

    func testQuaternionMatchesTheAxisAngleFormula() throws {
        // Half scale about z = pi/2 radians about the up axis.
        let report = try decode(makeReport(x: 0, y: 0, z: 16384))
        let q = quaternion(from: report)
        XCTAssertEqual(q.w, cos(Float.pi / 4), accuracy: 1e-3)
        XCTAssertEqual(q.z, sin(Float.pi / 4), accuracy: 1e-3)
    }
}
