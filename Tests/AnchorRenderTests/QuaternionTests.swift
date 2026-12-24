import XCTest
@testable import AnchorRender

final class QuaternionTests: XCTestCase {

    private func assertClose(_ a: Vector3, _ b: Vector3,
                             accuracy: Float = 1e-5,
                             _ message: String = "",
                             file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(a.x, b.x, accuracy: accuracy, "x \(message)", file: file, line: line)
        XCTAssertEqual(a.y, b.y, accuracy: accuracy, "y \(message)", file: file, line: line)
        XCTAssertEqual(a.z, b.z, accuracy: accuracy, "z \(message)", file: file, line: line)
    }

    func testAxisAngleMatchesSpecFormula() {
        // 90 degrees about z: theta = pi/2, so w = cos(pi/4), z = sin(pi/4).
        let theta = Float.pi / 2
        let q = quaternionFromAxisAngle(0, 0, theta)
        XCTAssertEqual(q.w, cos(theta / 2), accuracy: 1e-6)
        XCTAssertEqual(q.x, 0, accuracy: 1e-6)
        XCTAssertEqual(q.y, 0, accuracy: 1e-6)
        XCTAssertEqual(q.z, sin(theta / 2), accuracy: 1e-6)
    }

    func testTinyRotationVectorYieldsIdentity() {
        // BUILD_SPEC 3.1's theta < 1e-6 branch. Dividing by theta there would
        // produce NaN, which propagates silently into every later sample.
        let q = quaternionFromAxisAngle(1e-9, 0, -1e-9)
        XCTAssertEqual(q.w, 1, accuracy: 1e-7)
        XCTAssertEqual(q.x, 0, accuracy: 1e-7)
        XCTAssertEqual(q.y, 0, accuracy: 1e-7)
        XCTAssertEqual(q.z, 0, accuracy: 1e-7)
    }

    func testConjugateTimesSelfIsIdentity() {
        let q = normalized(Quaternion(w: 0.3, x: -0.5, y: 0.7, z: 0.2))
        let product = multiply(conjugate(q), q)
        XCTAssertEqual(product.w, 1, accuracy: 1e-5)
        XCTAssertEqual(product.x, 0, accuracy: 1e-5)
        XCTAssertEqual(product.y, 0, accuracy: 1e-5)
        XCTAssertEqual(product.z, 0, accuracy: 1e-5)
    }

    func testRotationPreservesLength() {
        let q = normalized(Quaternion(w: 0.2, x: 0.5, y: -0.3, z: 0.8))
        let d = direction(azimuthDeg: 37, elevationDeg: 21)
        let rotated = rotateIntoHead(q, d)
        let length = sqrt(rotated.x * rotated.x + rotated.y * rotated.y + rotated.z * rotated.z)
        XCTAssertEqual(length, 1, accuracy: 1e-5)
    }

    /// THE test this file exists for. BUILD_SPEC 3.4 uses the CONJUGATE because
    /// the world counter-rotates relative to the head. Getting it backwards makes
    /// the soundfield move WITH the listener and roughly doubles apparent motion.
    /// Asserting the sign catches it here instead of in a listening session.
    func testTurningHeadLeftMovesFrontSourceToTheRight() {
        let source = direction(azimuthDeg: 0, elevationDeg: 0)   // dead ahead
        // Head yaws +90 degrees about z (up) = turning to the LEFT, since
        // azimuth is counter-clockwise and y is left.
        let head = quaternionFromAxisAngle(0, 0, .pi / 2)

        let inHead = rotateIntoHead(head, source)
        let (az, el) = angles(inHead)

        XCTAssertEqual(el, 0, accuracy: 1e-4, "a yaw rotation must not tilt the source")
        // The source must now sit to the listener's RIGHT. Right is -y, which is
        // azimuth 270 degrees.
        XCTAssertEqual(az, 270, accuracy: 1e-3,
                       "turning the head left must swing a frontal source to the right")
        XCTAssertLessThan(inHead.y, 0, "right of the listener means negative y")
    }

    func testIdentityOrientationLeavesSourceWhereItWas() {
        let source = direction(azimuthDeg: 30, elevationDeg: 10)
        assertClose(rotateIntoHead(.identity, source), source)
    }

    func testDirectionAndAnglesRoundTrip() {
        for az in stride(from: Float(0), to: 360, by: 17) {
            for el in stride(from: Float(-80), through: 80, by: 23) {
                let d = direction(azimuthDeg: az, elevationDeg: el)
                let (backAz, backEl) = angles(d)
                XCTAssertEqual(backAz, az, accuracy: 1e-3, "az \(az) el \(el)")
                XCTAssertEqual(backEl, el, accuracy: 1e-3, "az \(az) el \(el)")
            }
        }
    }

    func testPolesReportPlusOrMinusNinetyElevation() {
        XCTAssertEqual(angles(Vector3(x: 0, y: 0, z: 1)).elevationDeg, 90, accuracy: 1e-4)
        XCTAssertEqual(angles(Vector3(x: 0, y: 0, z: -1)).elevationDeg, -90, accuracy: 1e-4)
    }

    func testAnglesClampNumericalOvershootAtThePole() {
        // A unit vector that rounds to z slightly above 1 must not produce NaN
        // from asin. This happens in practice after a chain of rotations.
        let el = angles(Vector3(x: 0, y: 0, z: 1.0000001)).elevationDeg
        XCTAssertFalse(el.isNaN)
        XCTAssertEqual(el, 90, accuracy: 1e-3)
    }

    func testWrap360NormalisesNegativeAndLargeAngles() {
        XCTAssertEqual(wrap360(-10), 350, accuracy: 1e-4)
        XCTAssertEqual(wrap360(370), 10, accuracy: 1e-4)
        XCTAssertEqual(wrap360(0), 0, accuracy: 1e-4)
        XCTAssertEqual(wrap360(-720), 0, accuracy: 1e-4)
    }

    private func yaw(_ degrees: Float) -> Quaternion {
        quaternionFromAxisAngle(0, 0, degrees * .pi / 180)
    }

    /// Recovers the yaw angle a quaternion represents, in degrees, by rotating a
    /// forward vector through it. Comparing angles rather than components avoids
    /// the double-cover trap: q and -q are the same rotation.
    private func yawAngleDegrees(_ q: Quaternion) -> Float {
        let d = rotateIntoHead(conjugate(q), Vector3(x: 1, y: 0, z: 0))
        return wrap360(atan2(d.y, d.x) * 180 / .pi)
    }

    func testSlerpAtZeroAndOneReturnsTheEndpoints() {
        let a = yaw(10)
        let b = yaw(80)
        XCTAssertEqual(yawAngleDegrees(slerp(a, b, 0)), 10, accuracy: 1e-3)
        XCTAssertEqual(yawAngleDegrees(slerp(a, b, 1)), 80, accuracy: 1e-3)
    }

    func testSlerpMidpointIsHalfway() {
        let midpoint = slerp(yaw(0), yaw(90), 0.5)
        XCTAssertEqual(yawAngleDegrees(midpoint), 45, accuracy: 1e-3)
    }

    func testSlerpBetweenIdenticalQuaternionsIsStable() {
        // sin(theta) is the denominator, and at rest the two samples are equal
        // every buffer — so this is the common case, not an edge case.
        let q = normalized(Quaternion(w: 0.3, x: -0.5, y: 0.7, z: 0.2))
        let result = slerp(q, q, 0.5)
        XCTAssertFalse(result.w.isNaN)
        XCTAssertEqual(result.w, q.w, accuracy: 1e-5)
        XCTAssertEqual(result.x, q.x, accuracy: 1e-5)
        XCTAssertEqual(result.y, q.y, accuracy: 1e-5)
        XCTAssertEqual(result.z, q.z, accuracy: 1e-5)
    }

    /// THE test this function exists for. A quaternion and its negation are the
    /// same rotation, so an interpolator that ignores the sign takes the long way
    /// round — 350 degrees instead of 10 — on some turns and not others.
    func testSlerpTakesTheShortPathWhenTheSignsDisagree() {
        let a = yaw(10)
        let b = yaw(20)
        let negatedB = Quaternion(w: -b.w, x: -b.x, y: -b.y, z: -b.z)

        let viaNegated = slerp(a, negatedB, 0.5)
        XCTAssertEqual(yawAngleDegrees(viaNegated), 15, accuracy: 1e-2,
                       "slerp must negate one endpoint when their dot product is negative")
    }

    func testSlerpResultStaysUnitLength() {
        let a = normalized(Quaternion(w: 0.2, x: 0.5, y: -0.3, z: 0.8))
        let b = normalized(Quaternion(w: -0.4, x: 0.1, y: 0.6, z: 0.3))
        for step in 0...10 {
            let q = slerp(a, b, Float(step) / 10)
            let length = sqrt(q.w * q.w + q.x * q.x + q.y * q.y + q.z * q.z)
            XCTAssertEqual(length, 1, accuracy: 1e-5, "t = \(Float(step) / 10)")
        }
    }
}
