import AnchorLatency
import AnchorTracking

public enum OrientationSource: Equatable, Sendable {
    case sensor
    case keyboard
}

/// One line for the user, and where it goes relative to whatever the front-end is
/// already drawing.
///
/// The placement travels with the message because the two kinds are not
/// interchangeable in a terminal: `.newLine` leaves the status line standing and
/// prints below it, `.replacingCurrentLine` wipes it first. The render command has
/// always drawn calibration messages the first way and everything else the second,
/// and a front-end with no status line can ignore the field entirely.
public struct SessionMessage: Equatable, Sendable {
    public enum Placement: Equatable, Sendable {
        case newLine
        case replacingCurrentLine
    }

    public var text: String
    public var placement: Placement

    public init(text: String, placement: Placement = .replacingCurrentLine) {
        self.text = text
        self.placement = placement
    }
}

/// One frame of everything a front-end needs. A value type so a UI can diff it and
/// a terminal can format it, with no access to the live engine.
public struct SessionSnapshot: Equatable, Sendable {
    public var inputName: String = ""
    public var outputName: String = ""
    public var tracking: TrackingState = .searching
    public var reportsPerSecond: Double = 0
    public var yawDegrees: Float = 0
    public var pitchDegrees: Float = 0
    public var rollDegrees: Float = 0
    public var bypassed: Bool = false
    public var source: OrientationSource = .sensor
    public var engineRunning: Bool = false
    public var underruns: UInt64 = 0
    public var rtTotal: UInt32 = 0
    public var rtWhileRendering: UInt32 = 0
    public var outputRestarts: Int = 0
    public var calibrationLabel: String = "none"
    public var calibratingSecondsRemaining: Double? = nil

    /// The buds' own hardware volume, and BlackHole's — the two gain stages in
    /// series between an app and the ears. Nil for either means no session, or a
    /// device with no volume control, which is a normal state rather than an error.
    public var outputVolume: Double? = nil
    public var systemVolume: Double? = nil

    public init() {}
}

/// Why a session could not be built or started.
///
/// Carries the exit code as well as the text because the render command has always
/// used a distinct code per failure, and scripts around it read them. A front-end
/// with no exit code to report can ignore it and show `message`.
public enum SessionStartupError: Error, CustomStringConvertible {
    case hrirTableMissing
    case hrirTableUnreadable(String)
    case hrirSampleRateMismatch(tableRate: Double, sessionRate: Double)
    case devicesMissing
    case handsFreeProfile(String, HFPStatus)
    case engineUnavailable(String)

    public var message: String {
        switch self {
        case .hrirTableMissing:
            return """
            No HRIR table found. The bundled resource is missing from this build.
            Generate it with tools/hrir-convert.py, or point at one with --hrir <path>.
            """
        case .hrirTableUnreadable(let reason):
            return reason
        case .hrirSampleRateMismatch(let tableRate, let sessionRate):
            return """
            HRIR table is for \(tableRate) Hz but this run needs \(sessionRate) Hz.
            No resampler exists at runtime by design — regenerate the table instead.
            """
        case .devicesMissing:
            return "Required devices missing. Run `anchor devices` to check."
        case .handsFreeProfile(let name, let status):
            return "\(EngineError.hfpDetected(name, status))"
        case .engineUnavailable(let reason):
            return reason
        }
    }

    /// The process exit code the CLI has always used for this failure.
    public var exitCode: Int32 {
        switch self {
        case .hrirTableMissing, .hrirTableUnreadable: return 9
        case .hrirSampleRateMismatch:                 return 10
        case .devicesMissing:                         return 3
        case .handsFreeProfile:                       return 7
        case .engineUnavailable:                      return 5
        }
    }

    public var description: String { message }
}
