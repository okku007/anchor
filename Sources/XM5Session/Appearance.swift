/// Which of the two themes the window wears.
///
/// The window only. The popover is deliberately native and follows macOS whatever is
/// chosen here, because it opens beside Wi-Fi and volume and has to look like it belongs
/// there.
///
/// Not a theme picker: both themes already exist and this only chooses between them.
public enum Appearance: String, CaseIterable, Equatable, Sendable {
    /// First, and the default: following macOS is the only setting that keeps tracking
    /// the user's day and night.
    case system
    case light
    case dark

    public var stored: String { rawValue }

    /// Anything unrecognised follows the system, because the stored value outlives the
    /// build that wrote it.
    public init(stored: String?) {
        self = stored.flatMap(Appearance.init(rawValue:)) ?? .system
    }
}
