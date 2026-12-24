import XCTest
@testable import AnchorLatency

/// Stage 0 §2.3's reversal condition is "the render core allocates on the audio
/// thread", and the trap counts every allocation on a thread marked real-time. Those
/// are not the same thing, and the gap between them was measured on hardware on
/// 10 Aug 2026: `RT` moved only in the window where a dying output device's IOProc
/// thread was torn down — one step per teardown, three steps for three disconnects —
/// and sat flat through five minutes of rendering in between.
///
/// Reporting that as "the render core should move to C" would send someone rewriting
/// working code in C on the strength of CoreAudio's own cleanup. So the verdict is
/// taken from violations accrued *while IO was continuously running*, and the total
/// is still printed beside it rather than hidden.
final class RTReportTests: XCTestCase {

    func testNoViolationsIsClean() {
        XCTAssertEqual(rtVerdict(total: 0, whileRendering: 0), .clean)
    }

    func testViolationsOnlyAroundRestartsAreNotTheReversalCondition() {
        // The measured case: 24 total across three device restarts, none of them
        // while rendering.
        XCTAssertEqual(rtVerdict(total: 24, whileRendering: 0), .teardownOnly)
    }

    func testViolationsWhileRenderingAreTheReversalCondition() {
        XCTAssertEqual(rtVerdict(total: 24, whileRendering: 5), .allocatingWhileRendering)
    }

    func testASingleViolationWhileRenderingIsEnough() {
        // No threshold, no "a few is fine". One allocation on the audio thread is
        // the condition.
        XCTAssertEqual(rtVerdict(total: 1, whileRendering: 1), .allocatingWhileRendering)
    }

    // MARK: - What gets printed

    func testTheCleanReportDoesNotShoutAboutC() {
        let report = rtReport(total: 0, whileRendering: 0, restarts: 0, overflowed: false)
        XCTAssertTrue(report.contains("0"))
        XCTAssertFalse(report.lowercased().contains("reversal"))
    }

    func testTheTeardownReportShowsBothNumbersAndTheRestartCount() {
        let report = rtReport(total: 24, whileRendering: 0, restarts: 3, overflowed: false)
        XCTAssertTrue(report.contains("24"), "the total must still be visible")
        XCTAssertTrue(report.contains("3"), "the restart count explains the total")
        XCTAssertFalse(report.lowercased().contains("reversal"),
                       "teardown bursts must not trigger §2.3")
    }

    func testTheRealConditionStillShouts() {
        let report = rtReport(total: 9, whileRendering: 9, restarts: 0, overflowed: false)
        XCTAssertTrue(report.lowercased().contains("reversal"),
                      "allocation while rendering must still report §2.3")
        XCTAssertTrue(report.contains("C"), "and must still name the remedy")
    }

    func testAnOverflowedTableIsNeverReportedAsClean() {
        // `rt_trap_overflowed()` means the thread table ran out of slots, so
        // allocations on untracked threads went uncounted. A zero from an overflowed
        // run is not evidence of anything, and saying "clean" there would be the
        // most dangerous sentence this function could print.
        let report = rtReport(total: 0, whileRendering: 0, restarts: 0, overflowed: true)
        XCTAssertTrue(report.lowercased().contains("undercount"),
                      "an overflowed run must say the number cannot be trusted")
    }

    func testOverflowIsFlaggedOnTheTeardownReportToo() {
        let report = rtReport(total: 24, whileRendering: 0, restarts: 3, overflowed: true)
        XCTAssertTrue(report.lowercased().contains("undercount"))
    }
}
