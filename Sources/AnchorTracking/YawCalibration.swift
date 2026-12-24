import Darwin
import AnchorRender

/// Minimum vector-part magnitude for a sample to carry usable axis information
/// (BUILD_SPEC §3.3). Below this the user was essentially still, and the sample's
/// axis is noise.
public let calibrationMinimumMagnitude: Float = 0.13

/// BUILD_SPEC §3.3 requires at least this many usable samples, or a reported
/// failure. A poor axis is worse than none: it tilts everything the user hears and
/// nothing announces it.
public let calibrationMinimumSamples = 20

public enum CalibrationError: Error, CustomStringConvertible {
    case tooFewSamples(got: Int, needed: Int)
    case degenerateAxis

    public var description: String {
        switch self {
        case .tooFewSamples(let got, let needed):
            return """
            calibration failed: \(got) usable samples, need \(needed). \
            Turn your head further left and right and retry.
            """
        case .degenerateAxis:
            return "calibration failed: the collected samples average to no clear axis."
        }
    }
}

/// BUILD_SPEC §3.3, steps 1–4. Takes relative quaternions collected while the user
/// turns their head, returns the true yaw axis in sensor coordinates.
///
/// Step 3 — sign alignment — is the subtle one. A sample's vector part points along
/// the rotation axis, but turning the other way flips it, so a left-and-right sweep
/// produces two clusters pointing in opposite directions. Averaging them raw
/// cancels to nothing. Each sample is therefore negated when it opposes the first
/// accepted one.
///
/// That leaves the *global* sign riding on which way the user happened to turn
/// first: start by turning right and every aligned sample points at the floor. The
/// axis is only defined up to sign, and a yaw axis points up by definition, so the
/// average is flipped into the upper hemisphere before it is returned. Skipping
/// this hands `yawCorrection` a downward axis, which builds a ~173° correction that
/// turns the soundfield upside down — and `CalibrationStore`'s 30-degrees-of-
/// vertical check then rejects a calibration that was actually fine.
public func solveYawAxis(_ relative: [Quaternion]) throws -> Vector3 {
    var sumX: Float = 0
    var sumY: Float = 0
    var sumZ: Float = 0
    var first: Vector3?
    var used = 0

    for q in relative {
        let magnitude = sqrt(q.x * q.x + q.y * q.y + q.z * q.z)
        guard magnitude > calibrationMinimumMagnitude else { continue }

        var axis = Vector3(x: q.x / magnitude, y: q.y / magnitude, z: q.z / magnitude)
        if let reference = first {
            let dot = axis.x * reference.x + axis.y * reference.y + axis.z * reference.z
            if dot < 0 {
                axis = Vector3(x: -axis.x, y: -axis.y, z: -axis.z)
            }
        } else {
            first = axis
        }

        sumX += axis.x
        sumY += axis.y
        sumZ += axis.z
        used += 1
    }

    guard used >= calibrationMinimumSamples else {
        throw CalibrationError.tooFewSamples(got: used, needed: calibrationMinimumSamples)
    }

    let length = sqrt(sumX * sumX + sumY * sumY + sumZ * sumZ)
    guard length > 1e-6 else { throw CalibrationError.degenerateAxis }
    let sign: Float = sumZ < 0 ? -1 : 1
    return Vector3(x: sign * sumX / length, y: sign * sumY / length, z: sign * sumZ / length)
}

/// BUILD_SPEC §3.3, step 5: the quaternion that rotates `axis` onto (0, 0, 1).
public func yawCorrection(forAxis axis: Vector3) -> Quaternion {
    // Rotation axis is axis × (0,0,1) = (axis.y, -axis.x, 0).
    let cx = axis.y
    let cy = -axis.x
    let crossLength = sqrt(cx * cx + cy * cy)
    // Already vertical (or exactly inverted, which the 30-degree load check rejects
    // long before it reaches here): nothing to rotate.
    guard crossLength > 1e-6 else { return .identity }

    let angle = acos(min(max(axis.z, -1), 1))
    let half = angle / 2
    let scale = sin(half) / crossLength
    return Quaternion(w: cos(half), x: cx * scale, y: cy * scale, z: 0)
}

/// BUILD_SPEC §3.3, step 6: `q_corrected = A * q_relative * conj(A)`.
@inline(__always)
public func applyCorrection(_ correction: Quaternion, _ q: Quaternion) -> Quaternion {
    multiply(multiply(correction, q), conjugate(correction))
}
