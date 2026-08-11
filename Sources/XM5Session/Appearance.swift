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

/// The theme actually in force. Always one of two - there is no "unset" for a caller to
/// interpret, which is the whole point of resolving it here.
public enum Theme: Equatable, Sendable {
    case light
    case dark
}

/// The user's choice against what macOS is currently doing.
///
/// "Follow the system" is answered here rather than by leaving something unset. AppKit's
/// `NSAppearance` and SwiftUI's environment both have an absent value, they disagree
/// about what it means, and letting either of them decide is what made the window stick
/// on the wrong theme.
public func theme(_ choice: Appearance, systemIsDark: Bool) -> Theme {
    switch choice {
    case .system: return systemIsDark ? .dark : .light
    case .light:  return .light
    case .dark:   return .dark
    }
}
