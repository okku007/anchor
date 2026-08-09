import XCTest
@testable import XM5Render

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
}
