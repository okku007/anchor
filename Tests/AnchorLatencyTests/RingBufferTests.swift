import XCTest
@testable import AnchorLatency

final class RingBufferTests: XCTestCase {

    func testWriteThenReadRoundTrips() {
        let ring = makeRingBuffer(capacityFrames: 16, channels: 2)
        defer { destroyRingBuffer(ring) }

        let input: [Float] = (0..<8).flatMap { [Float($0), Float($0) + 100] }
        var output = [Float](repeating: -1, count: 16)

        _ = input.withUnsafeBufferPointer { ringWrite(ring, $0.baseAddress!, 8) }
        XCTAssertEqual(ringFillFrames(ring), 8)

        output.withUnsafeMutableBufferPointer { ringRead(ring, $0.baseAddress!, 8) }
        XCTAssertEqual(output, input)
        XCTAssertEqual(ringFillFrames(ring), 0)
    }

    func testWrapAroundPreservesOrder() {
        let ring = makeRingBuffer(capacityFrames: 8, channels: 1)
        defer { destroyRingBuffer(ring) }

        var scratch = [Float](repeating: 0, count: 6)

        // Three write/read cycles of 6 frames through an 8-frame ring forces
        // the write index past the wrap point twice.
        for cycle in 0..<3 {
            let block = (0..<6).map { Float(cycle * 6 + $0) }
            _ = block.withUnsafeBufferPointer { ringWrite(ring, $0.baseAddress!, 6) }
            scratch.withUnsafeMutableBufferPointer { ringRead(ring, $0.baseAddress!, 6) }
            XCTAssertEqual(scratch, block, "cycle \(cycle)")
        }
        XCTAssertEqual(ringOverruns(ring), 0)
        XCTAssertEqual(ringUnderruns(ring), 0)
    }

    func testWrapAroundPreservesOrderStereo() {
        let ring = makeRingBuffer(capacityFrames: 8, channels: 2)
        defer { destroyRingBuffer(ring) }

        var scratch = [Float](repeating: 0, count: 12)

        // Three write/read cycles of 6 frames (12 interleaved L/R samples)
        // through an 8-frame stereo ring forces the write index past the wrap
        // point twice, exercising the frames-to-samples scaling
        // (`* ring.channels`) on both sides of the wrap — the one path
        // `testWrapAroundPreservesOrder` (channels: 1) cannot cover, since
        // that scaling degenerates to identity when channels == 1.
        for cycle in 0..<3 {
            let block: [Float] = (0..<6).flatMap { i -> [Float] in
                let frame = Float(cycle * 6 + i)
                return [frame, frame + 100]
            }
            _ = block.withUnsafeBufferPointer { ringWrite(ring, $0.baseAddress!, 6) }
            scratch.withUnsafeMutableBufferPointer { ringRead(ring, $0.baseAddress!, 6) }
            XCTAssertEqual(scratch, block, "cycle \(cycle)")
        }
        XCTAssertEqual(ringOverruns(ring), 0)
        XCTAssertEqual(ringUnderruns(ring), 0)
    }

    func testOverrunIsCountedAndBlockIsDropped() {
        let ring = makeRingBuffer(capacityFrames: 4, channels: 1)
        defer { destroyRingBuffer(ring) }

        let block: [Float] = [1, 2, 3, 4, 5, 6]
        _ = block.withUnsafeBufferPointer { ringWrite(ring, $0.baseAddress!, 6) }

        XCTAssertEqual(ringOverruns(ring), 1)
        XCTAssertEqual(ringFillFrames(ring), 0, "an oversized block is dropped whole")
    }

    func testUnderrunZeroFillsAndIsCounted() {
        let ring = makeRingBuffer(capacityFrames: 8, channels: 1)
        defer { destroyRingBuffer(ring) }

        let block: [Float] = [7, 7]
        _ = block.withUnsafeBufferPointer { ringWrite(ring, $0.baseAddress!, 2) }

        var output = [Float](repeating: -1, count: 4)
        output.withUnsafeMutableBufferPointer { ringRead(ring, $0.baseAddress!, 4) }

        XCTAssertEqual(output, [0, 0, 0, 0], "a short ring yields silence, not stale audio")
        XCTAssertEqual(ringUnderruns(ring), 1)
    }

    func testConcurrentProducerConsumerLosesNoSamples() {
        let ring = makeRingBuffer(capacityFrames: 1024, channels: 1)
        defer { destroyRingBuffer(ring) }

        let totalFrames = 200_000
        let blockSize = 64
        let done = expectation(description: "consumer drained the stream")

        // The producer writes a monotonically increasing ramp. The consumer
        // asserts it reads that exact ramp with no gaps or repeats, which is
        // the property a lock-free SPSC queue must guarantee.
        DispatchQueue.global().async {
            var next: Float = 0
            var block = [Float](repeating: 0, count: blockSize)
            var written = 0
            while written < totalFrames {
                for i in 0..<blockSize { block[i] = next + Float(i) }
                let accepted = block.withUnsafeBufferPointer {
                    ringWrite(ring, $0.baseAddress!, blockSize)
                }
                if accepted {
                    next += Float(blockSize)
                    written += blockSize
                }
            }
        }

        DispatchQueue.global().async {
            var expected: Float = 0
            var block = [Float](repeating: 0, count: blockSize)
            var read = 0
            while read < totalFrames {
                if ringFillFrames(ring) < blockSize { continue }
                block.withUnsafeMutableBufferPointer {
                    ringRead(ring, $0.baseAddress!, blockSize)
                }
                for i in 0..<blockSize {
                    XCTAssertEqual(block[i], expected + Float(i))
                }
                expected += Float(blockSize)
                read += blockSize
            }
            done.fulfill()
        }

        wait(for: [done], timeout: 30)
        XCTAssertEqual(ringUnderruns(ring), 0)
    }
}
