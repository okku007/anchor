import Darwin

/// Plain-old-data 3-vector. Every field is a scalar, so this is safe to hold in
/// `BinauralState` and touch from an IOProc.
public struct Vector3: Sendable {
    public var x: Float
    public var y: Float
    public var z: Float

    public init(x: Float, y: Float, z: Float) {
        self.x = x
        self.y = y
        self.z = z
    }
}

/// Plain-old-data unit quaternion, `w` first.
public struct Quaternion: Sendable {
    public var w: Float
    public var x: Float
    public var y: Float
    public var z: Float

    public init(w: Float, x: Float, y: Float, z: Float) {
        self.w = w
        self.x = x
        self.y = y
        self.z = z
    }

    public static let identity = Quaternion(w: 1, x: 0, y: 0, z: 0)
}

/// BUILD_SPEC §3.1. The input is a rotation vector in radians whose magnitude is
/// the angle — the form the XM5 reports.
///
/// The small-angle branch is not an optimisation. At `theta` near zero the
/// `sin(theta/2)/theta` scale is a 0/0 division whose result is NaN, and a NaN
/// quaternion silently poisons every sample downstream of it.
@inline(__always)
public func quaternionFromAxisAngle(_ vx: Float, _ vy: Float, _ vz: Float) -> Quaternion {
    let theta = sqrt(vx * vx + vy * vy + vz * vz)
    guard theta > 1e-6 else { return .identity }
    let scale = sin(theta / 2) / theta
    return Quaternion(w: cos(theta / 2), x: vx * scale, y: vy * scale, z: vz * scale)
}

@inline(__always)
public func conjugate(_ q: Quaternion) -> Quaternion {
    Quaternion(w: q.w, x: -q.x, y: -q.y, z: -q.z)
}

@inline(__always)
public func multiply(_ a: Quaternion, _ b: Quaternion) -> Quaternion {
    Quaternion(
        w: a.w * b.w - a.x * b.x - a.y * b.y - a.z * b.z,
        x: a.w * b.x + a.x * b.w + a.y * b.z - a.z * b.y,
        y: a.w * b.y - a.x * b.z + a.y * b.w + a.z * b.x,
        z: a.w * b.z + a.x * b.y - a.y * b.x + a.z * b.w
    )
}

@inline(__always)
public func normalized(_ q: Quaternion) -> Quaternion {
    let length = sqrt(q.w * q.w + q.x * q.x + q.y * q.y + q.z * q.z)
    guard length > 1e-12 else { return .identity }
    return Quaternion(w: q.w / length, x: q.x / length, y: q.y / length, z: q.z / length)
}

/// BUILD_SPEC §3.4: `d_head = conj(q) * d * q`, treating `d` as a pure quaternion.
///
/// **The conjugate is on the left and that is not a typo.** The world
/// counter-rotates relative to the head. Swapping the operands makes the
/// soundfield move *with* the listener and roughly doubles the apparent motion —
/// wrong in a way that still sounds like something is happening.
/// `QuaternionTests.testTurningHeadLeftMovesFrontSourceToTheRight` pins the sign.
@inline(__always)
public func rotateIntoHead(_ q: Quaternion, _ d: Vector3) -> Vector3 {
    let pure = Quaternion(w: 0, x: d.x, y: d.y, z: d.z)
    let rotated = multiply(multiply(conjugate(q), pure), q)
    return Vector3(x: rotated.x, y: rotated.y, z: rotated.z)
}

private let degreesPerRadian = Float(180 / Double.pi)
private let radiansPerDegree = Float(Double.pi / 180)

/// Unit vector for a direction. x = forward, y = left, z = up.
@inline(__always)
public func direction(azimuthDeg: Float, elevationDeg: Float) -> Vector3 {
    let az = azimuthDeg * radiansPerDegree
    let el = elevationDeg * radiansPerDegree
    let horizontal = cos(el)
    return Vector3(x: horizontal * cos(az), y: horizontal * sin(az), z: sin(el))
}

/// Inverse of `direction`. Azimuth is wrapped to 0…360; elevation is clamped
/// before `asin` because a chain of rotations can leave `z` a hair outside ±1,
/// and `asin(1.0000001)` is NaN.
@inline(__always)
public func angles(_ d: Vector3) -> (azimuthDeg: Float, elevationDeg: Float) {
    let clampedZ = min(max(d.z, -1), 1)
    return (wrap360(atan2(d.y, d.x) * degreesPerRadian), asin(clampedZ) * degreesPerRadian)
}

@inline(__always)
public func wrap360(_ degrees: Float) -> Float {
    let remainder = fmod(degrees, 360)
    return remainder < 0 ? remainder + 360 : remainder
}

/// Spherical linear interpolation between two orientations.
///
/// **The sign check is not optional.** A quaternion and its negation represent the
/// same rotation, so when `dot(a, b) < 0` the direct interpolation path is the long
/// way around the sphere — 350° instead of 10°. The sensor produces both
/// representations freely, so without this the soundfield occasionally sweeps the
/// wrong way for one sample interval.
///
/// Near-parallel inputs fall back to normalised linear interpolation: `sin(theta)`
/// is the denominator and goes to zero as the samples converge, which they do every
/// buffer whenever the head is still.
///
/// Real-time safe: scalars and libm only.
@inline(__always)
public func slerp(_ a: Quaternion, _ b: Quaternion, _ t: Float) -> Quaternion {
    var cosine = a.w * b.w + a.x * b.x + a.y * b.y + a.z * b.z
    var end = b
    if cosine < 0 {
        cosine = -cosine
        end = Quaternion(w: -b.w, x: -b.x, y: -b.y, z: -b.z)
    }

    if cosine > 0.9995 {
        return normalized(Quaternion(
            w: a.w + (end.w - a.w) * t,
            x: a.x + (end.x - a.x) * t,
            y: a.y + (end.y - a.y) * t,
            z: a.z + (end.z - a.z) * t
        ))
    }

    let theta = acos(cosine)
    let sinTheta = sin(theta)
    let weightA = sin((1 - t) * theta) / sinTheta
    let weightB = sin(t * theta) / sinTheta
    return Quaternion(
        w: a.w * weightA + end.w * weightB,
        x: a.x * weightA + end.x * weightB,
        y: a.y * weightA + end.y * weightB,
        z: a.z * weightA + end.z * weightB
    )
}
