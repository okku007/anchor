import AppKit
import XCTest
@testable import AnchorSession
import AnchorTracking

/// State is carried by shape, never colour: a menu-bar template image inherits the
/// menu bar's tint, and a 16pt glyph is the last place to encode meaning in hue anyway.
final class MenuBarIconTests: XCTestCase {

    private func snapshot(_ build: (inout SessionSnapshot) -> Void) -> SessionSnapshot {
        var s = SessionSnapshot()
        s.engineRunning = true
        build(&s)
        return s
    }

    func testSwitchedOffIsOffWhateverTheSessionSays() {
        let s = snapshot { $0.tracking = .tracking }
        XCTAssertEqual(menuBarIcon(engaged: false, snapshot: s), .off)
    }

    func testTrackingIsTheHealthyIcon() {
        let s = snapshot { $0.tracking = .tracking }
        XCTAssertEqual(menuBarIcon(engaged: true, snapshot: s), .tracking)
    }

    func testIdleBudsStillCountAsHealthy() {
        // The stream stops when the buds are not worn. Nothing is wrong.
        let s = snapshot { $0.tracking = .stalled }
        XCTAssertEqual(menuBarIcon(engaged: true, snapshot: s), .tracking)
    }

    func testAMissingSensorIsItsOwnIcon() {
        let s = snapshot { $0.tracking = .removed }
        XCTAssertEqual(menuBarIcon(engaged: true, snapshot: s), .noSensor)
    }

    func testLostAudioOutranksTheSensor() {
        // No audio is the bigger problem, and the icon should say the bigger problem.
        let s = snapshot { $0.engineRunning = false; $0.tracking = .removed }
        XCTAssertEqual(menuBarIcon(engaged: true, snapshot: s), .outputLost)
    }

    func testEveryStateHasADistinctSymbol() {
        let symbols = Set(MenuBarIcon.allCases.map(\.symbolName))
        XCTAssertEqual(symbols.count, MenuBarIcon.allCases.count)
    }

    func testEverySymbolActuallyExists() {
        // A withdrawn or misspelled symbol name renders as nothing at all, and an empty
        // menu bar is not a failure anyone would attribute to a typo.
        for icon in MenuBarIcon.allCases {
            XCTAssertNotNil(NSImage(systemSymbolName: icon.symbolName,
                                    accessibilityDescription: nil),
                            "\(icon.symbolName) does not resolve on this system")
        }
    }
}
