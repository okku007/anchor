import Foundation

/// A validated HRIR table held in resident memory.
///
/// **Not memory-mapped, deliberately.** `mmap` would avoid the copy, but a mapped
/// page faults in on first touch — and first touch happens on the audio thread,
/// when the head turns to a direction not yet rendered. A page fault is a
/// potentially disk-backed, unbounded-latency operation on a real-time thread, and
/// the malloc trap cannot see it because it is not an allocation. Reading eagerly
/// on the main thread costs 12.8 MB of resident memory and guarantees every page is
/// present and warm before any IOProc starts. Do not "optimise" this to `mmap`.
///
/// This is a class and holds a `String`, so it is **not** POD and must never be
/// reachable from an IOProc. `BinauralState` copies out the scalar fields and the
/// payload pointer; that POD snapshot is what the audio thread sees.
public final class HRIRTable {
    public let header: HRIRTableHeader
    public let payload: UnsafeMutablePointer<Float>
    public let floatCount: Int

    public init(contentsOf url: URL) throws {
        let data: Data
        do {
            data = try Data(contentsOf: url, options: [.uncached])
        } catch {
            throw HRIRTableError.unreadable(error.localizedDescription)
        }

        guard data.count >= HRIRFormat.headerBytes else {
            throw HRIRTableError.tooShort(data.count)
        }
        guard Array(data[0..<8]) == HRIRFormat.magic else {
            throw HRIRTableError.badMagic
        }

        func u32(_ offset: Int) -> UInt32 {
            data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self) }
        }
        func u64(_ offset: Int) -> UInt64 {
            data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: UInt64.self) }
        }
        func f32(_ offset: Int) -> Float {
            Float(bitPattern: u32(offset))
        }

        let version = u32(8)
        guard version == HRIRFormat.version else {
            throw HRIRTableError.unsupportedVersion(version)
        }

        let taps = Int(u32(12))
        let azCount = Int(u32(24))
        let elCount = Int(u32(32))
        // Upper bounds are as load-bearing as the lower ones: a plausible-looking
        // but enormous dimension would multiply into an allocation request that
        // either fails or succeeds and then indexes nonsense.
        guard taps > 0, taps <= 8192,
              azCount >= 2, azCount <= 4096,
              elCount >= 2, elCount <= 4096 else {
            throw HRIRTableError.invalidDimensions(taps: taps, azCount: azCount, elCount: elCount)
        }

        let subjectBytes = Array(data[44..<80]).prefix { $0 != 0 }
        let declaredBytes = u64(80)
        let declaredHash = u64(88)
        let actualBytes = UInt64(data.count - HRIRFormat.headerBytes)
        let expectedFloats = taps * 2 * azCount * elCount

        guard declaredBytes == actualBytes,
              declaredBytes == UInt64(expectedFloats * 4) else {
            throw HRIRTableError.payloadSizeMismatch(declared: declaredBytes, actual: actualBytes)
        }

        var actualHash: UInt64 = 0
        data.withUnsafeBytes { raw in
            let body = UnsafeRawBufferPointer(rebasing: raw[HRIRFormat.headerBytes..<raw.count])
            actualHash = fnv1a64(body)
        }
        guard actualHash == declaredHash else {
            throw HRIRTableError.payloadHashMismatch(declared: declaredHash, actual: actualHash)
        }

        self.header = HRIRTableHeader(
            version: version,
            taps: taps,
            sampleRate: Double(bitPattern: u64(16)),
            azCount: azCount,
            azStepDeg: f32(28),
            elCount: elCount,
            elStepDeg: f32(36),
            elStartDeg: f32(40),
            subject: String(decoding: subjectBytes, as: UTF8.self),
            payloadBytes: declaredBytes,
            payloadHash: declaredHash
        )
        self.floatCount = expectedFloats
        self.payload = UnsafeMutablePointer<Float>.allocate(capacity: expectedFloats)
        data.withUnsafeBytes { raw in
            _ = memcpy(self.payload,
                       raw.baseAddress!.advanced(by: HRIRFormat.headerBytes),
                       expectedFloats * 4)
        }
    }

    deinit {
        payload.deallocate()
    }
}

/// URL of the bundled default table, or nil if the resource is missing.
///
/// The subject is discovered rather than hardcoded so that swapping the shipped
/// subject is a converter re-run plus a file replacement, with no Swift change.
public func hrirResourceURL() -> URL? {
    guard let directory = Bundle.module.url(forResource: "Resources", withExtension: nil),
          let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path)
    else { return nil }
    return names
        .filter { $0.hasSuffix(".hrir") }
        .sorted()
        .first
        .map { directory.appendingPathComponent($0) }
}
