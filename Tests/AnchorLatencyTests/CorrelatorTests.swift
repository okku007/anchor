import XCTest
@testable import AnchorLatency

final class CorrelatorTests: XCTestCase {

    /// Deterministic pseudo-random noise. A seeded generator keeps the test
    /// reproducible; XCTest failures caused by an unlucky random draw are
    /// worse than no test at all.
    private struct LCG {
        var state: UInt64
        mutating func nextUnit() -> Float {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            let bits = UInt32(truncatingIfNeeded: state >> 32)
            return Float(bits) / Float(UInt32.max) * 2 - 1
        }
    }

    private func makeSignal(templatePlacedAt offset: Int,
                            template: [Float],
                            length: Int,
                            noiseAmplitude: Float,
                            seed: UInt64 = 42) -> [Float] {
        var rng = LCG(state: seed)
        var signal = (0..<length).map { _ in rng.nextUnit() * noiseAmplitude }
        for i in 0..<template.count {
            signal[offset + i] += template[i]
        }
        return signal
    }

    func testChirpHasExpectedLengthAndIsWindowed() {
        let chirp = Chirp.generate(sampleRate: 48000, duration: 0.005,
                                   startHz: 2000, endHz: 8000)
        XCTAssertEqual(chirp.count, 240)
        // A Hann window forces both ends to zero, which is what stops the
        // chirp itself from producing a click.
        XCTAssertEqual(chirp.first!, 0, accuracy: 1e-6)
        XCTAssertEqual(chirp.last!, 0, accuracy: 1e-6)
        XCTAssertGreaterThan(chirp.map { abs($0) }.max()!, 0.5)
    }

    func testRecoversExactOffsetInCleanSignal() {
        let template = Chirp.generate(sampleRate: 48000, duration: 0.005,
                                      startHz: 2000, endHz: 8000)
        let signal = makeSignal(templatePlacedAt: 1234, template: template,
                                length: 4800, noiseAmplitude: 0)

        let result = signal.withUnsafeBufferPointer { s in
            template.withUnsafeBufferPointer { t in
                crossCorrelate(signal: s.baseAddress!, signalCount: s.count,
                               template: t.baseAddress!, templateCount: t.count)
            }
        }

        XCTAssertNotNil(result)
        XCTAssertEqual(result!.peakOffsetFrames, 1234)
        XCTAssertGreaterThan(result!.snr, 10)
    }

    func testRecoversOffsetUnderHeavyNoise() {
        let template = Chirp.generate(sampleRate: 48000, duration: 0.005,
                                      startHz: 2000, endHz: 8000)
        // Noise at the same amplitude as the chirp: a far worse SNR than a
        // real recording, and the correlator must still find the peak.
        let signal = makeSignal(templatePlacedAt: 3000, template: template,
                                length: 9600, noiseAmplitude: 1.0)

        let result = signal.withUnsafeBufferPointer { s in
            template.withUnsafeBufferPointer { t in
                crossCorrelate(signal: s.baseAddress!, signalCount: s.count,
                               template: t.baseAddress!, templateCount: t.count)
            }
        }

        XCTAssertNotNil(result)
        XCTAssertEqual(result!.peakOffsetFrames, 3000, accuracy: 1)
        XCTAssertGreaterThan(result!.snr, 10)
    }

    func testPureNoiseProducesLowSNR() {
        let template = Chirp.generate(sampleRate: 48000, duration: 0.005,
                                      startHz: 2000, endHz: 8000)
        var rng = LCG(state: 7)
        let signal = (0..<9600).map { _ in rng.nextUnit() }

        let result = signal.withUnsafeBufferPointer { s in
            template.withUnsafeBufferPointer { t in
                crossCorrelate(signal: s.baseAddress!, signalCount: s.count,
                               template: t.baseAddress!, templateCount: t.count)
            }
        }

        XCTAssertNotNil(result)
        // No chirp is present, so the SNR must fall below the rejection
        // threshold. This is the guard that stops a missed trial being
        // silently reported as a measurement.
        XCTAssertLessThan(result!.snr, 10)
    }

    func testSignalShorterThanTemplateReturnsNil() {
        let template = [Float](repeating: 1, count: 100)
        let signal = [Float](repeating: 1, count: 50)

        let result = signal.withUnsafeBufferPointer { s in
            template.withUnsafeBufferPointer { t in
                crossCorrelate(signal: s.baseAddress!, signalCount: s.count,
                               template: t.baseAddress!, templateCount: t.count)
            }
        }
        XCTAssertNil(result)
    }
}
