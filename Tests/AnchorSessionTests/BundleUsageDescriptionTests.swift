import XCTest

/// Guards the app bundle's privacy usage descriptions.
///
/// This is a packaging test living in a Swift test target because packaging is where the
/// bug was: the CLI runs under the terminal's TCC identity and inherits its grants, so
/// every hardware pass through Stage 2 passed while the bundled app - which has its own
/// identity and no grants - was silently broken.
///
/// Both keys are load-bearing, and each fails differently. Without the Bluetooth key,
/// `cycleBluetoothLink` trips TCC and the process is killed with SIGABRT mid-session,
/// which also skips `RenderSession.stop()` and strands the user's output on BlackHole.
/// Without the microphone key, capturing from BlackHole is never authorised and the HAL
/// hands the engine silent buffers - head tracking looks alive and there is no sound.
final class BundleUsageDescriptionTests: XCTestCase {

    private var script: String {
        get throws {
            // #filePath rather than a relative path: the working directory a test runs
            // in is not something SwiftPM promises.
            let root = URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent()   // AnchorSessionTests
                .deletingLastPathComponent()   // Tests
                .deletingLastPathComponent()   // package root
            return try String(contentsOf: root.appendingPathComponent("scripts/bundle-app.sh"),
                              encoding: .utf8)
        }
    }

    func testTheBundleDeclaresMicrophoneUse() throws {
        XCTAssertTrue(try script.contains("<key>NSMicrophoneUsageDescription</key>"),
                      "reading BlackHole is microphone access to TCC; without this the "
                      + "engine gets silence and nothing says why")
    }

    func testTheBundleDeclaresBluetoothUse() throws {
        XCTAssertTrue(try script.contains("<key>NSBluetoothAlwaysUsageDescription</key>"),
                      "requestReconnect() reaches IOBluetooth; without this TCC kills "
                      + "the process instead of refusing the call")
    }

    func testEachDescriptionActuallySaysSomething() throws {
        // An empty string satisfies the loader and tells the user nothing, which is the
        // one thing the prompt exists to do.
        let text = try script
        for key in ["NSMicrophoneUsageDescription", "NSBluetoothAlwaysUsageDescription"] {
            guard let range = text.range(of: "<key>\(key)</key>") else {
                XCTFail("\(key) missing")
                continue
            }
            let rest = text[range.upperBound...]
            guard let open = rest.range(of: "<string>"),
                  let close = rest.range(of: "</string>") else {
                XCTFail("\(key) has no string value")
                continue
            }
            XCTAssertGreaterThan(rest[open.upperBound..<close.lowerBound].count, 20,
                                 "\(key) needs a real explanation, not a placeholder")
        }
    }
}
