import Foundation
import XCTest

/// Converts the doc comment on `ClickSource(unverifiedDevice:...)` /
/// `MicCapture(unverifiedDevice:...)` — "which must never use it either" —
/// from a wish into a checked assertion (Task 7 review round 2, item 2).
///
/// Those two initializers exist purely so hardware-free tests can build a
/// working instance without performing I3's real sample-rate verification.
/// They are `internal`, not `private`, because `@testable import` cannot see
/// `private` declarations from another file — but `internal` is also visible
/// to every other file inside the `AnchorLatency` module, including
/// `Sources/AnchorLatency/LatencySweep.swift` (Task 8), one file away from the
/// exact device-verification behavior I3 exists to guarantee. Nothing but a
/// doc comment currently stops a future file in this module from reaching
/// for the non-throwing bypass instead of the verifying public initializer.
///
/// This test walks every `.swift` file in `Sources/AnchorLatency` (not `Tests`
/// — call sites in test fixtures are expected and fine) and asserts the
/// token `unverifiedDevice` appears exactly twice: once for each type's
/// bypass initializer *declaration*, and nowhere else. A future production
/// call site — `ClickSource(unverifiedDevice: ...)` used outside a test —
/// would add a third occurrence that is not itself a declaration line, and
/// this test goes red.
final class UnverifiedDeviceEnforcementTests: XCTestCase {

    private struct Occurrence {
        let file: String
        let line: Int
        let text: String
    }

    /// `Tests/AnchorLatencyTests/<this file>.swift` -> repo root ->
    /// `Sources/AnchorLatency`. Two `deletingLastPathComponent()` calls strip
    /// the filename and the `AnchorLatencyTests` directory; a third strips
    /// `Tests`, landing at the repo root.
    private func sourcesDirectory() -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()   // Tests/AnchorLatencyTests/
            .deletingLastPathComponent()   // Tests/
            .deletingLastPathComponent()   // repo root
            .appendingPathComponent("Sources")
            .appendingPathComponent("AnchorLatency")
    }

    private func findOccurrences(token: String, in directory: URL) throws -> [Occurrence] {
        let files = try FileManager.default
            .contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "swift" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }

        var occurrences: [Occurrence] = []
        for file in files {
            let contents = try String(contentsOf: file, encoding: .utf8)
            let lines = contents.components(separatedBy: .newlines)
            for (index, line) in lines.enumerated() where line.contains(token) {
                occurrences.append(Occurrence(
                    file: file.lastPathComponent,
                    line: index + 1,
                    text: line.trimmingCharacters(in: .whitespaces)))
            }
        }
        return occurrences
    }

    func testUnverifiedDeviceAppearsOnlyOnItsTwoDeclarationLines() throws {
        let directory = sourcesDirectory()
        let swiftFiles = try FileManager.default
            .contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "swift" }
        XCTAssertFalse(swiftFiles.isEmpty,
                       "sanity check: found no .swift files at \(directory.path) — " +
                       "the #filePath-relative path to Sources/AnchorLatency is wrong, " +
                       "which would make every assertion below vacuous")

        let occurrences = try findOccurrences(token: "unverifiedDevice", in: directory)

        let describe = occurrences
            .map { "\($0.file):\($0.line): \($0.text)" }
            .joined(separator: "\n")

        XCTAssertEqual(occurrences.count, 2, """
            Expected exactly two occurrences of "unverifiedDevice" in \
            Sources/AnchorLatency (one bypass-initializer declaration per type). \
            Found \(occurrences.count):
            \(describe)
            """)

        let declarationLines = occurrences.filter { $0.text.contains("init(unverifiedDevice") }
        let nonDeclarationLines = occurrences.filter { !$0.text.contains("init(unverifiedDevice") }

        XCTAssertEqual(declarationLines.count, 2, """
            Both occurrences must be the bypass initializers' own declaration \
            lines (containing "init(unverifiedDevice"), not a reference to them \
            elsewhere in production code. Found:
            \(describe)
            """)
        XCTAssertTrue(nonDeclarationLines.isEmpty, """
            "unverifiedDevice" must not appear anywhere in Sources/AnchorLatency \
            other than its two declaration lines — every real caller must go \
            through the verifying public initializer instead. Unexpected \
            occurrence(s):
            \(nonDeclarationLines.map { "\($0.file):\($0.line): \($0.text)" }.joined(separator: "\n"))
            """)
    }
}
