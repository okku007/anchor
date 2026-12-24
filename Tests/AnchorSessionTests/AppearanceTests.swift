import XCTest
@testable import AnchorSession

/// The stored value outlives the build that wrote it: someone flips to dark, upgrades,
/// and the app must not be confused by a string this version has never heard of.
final class AppearanceTests: XCTestCase {

    func testEachChoiceSurvivesTheRoundTrip() {
        for appearance in Appearance.allCases {
            XCTAssertEqual(Appearance(stored: appearance.stored), appearance)
        }
    }

    func testNeverChosenMeansFollowTheSystem() {
        XCTAssertEqual(Appearance(stored: nil), .system)
    }

    func testAnUnrecognisedChoiceFallsBackToTheSystem() {
        XCTAssertEqual(Appearance(stored: "solarized"), .system)
    }

    /// Following macOS is the only setting that keeps tracking the user's day and night.
    func testTheSystemIsTheDefault() {
        XCTAssertEqual(Appearance.allCases.first, .system)
    }
}

/// One resolved answer, never an absent one.
///
/// Three attempts on 11 Aug failed because "follow the system" was expressed by *not*
/// setting something - and AppKit's appearance and SwiftUI's environment disagree about
/// what an absent value means. Resolving it here means neither of them ever has to guess.
final class ThemeResolutionTests: XCTestCase {

    func testSystemFollowsADarkMac() {
        XCTAssertEqual(theme(.system, systemIsDark: true), .dark)
    }

    func testSystemFollowsALightMac() {
        XCTAssertEqual(theme(.system, systemIsDark: false), .light)
    }

    func testAChoiceOutranksTheMac() {
        XCTAssertEqual(theme(.light, systemIsDark: true), .light)
        XCTAssertEqual(theme(.dark, systemIsDark: false), .dark)
    }

    /// Whatever the inputs, something concrete comes out - there is no third answer for
    /// a caller to interpret.
    func testEveryCombinationResolves() {
        for choice in Appearance.allCases {
            for systemIsDark in [true, false] {
                let resolved = theme(choice, systemIsDark: systemIsDark)
                XCTAssertTrue(resolved == .light || resolved == .dark)
            }
        }
    }
}
