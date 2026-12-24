import Foundation

/// On-disk layout of a preconverted HRIR table.
///
/// The file is produced by `tools/hrir-convert.py` and consumed here. Both sides
/// are little-endian and both must agree byte-for-byte, which is why the magic,
/// the header size and the hash are constants in one place rather than literals
/// at each end.
public enum HRIRFormat {
    public static let magic: [UInt8] = Array("XM5HRIR\0".utf8)
    public static let headerBytes = 128
    public static let version: UInt32 = 1
}

/// FNV-1a, 64-bit. Chosen over CRC or a cryptographic digest because it is ten
/// lines, has no dependency, and the threat model is a truncated or
/// half-regenerated file — not an adversary.
public func fnv1a64(_ bytes: UnsafeRawBufferPointer) -> UInt64 {
    var hash: UInt64 = 0xcbf2_9ce4_8422_2325
    for byte in bytes {
        hash ^= UInt64(byte)
        hash = hash &* 0x0000_0100_0000_01b3
    }
    return hash
}

public struct HRIRTableHeader {
    public let version: UInt32
    public let taps: Int
    public let sampleRate: Double
    public let azCount: Int
    public let azStepDeg: Float
    public let elCount: Int
    public let elStepDeg: Float
    public let elStartDeg: Float
    public let subject: String
    public let payloadBytes: UInt64
    public let payloadHash: UInt64

    public init(version: UInt32, taps: Int, sampleRate: Double,
                azCount: Int, azStepDeg: Float,
                elCount: Int, elStepDeg: Float, elStartDeg: Float,
                subject: String, payloadBytes: UInt64, payloadHash: UInt64) {
        self.version = version
        self.taps = taps
        self.sampleRate = sampleRate
        self.azCount = azCount
        self.azStepDeg = azStepDeg
        self.elCount = elCount
        self.elStepDeg = elStepDeg
        self.elStartDeg = elStartDeg
        self.subject = subject
        self.payloadBytes = payloadBytes
        self.payloadHash = payloadHash
    }
}

public enum HRIRTableError: Error, CustomStringConvertible {
    case tooShort(Int)
    case badMagic
    case unsupportedVersion(UInt32)
    case invalidDimensions(taps: Int, azCount: Int, elCount: Int)
    case payloadSizeMismatch(declared: UInt64, actual: UInt64)
    case payloadHashMismatch(declared: UInt64, actual: UInt64)
    case unreadable(String)

    public var description: String {
        switch self {
        case .tooShort(let bytes):
            return "HRIR table is \(bytes) bytes, shorter than its \(HRIRFormat.headerBytes)-byte header."
        case .badMagic:
            return "HRIR table does not start with the expected magic; this is not an .hrir file."
        case .unsupportedVersion(let version):
            return "HRIR table declares format version \(version); this build reads version \(HRIRFormat.version)."
        case .invalidDimensions(let taps, let azCount, let elCount):
            return """
            HRIR table declares impossible dimensions (taps \(taps), azimuths \(azCount), \
            elevations \(elCount)). Every one of these becomes an array index on the audio \
            thread, so the table is rejected rather than trusted.
            """
        case .payloadSizeMismatch(let declared, let actual):
            return "HRIR table declares a \(declared)-byte payload but carries \(actual) bytes; the file is truncated or corrupt."
        case .payloadHashMismatch(let declared, let actual):
            return """
            HRIR table payload hash is \(actual), not the declared \(declared). Regenerate it \
            with tools/hrir-convert.py.
            """
        case .unreadable(let reason):
            return "HRIR table could not be read: \(reason)"
        }
    }
}

/// Encodes a table. Used by tests and as the normative reference the Python
/// writer is checked against; the shipped binary is produced by the converter,
/// not by this function.
public func encodeHRIRTable(header: HRIRTableHeader, payload: [Float]) -> Data {
    var data = Data(capacity: HRIRFormat.headerBytes + payload.count * 4)
    data.append(contentsOf: HRIRFormat.magic)                     // 0
    data.append(littleEndian: header.version)                     // 8
    data.append(littleEndian: UInt32(header.taps))                // 12
    data.append(littleEndian: header.sampleRate.bitPattern)       // 16
    data.append(littleEndian: UInt32(header.azCount))             // 24
    data.append(littleEndian: header.azStepDeg.bitPattern)        // 28
    data.append(littleEndian: UInt32(header.elCount))             // 32
    data.append(littleEndian: header.elStepDeg.bitPattern)        // 36
    data.append(littleEndian: header.elStartDeg.bitPattern)       // 40

    var subject = Array(header.subject.utf8.prefix(36))            // 44
    subject.append(contentsOf: [UInt8](repeating: 0, count: 36 - subject.count))
    data.append(contentsOf: subject)

    data.append(littleEndian: header.payloadBytes)                // 80
    data.append(littleEndian: header.payloadHash)                 // 88
    data.append(contentsOf: [UInt8](repeating: 0, count: 32))     // 96 reserved
    precondition(data.count == HRIRFormat.headerBytes)

    payload.withUnsafeBytes { data.append(contentsOf: $0) }       // 128
    return data
}

extension Data {
    fileprivate mutating func append<T: FixedWidthInteger>(littleEndian value: T) {
        var little = value.littleEndian
        Swift.withUnsafeBytes(of: &little) { append(contentsOf: $0) }
    }
}
