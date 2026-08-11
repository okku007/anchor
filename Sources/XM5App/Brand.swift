import AppKit
import CoreText
import SwiftUI

/// The SlothieSmooth design system, ported rather than consumed.
///
/// The system itself is CSS custom properties, a React kit and Lucide from a CDN, none
/// of which has a path into SwiftUI. What ports is the language: the paint names, the
/// radius and spacing scales, the damped motion, and JetBrains Mono. Values are copied
/// verbatim from `colors_and_type.css` so they can be diffed against it later.
///
/// Used by the window only. The popover is deliberately native - it sits beside Wi-Fi
/// and volume, and should look like it belongs there.
enum Brand {

    // MARK: Paint

    static let sage      = Color(hex: 0xBFDCC9)   // hero, dark surfaces
    static let sageDark  = Color(hex: 0x4E7761)   // AA on cream, light surfaces
    static let charcoal  = Color(hex: 0x1E2020)   // "nardo"
    static let cream     = Color(hex: 0xF3EFE4)   // "alpine"

    // MARK: Semantic, resolved per appearance

    /// Two themes, not five: `nardo` in dark, `cream` in light. The window picks between
    /// them (see `Appearance`); inventing more paint is the weight with no payoff.
    static let windowBackground = dynamic(light: 0xF3EFE4, dark: 0x1E2020)
    static let panel            = dynamic(light: 0xFBF8F0, dark: 0x252828)
    static let sunken           = dynamic(light: 0xECE6D7, dark: 0x151717)
    static let text             = dynamic(light: 0x1C1F1F, dark: 0xEDEFE9)
    static let textMuted        = dynamic(light: 0x4D5252, dark: 0xB6BCB7)
    static let textSubtle       = dynamic(light: 0x73797A, dark: 0x878C88)
    static let accent           = dynamic(light: 0x4E7761, dark: 0xBFDCC9)
    static let warning          = dynamic(light: 0xB88430, dark: 0xF0C27A)
    static let danger           = dynamic(light: 0xA43E2B, dark: 0xE27962)

    /// A panel seam you can feel but not see.
    static let hairline = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.isDark ? NSColor(white: 0.93, alpha: 0.10)
                          : NSColor(white: 0.11, alpha: 0.12)
    })

    // MARK: Scales

    enum Radius {
        static let xs: CGFloat = 6    // chips
        static let sm: CGFloat = 10   // buttons, fields
        static let md: CGFloat = 14   // list items
        static let lg: CGFloat = 20   // panels
        static let xl: CGFloat = 28   // hero blocks
    }

    enum Space {
        static let s1: CGFloat = 4
        static let s2: CGFloat = 8
        static let s3: CGFloat = 12
        static let s4: CGFloat = 16
        static let s5: CGFloat = 24
        static let s6: CGFloat = 32
    }

    /// Damped like a well-tuned suspension. No springs, no bounce-back.
    enum Motion {
        static let fast = Animation.timingCurve(0.22, 0.61, 0.36, 1, duration: 0.14)
        static let base = Animation.timingCurve(0.22, 0.61, 0.36, 1, duration: 0.22)
        static let slow = Animation.timingCurve(0.65, 0, 0.35, 1, duration: 0.42)
    }

    // MARK: Type

    /// Registers the bundled faces with the process.
    ///
    /// Registration rather than an `ATSApplicationFontsPath` Info.plist key, because the
    /// same code then works under `swift run` where there is no bundle at all.
    static func registerFonts() {
        guard let directory = Bundle.module.url(forResource: "Resources", withExtension: nil)?
            .appendingPathComponent("Fonts"),
              let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path)
        else { return }
        for name in names where name.hasSuffix(".ttf") {
            CTFontManagerRegisterFontsForURL(directory.appendingPathComponent(name) as CFURL,
                                             .process, nil)
        }
    }

    /// JetBrains Mono, with tabular figures so a live readout does not jitter as digits
    /// change width. The whole point of putting it on the gauges.
    static func mono(_ size: CGFloat, _ weight: Font.Weight = .regular) -> Font {
        let face: String
        switch weight {
        case .medium:   face = "JetBrainsMono-Medium"
        case .semibold: face = "JetBrainsMono-SemiBold"
        case .bold:     face = "JetBrainsMono-Bold"
        default:        face = "JetBrainsMono-Regular"
        }
        return .custom(face, fixedSize: size).monospacedDigit()
    }

    // MARK: Helpers

    private static func dynamic(light: UInt32, dark: UInt32) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            NSColor(hex: appearance.isDark ? dark : light)
        })
    }
}

private extension NSAppearance {
    var isDark: Bool {
        bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
    }
}

private extension NSColor {
    convenience init(hex: UInt32) {
        self.init(srgbRed: Double((hex >> 16) & 0xFF) / 255,
                  green: Double((hex >> 8) & 0xFF) / 255,
                  blue: Double(hex & 0xFF) / 255,
                  alpha: 1)
    }
}

private extension Color {
    init(hex: UInt32) {
        self.init(nsColor: NSColor(hex: hex))
    }
}
