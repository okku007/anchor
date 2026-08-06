import Darwin

/// Conversions between mach host ticks and wall-clock time.
///
/// CoreAudio reports every timestamp in host ticks, whose relationship to
/// nanoseconds is machine-dependent and must be read from the kernel once.
public enum HostTime {

    private static let timebase: mach_timebase_info_data_t = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return info
    }()

    /// Current host tick count. Real-time safe.
    @inline(__always)
    public static func now() -> UInt64 {
        mach_absolute_time()
    }

    public static func nanoseconds(fromTicks ticks: UInt64) -> Double {
        Double(ticks) * Double(timebase.numer) / Double(timebase.denom)
    }

    public static func seconds(fromTicks ticks: UInt64) -> Double {
        nanoseconds(fromTicks: ticks) / 1_000_000_000
    }

    public static func ticks(fromSeconds seconds: Double) -> Double {
        seconds * 1_000_000_000 * Double(timebase.denom) / Double(timebase.numer)
    }

    /// Host ticks spanned by a single audio frame at the given rate.
    public static func ticksPerFrame(sampleRate: Double) -> Double {
        ticks(fromSeconds: 1.0 / sampleRate)
    }
}
