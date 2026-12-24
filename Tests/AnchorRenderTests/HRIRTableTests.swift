import XCTest
@testable import AnchorRender

final class HRIRTableTests: XCTestCase {

    /// A tiny but structurally valid table: 4 taps, 3 azimuths, 2 elevations.
    /// Small enough to reason about by hand, large enough that every index
    /// arithmetic path is exercised.
    private func makeHeader(taps: Int = 4,
                            azCount: Int = 3,
                            elCount: Int = 2,
                            sampleRate: Double = 44100,
                            payloadBytes: UInt64? = nil,
                            payloadHash: UInt64? = nil,
                            version: UInt32 = HRIRFormat.version) -> (HRIRTableHeader, [Float]) {
        let floats = taps * 2 * azCount * elCount
        let payload = (0..<floats).map { Float($0) / 100 }
        var hash: UInt64 = 0
        payload.withUnsafeBytes { hash = fnv1a64($0) }
        let header = HRIRTableHeader(
            version: version,
            taps: taps,
            sampleRate: sampleRate,
            azCount: azCount,
            azStepDeg: 120,
            elCount: elCount,
            elStepDeg: 90,
            elStartDeg: -90,
            subject: "TEST-SUBJECT",
            payloadBytes: payloadBytes ?? UInt64(floats * 4),
            payloadHash: payloadHash ?? hash
        )
        return (header, payload)
    }

    private func write(_ data: Data) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("hrir-\(UUID().uuidString).bin")
        try data.write(to: url)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    func testRoundTripsAValidTable() throws {
        let (header, payload) = makeHeader()
        let url = try write(encodeHRIRTable(header: header, payload: payload))

        let table = try HRIRTable(contentsOf: url)

        XCTAssertEqual(table.header.version, HRIRFormat.version)
        XCTAssertEqual(table.header.taps, 4)
        XCTAssertEqual(table.header.azCount, 3)
        XCTAssertEqual(table.header.elCount, 2)
        XCTAssertEqual(table.header.sampleRate, 44100)
        XCTAssertEqual(table.header.azStepDeg, 120)
        XCTAssertEqual(table.header.elStepDeg, 90)
        XCTAssertEqual(table.header.elStartDeg, -90)
        XCTAssertEqual(table.header.subject, "TEST-SUBJECT")
        XCTAssertEqual(table.floatCount, payload.count)
        for i in 0..<payload.count {
            XCTAssertEqual(table.payload[i], payload[i], "float \(i)")
        }
    }

    func testRejectsFileShorterThanItsHeader() throws {
        let url = try write(Data(repeating: 0, count: 64))
        XCTAssertThrowsError(try HRIRTable(contentsOf: url)) { error in
            guard case HRIRTableError.tooShort(64) = error else {
                return XCTFail("expected .tooShort(64), got \(error)")
            }
        }
    }

    func testRejectsBadMagic() throws {
        let (header, payload) = makeHeader()
        var data = encodeHRIRTable(header: header, payload: payload)
        data[0] = 0x58 &+ 1
        let url = try write(data)
        XCTAssertThrowsError(try HRIRTable(contentsOf: url)) { error in
            guard case HRIRTableError.badMagic = error else {
                return XCTFail("expected .badMagic, got \(error)")
            }
        }
    }

    func testRejectsUnsupportedVersion() throws {
        let (header, payload) = makeHeader(version: 99)
        let url = try write(encodeHRIRTable(header: header, payload: payload))
        XCTAssertThrowsError(try HRIRTable(contentsOf: url)) { error in
            guard case HRIRTableError.unsupportedVersion(99) = error else {
                return XCTFail("expected .unsupportedVersion(99), got \(error)")
            }
        }
    }

    func testRejectsZeroTaps() throws {
        // A zero or absurd dimension must die at load. Surviving into
        // BinauralState makes it an out-of-bounds read inside an IOProc,
        // which is a crash with no useful backtrace.
        let (header, payload) = makeHeader()
        let broken = HRIRTableHeader(
            version: header.version, taps: 0, sampleRate: header.sampleRate,
            azCount: header.azCount, azStepDeg: header.azStepDeg,
            elCount: header.elCount, elStepDeg: header.elStepDeg,
            elStartDeg: header.elStartDeg, subject: header.subject,
            payloadBytes: header.payloadBytes, payloadHash: header.payloadHash)
        let url = try write(encodeHRIRTable(header: broken, payload: payload))
        XCTAssertThrowsError(try HRIRTable(contentsOf: url)) { error in
            guard case HRIRTableError.invalidDimensions = error else {
                return XCTFail("expected .invalidDimensions, got \(error)")
            }
        }
    }

    func testRejectsSingleElevationRow() throws {
        // Bilinear interpolation needs two elevation rows to blend between.
        let (header, payload) = makeHeader()
        let broken = HRIRTableHeader(
            version: header.version, taps: header.taps, sampleRate: header.sampleRate,
            azCount: header.azCount, azStepDeg: header.azStepDeg,
            elCount: 1, elStepDeg: header.elStepDeg,
            elStartDeg: header.elStartDeg, subject: header.subject,
            payloadBytes: header.payloadBytes, payloadHash: header.payloadHash)
        let url = try write(encodeHRIRTable(header: broken, payload: payload))
        XCTAssertThrowsError(try HRIRTable(contentsOf: url)) { error in
            guard case HRIRTableError.invalidDimensions = error else {
                return XCTFail("expected .invalidDimensions, got \(error)")
            }
        }
    }

    func testRejectsPayloadSizeDisagreeingWithFile() throws {
        let (header, payload) = makeHeader(payloadBytes: 999_999)
        let url = try write(encodeHRIRTable(header: header, payload: payload))
        XCTAssertThrowsError(try HRIRTable(contentsOf: url)) { error in
            guard case HRIRTableError.payloadSizeMismatch = error else {
                return XCTFail("expected .payloadSizeMismatch, got \(error)")
            }
        }
    }

    func testRejectsWrongPayloadHash() throws {
        let (header, payload) = makeHeader(payloadHash: 0xDEAD_BEEF)
        let url = try write(encodeHRIRTable(header: header, payload: payload))
        XCTAssertThrowsError(try HRIRTable(contentsOf: url)) { error in
            guard case HRIRTableError.payloadHashMismatch = error else {
                return XCTFail("expected .payloadHashMismatch, got \(error)")
            }
        }
    }

    func testFNV1aMatchesKnownVector() {
        // The published FNV-1a 64 digest of "hello" — pins the hash so the
        // Python writer and the Swift reader cannot silently disagree.
        var digest: UInt64 = 0
        Array("hello".utf8).withUnsafeBytes { digest = fnv1a64($0) }
        XCTAssertEqual(digest, 0xa430_d846_80aa_bd0b)
    }
}
