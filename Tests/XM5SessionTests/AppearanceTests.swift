import XCTest
@testable import XM5Session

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
