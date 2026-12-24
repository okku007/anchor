import XCTest
@testable import AnchorSession

/// The app was XM5HeadTracking before it was Anchor. Nobody should have to recalibrate
/// because of a name.
final class LegacyNameTests: XCTestCase {

    private var base: URL!
    private var old: URL { base.appendingPathComponent("xm5-latency") }
    private var new: URL { base.appendingPathComponent("Anchor") }

    override func setUpWithError() throws {
        base = FileManager.default.temporaryDirectory
            .appendingPathComponent("anchor-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: base)
    }

    private func write(_ text: String, _ name: String, in directory: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data(text.utf8).write(to: directory.appendingPathComponent(name))
    }

    private func read(_ name: String, in directory: URL) -> String? {
        try? String(contentsOf: directory.appendingPathComponent(name), encoding: .utf8)
    }

    func testMovesEveryFileAndRemovesTheEmptyFolder() throws {
        for name in legacyFileNames { try write(name, name, in: old) }

        carryOverLegacyFiles(in: base)

        for name in legacyFileNames { XCTAssertEqual(read(name, in: new), name) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: old.path))
    }

    func testAnEmptyNewFolderDoesNotStopTheMove() throws {
        try write("old", "calibration.json", in: old)
        try FileManager.default.createDirectory(at: new, withIntermediateDirectories: true)

        carryOverLegacyFiles(in: base)

        XCTAssertEqual(read("calibration.json", in: new), "old")
    }

    func testNeverOverwritesWhatAnchorAlreadySaved() throws {
        try write("old", "calibration.json", in: old)
        try write("new", "calibration.json", in: new)

        carryOverLegacyFiles(in: base)

        XCTAssertEqual(read("calibration.json", in: new), "new")
        XCTAssertEqual(read("calibration.json", in: old), "old")
    }

    func testLeavesAFolderAloneWhenItHoldsSomethingElse() throws {
        try write("old", "calibration.json", in: old)
        try write("mine", "notes.txt", in: old)

        carryOverLegacyFiles(in: base)

        XCTAssertEqual(read("calibration.json", in: new), "old")
        XCTAssertEqual(read("notes.txt", in: old), "mine")
    }

    func testDoesNothingOnAFreshInstall() {
        carryOverLegacyFiles(in: base)

        XCTAssertFalse(FileManager.default.fileExists(atPath: new.path))
    }

    /// Two copies holding the audio devices at once is what the lock exists to prevent,
    /// and an old copy left running is the likeliest second one.
    func testALockHeldByTheOldAppStillRefusesTheNewOne() throws {
        try FileManager.default.createDirectory(at: old, withIntermediateDirectories: true)
        let running = InstanceLock(url: old.appendingPathComponent("session.lock"))
        XCTAssertEqual(running.acquire(name: "the old app"), .acquired)

        carryOverLegacyFiles(in: base)

        let anchor = InstanceLock(url: new.appendingPathComponent("session.lock"))
        XCTAssertEqual(anchor.acquire(name: "Anchor"),
                       .heldBy(LockHolder(name: "the old app", pid: getpid())))
    }

    func testCopiesPreferencesWithoutOverwritingNewerOnes() throws {
        let suite = "anchor-tests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("light", forKey: "appearance")

        carryOverLegacyPreferences(["appearance": "dark", "spatialAudioOn": true],
                                   into: defaults)

        XCTAssertEqual(defaults.string(forKey: "appearance"), "light")
        XCTAssertTrue(defaults.bool(forKey: "spatialAudioOn"))
    }
}
