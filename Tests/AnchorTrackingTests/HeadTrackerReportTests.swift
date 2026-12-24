import XCTest
@testable import AnchorTracking
import AnchorRender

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
        // 32767 is full scale = pi radians (BUILD_SPEC 2.5). The divisor is 32767,
        // not 32768, so this is one of the few raw values where the two divisors
        // don't disagree — the tight tolerance is what keeps this test from
        // accidentally passing for either. See the -16384 case below for a value
        // that actually distinguishes them.
        let report = try decode(makeReport(x: 32767, y: 0, z: -16384))
        XCTAssertEqual(report.vx, .pi, accuracy: 1e-6)
        XCTAssertEqual(report.vy, 0, accuracy: 1e-6)
        // Half scale is NOT exactly -pi/2: the divisor is 32767 but full scale is
        // 32768 in magnitude, so the mapping is asymmetric. -16384/32767*pi rounds
        // to -1.5708443 in Float32, about 4.79e-5 away from -pi/2 (-1.5707964).
        // Asserting against -.pi/2 at a loose tolerance is exactly what a wrong
        // /32768 divisor would also satisfy exactly, hiding the bug; asserting the
        // true derived value is what actually pins the divisor.
        XCTAssertEqual(report.vz, -1.5708443, accuracy: 1e-6)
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
        XCTAssertEqual(report.vx, .pi, accuracy: 1e-6,
                       "x must come from bytes 1..2; reading from byte 0 folds the report ID in")
    }

    func testDecodesNegativeComponents() throws {
        // Sign-only assertions pass under any monotonic scale, including a wrong
        // one. Exact Float32 values pin the divisor: -32768/32767*pi lands
        // 9.584e-5 *past* -pi, a real, otherwise-undocumented consequence of the
        // divisor being asymmetric with the raw range.
        let report = try decode(makeReport(x: -32768, y: -1, z: 1))
        XCTAssertEqual(report.vx, -3.1416886, accuracy: 1e-6)
        XCTAssertEqual(report.vy, -9.587673e-05, accuracy: 1e-6)
        XCTAssertEqual(report.vz, 9.587673e-05, accuracy: 1e-6)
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
        // All four components: asserting only w and x would let a NaN in y or z
        // through undetected.
        XCTAssertEqual(q.w, 1, accuracy: 1e-6)
        XCTAssertEqual(q.x, 0, accuracy: 1e-6)
        XCTAssertEqual(q.y, 0, accuracy: 1e-6)
        XCTAssertEqual(q.z, 0, accuracy: 1e-6)
    }

    func testQuaternionMatchesTheAxisAngleFormula() throws {
        // Half scale about z. Because the divisor is 32767, not 32768, the
        // rotation vector's z is 1.5708443 rad, not exactly pi/2 (1.5707964) —
        // see testDecodesAKnownReport. cos(pi/4) and sin(pi/4) are what a wrong
        // /32768 divisor would produce exactly, so asserting against them (even
        // tightly) can't distinguish the two; the true derived values can.
        let report = try decode(makeReport(x: 0, y: 0, z: 16384))
        let q = quaternion(from: report)
        XCTAssertEqual(q.w, 0.7070898, accuracy: 1e-6)
        XCTAssertEqual(q.z, 0.7071238, accuracy: 1e-6)
    }

    func testHeadTrackerReportLengthIsFourteen() {
        // A decoder that used 13 instead of 14 would still pass every other test
        // here (fixtures are always exactly 14 bytes); pin the constant directly.
        XCTAssertEqual(headTrackerReportLength, 14)
    }

    /// Zero-filled gyro bytes in every other fixture make an accidental read of
    /// them invisible. Fill bytes 7...12 with a non-zero pattern and confirm the
    /// decoded rotation vector and reset counter don't move.
    func testGyroBytesAreIgnored() throws {
        let zeroGyro = makeReport(x: 12345, y: -6789, z: 1111)
        var nonzeroGyro = zeroGyro
        for offset in 7...12 {
            nonzeroGyro[offset] = 0xFF
        }
        let a = try decode(zeroGyro)
        let b = try decode(nonzeroGyro)
        XCTAssertEqual(a.vx, b.vx)
        XCTAssertEqual(a.vy, b.vy)
        XCTAssertEqual(a.vz, b.vz)
        XCTAssertEqual(a.resetCounter, b.resetCounter)
    }

    /// The `>=` length guard deliberately accepts reports longer than 14 bytes —
    /// real HID reads can hand back a padded buffer. Pin that trailing bytes
    /// beyond offset 13 are neither required nor read.
    func testAcceptsAReportLongerThanTheMinimumLength() throws {
        let minimal = makeReport(x: 100, y: -200, z: 300)
        var padded = minimal
        padded.append(0xAB)
        let a = try decode(minimal)
        let b = try decode(padded)
        XCTAssertEqual(a.vx, b.vx)
        XCTAssertEqual(a.vy, b.vy)
        XCTAssertEqual(a.vz, b.vz)
        XCTAssertEqual(a.resetCounter, b.resetCounter)
    }
}
