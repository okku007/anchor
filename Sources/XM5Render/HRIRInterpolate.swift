import Accelerate

/// The four grid cells surrounding a direction, and their bilinear weights.
/// POD: eight scalars, nothing else.
public struct GridWeights {
    public let i0: Int      // lower azimuth index
    public let i1: Int      // upper azimuth index (wrapped)
    public let j0: Int      // lower elevation index
    public let j1: Int      // upper elevation index (clamped)
    public let w00: Float   // (i0, j0)
    public let w10: Float   // (i1, j0)
    public let w01: Float   // (i0, j1)
    public let w11: Float   // (i1, j1)
}

/// Float offset of a direction's left-ear HRIR within the payload. The right ear
/// begins `taps` floats later. Elevation-major with azimuth inner, matching the
/// layout the converter writes — see the spec, §2.6.
@inline(__always)
public func hrirOffset(azIndex: Int, elIndex: Int, azCount: Int, taps: Int) -> Int {
    ((elIndex * azCount) + azIndex) * 2 * taps
}

/// Locates a direction on the grid.
///
/// **Azimuth wraps; elevation clamps.** They are deliberately asymmetric.
/// Azimuth 359° must interpolate between the last cell and the first, because the
/// horizontal circle closes. Elevation must never index past a pole row, because
/// the sphere does not continue past ±90°. Treating either like the other is the
/// bug this function exists to make impossible.
@inline(__always)
public func gridWeights(azimuthDeg: Float,
                        elevationDeg: Float,
                        azCount: Int,
                        azStepDeg: Float,
                        elCount: Int,
                        elStepDeg: Float,
                        elStartDeg: Float) -> GridWeights {
    let azf = wrap360(azimuthDeg) / azStepDeg
    var i0 = Int(azf.rounded(.down))
    // wrap360 can return a value that divides to exactly azCount after rounding
    // at the top of the range; fold it back rather than trusting the float.
    if i0 >= azCount { i0 = 0 }
    if i0 < 0 { i0 = 0 }
    let wa = azf - Float(i0)
    let i1 = (i0 + 1) % azCount

    let elMax = elStartDeg + Float(elCount - 1) * elStepDeg
    let clampedEl = min(max(elevationDeg, elStartDeg), elMax)
    let elf = (clampedEl - elStartDeg) / elStepDeg
    var j0 = Int(elf.rounded(.down))
    if j0 > elCount - 2 { j0 = elCount - 2 }
    if j0 < 0 { j0 = 0 }
    let we = elf - Float(j0)
    let j1 = j0 + 1

    return GridWeights(
        i0: i0, i1: i1, j0: j0, j1: j1,
        w00: (1 - wa) * (1 - we),
        w10: wa * (1 - we),
        w01: (1 - wa) * we,
        w11: wa * we
    )
}

/// Blends the four surrounding HRIRs into `destination`, which receives
/// `2 * taps` floats: the left ear then the right ear, both in **natural time
/// order**.
///
/// The render core reverses these afterwards so a dot product computes
/// convolution; reversal is deliberately not done here, so that this function's
/// output is directly comparable to the stored table and its tests read as
/// arithmetic rather than as an implementation detail.
///
/// Real-time safe: four `vDSP` calls per ear over preallocated memory.
@inline(__always)
public func blendHRIR(table: UnsafePointer<Float>,
                      taps: Int,
                      azCount: Int,
                      weights w: GridWeights,
                      into destination: UnsafeMutablePointer<Float>) {
    let o00 = hrirOffset(azIndex: w.i0, elIndex: w.j0, azCount: azCount, taps: taps)
    let o10 = hrirOffset(azIndex: w.i1, elIndex: w.j0, azCount: azCount, taps: taps)
    let o01 = hrirOffset(azIndex: w.i0, elIndex: w.j1, azCount: azCount, taps: taps)
    let o11 = hrirOffset(azIndex: w.i1, elIndex: w.j1, azCount: azCount, taps: taps)

    var w00 = w.w00, w10 = w.w10, w01 = w.w01, w11 = w.w11
    let n = vDSP_Length(taps)

    var ear = 0
    while ear < 2 {
        let earOffset = ear * taps
        let out = destination + earOffset
        vDSP_vsmul(table + o00 + earOffset, 1, &w00, out, 1, n)
        vDSP_vsma(table + o10 + earOffset, 1, &w10, out, 1, out, 1, n)
        vDSP_vsma(table + o01 + earOffset, 1, &w01, out, 1, out, 1, n)
        vDSP_vsma(table + o11 + earOffset, 1, &w11, out, 1, out, 1, n)
        ear += 1
    }
}
