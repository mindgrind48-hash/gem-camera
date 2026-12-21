import XCTest
@testable import GemCamera

final class TransportMediaQueueTests: XCTestCase {
    func testBuffersMultipleFramesWithoutDroppingOnSinglePendingSend() {
        var queue = BoundedMediaSendQueue(maxQueuedFrames: 4, maxQueuedBytes: 100_000)

        for idx in 0..<4 {
            let res = queue.enqueue(QueuedMediaFrame(
                packetType: .videoFrame,
                payload: Data(repeating: UInt8(idx), count: 10_000),
                isKeyframe: idx == 0
            ))
            XCTAssertTrue(res.enqueued)
            XCTAssertEqual(res.droppedCount, 0)
            XCTAssertFalse(res.shouldRequestKeyframe)
        }

        XCTAssertEqual(queue.count, 4)
        XCTAssertEqual(queue.queuedBytes, 40_000)
        XCTAssertEqual(queue.droppedFrames, 0)

        let first = queue.dequeue()
        XCTAssertEqual(first?.isKeyframe, true)
        XCTAssertEqual(queue.count, 3)
        XCTAssertEqual(queue.queuedBytes, 30_000)
    }

    func testByteBudgetBackpressureDropsNonKeyframesAndRequestsIDR() {
        var queue = BoundedMediaSendQueue(maxQueuedFrames: 10, maxQueuedBytes: 32_768)

        let idr = queue.enqueue(QueuedMediaFrame(packetType: .videoFrame, payload: Data(repeating: 1, count: 20_000), isKeyframe: true))
        XCTAssertTrue(idr.enqueued)

        let p1 = queue.enqueue(QueuedMediaFrame(packetType: .videoFrame, payload: Data(repeating: 2, count: 10_000), isKeyframe: false))
        XCTAssertTrue(p1.enqueued)

        // Exceeds 32_768 byte cap -> must drop P2 and request a recovery keyframe
        let p2 = queue.enqueue(QueuedMediaFrame(packetType: .videoFrame, payload: Data(repeating: 3, count: 10_000), isKeyframe: false))
        XCTAssertFalse(p2.enqueued)
        XCTAssertEqual(p2.droppedCount, 1)
        XCTAssertTrue(p2.shouldRequestKeyframe)
        XCTAssertTrue(queue.awaitingKeyframeAfterDrop)

        // Subsequent P3 must also be skipped until a clean IDR heals the GOP gap
        let p3 = queue.enqueue(QueuedMediaFrame(packetType: .videoFrame, payload: Data(repeating: 4, count: 1_000), isKeyframe: false))
        XCTAssertFalse(p3.enqueued)
        XCTAssertEqual(queue.droppedFrames, 2)
    }

    func testKeyframePreservedBySheddingStaleFramesUnderBackpressure() {
        var queue = BoundedMediaSendQueue(maxQueuedFrames: 3, maxQueuedBytes: 32_768)

        _ = queue.enqueue(QueuedMediaFrame(packetType: .videoFrame, payload: Data(repeating: 1, count: 10_000), isKeyframe: true))
        _ = queue.enqueue(QueuedMediaFrame(packetType: .videoFrame, payload: Data(repeating: 2, count: 10_000), isKeyframe: false))
        _ = queue.enqueue(QueuedMediaFrame(packetType: .videoFrame, payload: Data(repeating: 3, count: 10_000), isKeyframe: false))

        // Queue is now full (3 frames / 30_000 bytes). New IDR (18_000 bytes) MUST be preserved and shed stale frames.
        let newIDR = queue.enqueue(QueuedMediaFrame(packetType: .videoFrame, payload: Data(repeating: 9, count: 18_000), isKeyframe: true))
        XCTAssertTrue(newIDR.enqueued)
        XCTAssertGreaterThanOrEqual(newIDR.droppedCount, 2)
        XCTAssertFalse(queue.awaitingKeyframeAfterDrop)
        XCTAssertLessThanOrEqual(queue.queuedBytes, 32_768)

        var dequeued: [QueuedMediaFrame] = []
        while let f = queue.dequeue() {
            dequeued.append(f)
        }
        XCTAssertEqual(dequeued.last?.isKeyframe, true)
        XCTAssertEqual(dequeued.last?.payload.first, 9)
    }

    func testTransportPortTrackerPreservesCustomPortAfterDisconnect() {
        var tracker = TransportPortTracker()
        tracker.beginListening(requestedPort: 51234)
        let bound = tracker.confirmBoundPort(51234)
        XCTAssertEqual(bound, 51234)
        XCTAssertEqual(tracker.stateAfterPeerDisconnect(), .listening(port: 51234))

        // Ephemeral port 0 bound by OS to 60123 must also be preserved on disconnect
        tracker.beginListening(requestedPort: 0)
        let ephemeral = tracker.confirmBoundPort(60123)
        XCTAssertEqual(ephemeral, 60123)
        XCTAssertEqual(tracker.stateAfterPeerDisconnect(), .listening(port: 60123))

        tracker.markStopped()
        XCTAssertEqual(tracker.stateAfterPeerDisconnect(), .stopped)
    }
}
