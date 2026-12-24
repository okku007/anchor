import XCTest
@testable import AnchorTracking
import AnchorRender

final class YawCalibrationTests: XCTestCase {

    /// A yaw axis tilted 7 degrees away from vertical — the tilt BUILD_SPEC §3.3
    /// measured on real hardware.
    private let trueAxis = Vector3(x: sin(7 * Float.pi / 180),
                                   y: 0,
                                   z: cos(7 * Float.pi / 180))

    private func rotation(aboutAxis a: Vector3, degrees: Float) -> Quaternion {
        let radians = degrees * .pi / 180
        return quaternionFromAxisAngle(a.x * radians, a.y * radians, a.z * radians)
    }

    /// Head turns left and right about the tilted axis, as the solver would see them.
    private func turnSamples(_ angles: [Float]) -> [Quaternion] {
        angles.map { rotation(aboutAxis: trueAxis, degrees: $0) }
    }

    private func assertClose(_ a: Vector3, _ b: Vector3, accuracy: Float = 1e-3,
                             file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(a.x, b.x, accuracy: accuracy, file: file, line: line)
        XCTAssertEqual(a.y, b.y, accuracy: accuracy, file: file, line: line)
        XCTAssertEqual(a.z, b.z, accuracy: accuracy, file: file, line: line)
    }

    /// Sampled every 2 degrees, not every 4: the 0.13 magnitude gate discards every
    /// turn under about 15 degrees, and a 4-degree sweep of this width leaves only 18
    /// usable samples — under §3.3's floor of 20.
    func testRecoversAKnownTiltedAxis() throws {
        let angles: [Float] = stride(from: -50, through: 50, by: 2).map { $0 }
        let axis = try solveYawAxis(turnSamples(angles))
        assertClose(axis, trueAxis)
    }

    /// Turning the other way flips the sample's axis, so without sign alignment the
    /// average of a left-and-right turn cancels to nothing.
    func testSignAlignsSamplesFromBothTurnDirections() throws {
        var angles: [Float] = stride(from: 20, through: 60, by: 2).map { $0 }
        angles.append(contentsOf: stride(from: -60, through: -20, by: 2).map { $0 })
        let axis = try solveYawAxis(turnSamples(angles))
        assertClose(axis, trueAxis)
    }

    /// Sign alignment is against the *first* accepted sample, so a user who starts
    /// the calibration turning right produces an axis pointing at the floor. The
    /// solved axis must still come back pointing up, or the correction built from it
    /// flips the soundfield and the §3.3 30-degree load check rejects a calibration
    /// that was in fact fine.
    func testAxisPointsUpEvenWhenTheUserTurnsRightFirst() throws {
        let angles: [Float] = stride(from: -20, through: -60, by: -2).map { $0 }
        let axis = try solveYawAxis(turnSamples(angles))
        assertClose(axis, trueAxis)
    }

    func testIgnoresSamplesBelowTheMagnitudeThreshold() throws {
        // Near-identity samples carry no axis information; including them would
        // drag the average toward noise.
        var samples = turnSamples(stride(from: -50, through: 50, by: 2).map { $0 })
        samples.append(contentsOf: turnSamples([0.05, -0.05, 0.02]))
        let axis = try solveYawAxis(samples)
        assertClose(axis, trueAxis)
    }

    func testFailsWithTooFewUsableSamples() {
        let samples = turnSamples([30, -30, 40])
        XCTAssertThrowsError(try solveYawAxis(samples)) { error in
            guard case CalibrationError.tooFewSamples(let got, let needed) = error else {
                return XCTFail("expected .tooFewSamples, got \(error)")
            }
            XCTAssertEqual(got, 3)
            XCTAssertEqual(needed, calibrationMinimumSamples)
        }
    }

    func testFailsWhenNoSampleExceedsTheThreshold() {
        // The user held still through the whole calibration window.
        let samples = turnSamples([Float](repeating: 0.01, count: 200))
        XCTAssertThrowsError(try solveYawAxis(samples)) { error in
            guard case CalibrationError.tooFewSamples(0, _) = error else {
                return XCTFail("expected .tooFewSamples(0, _), got \(error)")
            }
        }
    }

    func testCorrectionRotatesTheMeasuredAxisOntoVertical() {
        let correction = yawCorrection(forAxis: trueAxis)
        let rotated = rotateIntoHead(conjugate(correction), trueAxis)
        assertClose(rotated, Vector3(x: 0, y: 0, z: 1), accuracy: 1e-4)
    }

    func testCorrectionOfAnAlreadyVerticalAxisIsIdentity() {
        let correction = yawCorrection(forAxis: Vector3(x: 0, y: 0, z: 1))
        XCTAssertEqual(correction.w, 1, accuracy: 1e-6)
        XCTAssertEqual(correction.x, 0, accuracy: 1e-6)
        XCTAssertEqual(correction.y, 0, accuracy: 1e-6)
        XCTAssertEqual(correction.z, 0, accuracy: 1e-6)
    }

    /// The point of the whole exercise: after correction a pure yaw turn about the
    /// TILTED sensor axis must read as a pure yaw turn, with roll near zero.
    /// BUILD_SPEC §3.3 measured ~37 degrees of spurious roll uncorrected and under
    /// 2 degrees corrected.
    func testCorrectedTurnHasNegligibleRoll() throws {
        let axis = try solveYawAxis(turnSamples(stride(from: -50, through: 50, by: 2).map { $0 }))
        let correction = yawCorrection(forAxis: axis)

        let turn = rotation(aboutAxis: trueAxis, degrees: 65)
        let corrected = applyCorrection(correction, turn)

        // A pure z-axis rotation leaves the up vector untouched.
        let up = rotateIntoHead(conjugate(corrected), Vector3(x: 0, y: 0, z: 1))
        let tiltDegrees = acos(min(max(up.z, -1), 1)) * 180 / .pi
        XCTAssertLessThan(tiltDegrees, 2.0,
                          "corrected yaw must not tilt the vertical axis")
    }

    /// Uncorrected, the same turn tilts the vertical axis badly — this is the
    /// artefact §3.3 measured, and it is what makes calibration required.
    func testUncorrectedTurnTiltsTheVerticalAxis() {
        let turn = rotation(aboutAxis: trueAxis, degrees: 65)
        let up = rotateIntoHead(conjugate(turn), Vector3(x: 0, y: 0, z: 1))
        let tiltDegrees = acos(min(max(up.z, -1), 1)) * 180 / .pi
        XCTAssertGreaterThan(tiltDegrees, 5.0)
    }
}
