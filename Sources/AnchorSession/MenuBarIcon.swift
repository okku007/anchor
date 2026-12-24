import AnchorTracking

/// The four states the menu bar can show.
///
/// All from one SF Symbol family so they read as one object rather than four unrelated
/// glyphs, and all of it predates the macOS 14 floor.
public enum MenuBarIcon: String, Equatable, Sendable, CaseIterable {
    case off
    case tracking
    case noSensor
    case outputLost

    public var symbolName: String {
        switch self {
        case .off:        return "waveform.slash"
        case .tracking:   return "waveform"
        case .noSensor:   return "waveform.badge.magnifyingglass"
        case .outputLost: return "waveform.badge.exclamationmark"
        }
    }
}

/// Ordered by the size of the problem: switched off is not a problem, no audio is the
/// biggest one, and a missing sensor only matters once audio is fine.
public func menuBarIcon(engaged: Bool, snapshot: SessionSnapshot) -> MenuBarIcon {
    guard engaged else { return .off }
    guard snapshot.engineRunning else { return .outputLost }
    switch snapshot.tracking {
    case .tracking, .stalled:
        return .tracking
    case .removed, .searching:
        return .noSensor
    }
}
