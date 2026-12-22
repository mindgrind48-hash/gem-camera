import Foundation
import Network
import os

public enum TransportConnectionState: Equatable, Sendable {
    case stopped
    case listening(port: UInt16)
    case connected(peerDescription: String, kind: String)
    case failed(String)
}

public struct QueuedMediaFrame: Sendable, Equatable {
    public let packetType: GemPacketType
    public let payload: Data
    public let isKeyframe: Bool

    public init(packetType: GemPacketType, payload: Data, isKeyframe: Bool) {
        self.packetType = packetType
        self.payload = payload
        self.isKeyframe = isKeyframe
    }

    public var isVideo: Bool {
        packetType == .videoFrame || packetType == .depthFrame
    }
}

public struct MediaEnqueueResult: Sendable, Equatable {
    public let enqueued: Bool
    public let droppedCount: Int
    public let shouldRequestKeyframe: Bool

    public init(enqueued: Bool, droppedCount: Int, shouldRequestKeyframe: Bool) {
        self.enqueued = enqueued
        self.droppedCount = droppedCount
        self.shouldRequestKeyframe = shouldRequestKeyframe
    }
}

public struct MediaQueueMetrics: Sendable, Equatable {
    public let queuedCount: Int
    public let queuedBytes: Int
    public let droppedFrames: UInt64
    public let peakQueuedBytes: Int
}

/// Bounded asynchronous media-send queue enforcing both queue depth and byte-budget limits.
/// - Allows smooth pipelining when a single NWConnection send is in flight (no blind dropping).
/// - Sheds non-keyframe video frames under real backpressure while preserving IDR keyframes.
/// - Tracks video reference dependency gaps so broken P-frame chains are skipped until the next IDR.
public struct BoundedMediaSendQueue: Sendable {
    public let maxQueuedFrames: Int
    public let maxQueuedBytes: Int

    private var frames: [QueuedMediaFrame] = []
    public private(set) var queuedBytes: Int = 0
    public private(set) var droppedFrames: UInt64 = 0
    public private(set) var peakQueuedBytes: Int = 0
    public private(set) var awaitingKeyframeAfterDrop: Bool = false

    public init(maxQueuedFrames: Int = 8, maxQueuedBytes: Int = 4 * 1024 * 1024) {
        self.maxQueuedFrames = max(1, maxQueuedFrames)
        self.maxQueuedBytes = max(16 * 1024, maxQueuedBytes)
    }

    public var count: Int { frames.count }
    public var isEmpty: Bool { frames.isEmpty }

    public var metrics: MediaQueueMetrics {
        MediaQueueMetrics(
            queuedCount: frames.count,
            queuedBytes: queuedBytes,
            droppedFrames: droppedFrames,
            peakQueuedBytes: peakQueuedBytes
        )
    }

    @discardableResult
    public mutating func enqueue(_ frame: QueuedMediaFrame) -> MediaEnqueueResult {
        let frameSize = frame.payload.count

        if frame.isVideo && !frame.isKeyframe {
            // Do not send dependent P-frames after a prior video drop until a clean IDR arrives.
            if awaitingKeyframeAfterDrop {
                droppedFrames &+= 1
                return MediaEnqueueResult(enqueued: false, droppedCount: 1, shouldRequestKeyframe: false)
            }

            if frames.count >= maxQueuedFrames || (queuedBytes + frameSize) > maxQueuedBytes {
                droppedFrames &+= 1
                awaitingKeyframeAfterDrop = true
                return MediaEnqueueResult(enqueued: false, droppedCount: 1, shouldRequestKeyframe: true)
            }

            appendInternal(frame)
            return MediaEnqueueResult(enqueued: true, droppedCount: 0, shouldRequestKeyframe: false)
        }

        if frame.isVideo && frame.isKeyframe {
            // Fresh IDR heals any prior drop gap.
            awaitingKeyframeAfterDrop = false
            var droppedNow = 0

            // First shed stale non-keyframe video frames so the receiver jumps cleanly to the new IDR.
            if frames.count >= maxQueuedFrames || (queuedBytes + frameSize) > maxQueuedBytes {
                droppedNow += removeMatching { $0.isVideo && !$0.isKeyframe }
            }

            // If still over capacity, shed superseded older keyframes (newest IDR always wins).
            while !frames.isEmpty && (frames.count >= maxQueuedFrames || (queuedBytes + frameSize) > maxQueuedBytes) {
                if let oldestVideoIdx = frames.firstIndex(where: { $0.isVideo }) {
                    removeFrame(at: oldestVideoIdx)
                    droppedNow += 1
                } else {
                    // Only audio frames remain; drop oldest audio frame to make room for the IDR.
                    removeFrame(at: 0)
                    droppedNow += 1
                }
            }

            // Always admit the freshest keyframe (even if a single IDR exceeds maxQueuedBytes when queue is empty)
            // so the stream can never stall permanently.
            appendInternal(frame)
            return MediaEnqueueResult(enqueued: true, droppedCount: droppedNow, shouldRequestKeyframe: false)
        }

        // Audio frame: prioritize low latency; shed oldest non-keyframe video frame if needed before dropping audio.
        var droppedNow = 0
        while frames.count >= maxQueuedFrames || (queuedBytes + frameSize) > maxQueuedBytes {
            if let staleVideoIdx = frames.firstIndex(where: { $0.isVideo && !$0.isKeyframe }) {
                removeFrame(at: staleVideoIdx)
                droppedNow += 1
                awaitingKeyframeAfterDrop = true
            } else {
                droppedFrames &+= 1
                return MediaEnqueueResult(
                    enqueued: false,
                    droppedCount: droppedNow + 1,
                    shouldRequestKeyframe: droppedNow > 0
                )
            }
        }

        appendInternal(frame)
        return MediaEnqueueResult(
            enqueued: true,
            droppedCount: droppedNow,
            shouldRequestKeyframe: droppedNow > 0
        )
    }

    public mutating func dequeue() -> QueuedMediaFrame? {
        guard !frames.isEmpty else { return nil }
        let frame = frames.removeFirst()
        queuedBytes = max(0, queuedBytes - frame.payload.count)
        return frame
    }

    public mutating func reset(preserveDropCounter: Bool = false) {
        frames.removeAll(keepingCapacity: false)
        queuedBytes = 0
        awaitingKeyframeAfterDrop = false
        if !preserveDropCounter {
            droppedFrames = 0
            peakQueuedBytes = 0
        }
    }

    private mutating func appendInternal(_ frame: QueuedMediaFrame) {
        frames.append(frame)
        queuedBytes += frame.payload.count
        if queuedBytes > peakQueuedBytes {
            peakQueuedBytes = queuedBytes
        }
    }

    private mutating func removeFrame(at index: Int) {
        let removed = frames.remove(at: index)
        queuedBytes = max(0, queuedBytes - removed.payload.count)
        droppedFrames &+= 1
    }

    private mutating func removeMatching(_ predicate: (QueuedMediaFrame) -> Bool) -> Int {
        var removedCount = 0
        var kept: [QueuedMediaFrame] = []
        kept.reserveCapacity(frames.count)
        for frame in frames {
            if predicate(frame) {
                queuedBytes = max(0, queuedBytes - frame.payload.count)
                droppedFrames &+= 1
                removedCount += 1
            } else {
                kept.append(frame)
            }
        }
        frames = kept
        return removedCount
    }
}

/// Tracks listener port lifecycle cleanly across start, bind, disconnect, and stop transitions.
public struct TransportPortTracker: Sendable, Equatable {
    public private(set) var configuredPort: UInt16 = GemProtocolConstants.defaultTCPPort
    public private(set) var boundPort: UInt16 = GemProtocolConstants.defaultTCPPort
    public private(set) var isListening: Bool = false

    public init() {}

    public mutating func beginListening(requestedPort: UInt16) {
        configuredPort = requestedPort
        boundPort = requestedPort
        isListening = true
    }

    public mutating func confirmBoundPort(_ actualPort: UInt16?) -> UInt16 {
        let resolved = (actualPort ?? 0) > 0 ? actualPort! : configuredPort
        boundPort = resolved
        isListening = true
        return resolved
    }

    public func stateAfterPeerDisconnect() -> TransportConnectionState {
        isListening ? .listening(port: boundPort) : .stopped
    }

    public mutating func markStopped() {
        isListening = false
    }
}

/// Network.framework TCP listener advertising Bonjour `_gemcamera._tcp`.
/// Serves both Wi-Fi LAN peers and USB connections tunneled through Windows usbmuxd.
public final class TransportServer: @unchecked Sendable {
    private let networkQueue = DispatchQueue(label: "com.gemcamera.transport", qos: .userInteractive)
    private var listener: NWListener?
    private var activeConnection: NWConnection?
    private var deframer = GemPacketDeframer()
    private var outboundSequence: UInt32 = 0

    private var portTracker = TransportPortTracker()
    private var mediaQueue: BoundedMediaSendQueue
    private var mediaSendInFlight = false

    private let metricsLock = OSAllocatedUnfairLock(initialState: MediaQueueMetrics(queuedCount: 0, queuedBytes: 0, droppedFrames: 0, peakQueuedBytes: 0))
    private let callbacks = OSAllocatedUnfairLock(initialState: Callbacks())

    private struct Callbacks: Sendable {
        var onStateChange: (@Sendable (TransportConnectionState) -> Void)?
        var onPacketReceived: (@Sendable (GemPacket) -> Void)?
        var onBackpressureKeyframeNeeded: (@Sendable () -> Void)?
    }

    public init(maxQueuedMediaFrames: Int = 8, maxQueuedMediaBytes: Int = 4 * 1024 * 1024) {
        self.mediaQueue = BoundedMediaSendQueue(
            maxQueuedFrames: maxQueuedMediaFrames,
            maxQueuedBytes: maxQueuedMediaBytes
        )
    }

    public var currentListeningPort: UInt16 {
        networkQueue.sync { portTracker.boundPort }
    }

    public var mediaQueueMetrics: MediaQueueMetrics {
        metricsLock.withLock { $0 }
    }

    public func setHandlers(
        onStateChange: @escaping @Sendable (TransportConnectionState) -> Void,
        onPacketReceived: @escaping @Sendable (GemPacket) -> Void,
        onBackpressureKeyframeNeeded: (@Sendable () -> Void)? = nil
    ) {
        callbacks.withLock {
            $0.onStateChange = onStateChange
            $0.onPacketReceived = onPacketReceived
            $0.onBackpressureKeyframeNeeded = onBackpressureKeyframeNeeded
        }
    }

    public func start(port: UInt16 = GemProtocolConstants.defaultTCPPort) {
        networkQueue.async { [weak self] in
            self?.startLocked(port: port)
        }
    }

    public func stop() {
        networkQueue.async { [weak self] in
            self?.stopLocked()
        }
    }

    public func sendControlPacket(type: GemPacketType, payload: Data, urgent: Bool = false) {
        guard payload.count <= Int(GemProtocolConstants.maxPayloadLength) else { return }
        networkQueue.async { [weak self] in
            guard let self, let conn = self.activeConnection else { return }
            self.outboundSequence &+= 1
            let flags: UInt16 = urgent ? GemPacketFlags.urgent.rawValue : 0
            let header = GemPacketHeader(
                packetType: type,
                flags: flags,
                payloadLength: UInt32(payload.count),
                sequenceNumber: self.outboundSequence
            )
            let packetBytes = GemPacket(header: header, payload: payload).encode()
            conn.send(content: packetBytes, completion: .contentProcessed { [weak self] error in
                guard let self, self.activeConnection === conn else { return }
                if error != nil {
                    self.dropActiveConnectionLocked()
                }
            })
        }
    }

    /// Enqueues media frames into the bounded asynchronous send queue and pumps sequentially.
    public func sendMediaPacket(type: GemPacketType, payload: Data, isKeyframe: Bool = false) {
        guard payload.count <= Int(GemProtocolConstants.maxPayloadLength) else { return }
        networkQueue.async { [weak self] in
            guard let self, self.activeConnection != nil else { return }
            let frame = QueuedMediaFrame(packetType: type, payload: payload, isKeyframe: isKeyframe)
            let result = self.mediaQueue.enqueue(frame)
            self.publishMetricsLocked()

            if result.shouldRequestKeyframe {
                self.callbacks.withLock { $0.onBackpressureKeyframeNeeded }?()
            }

            if result.enqueued {
                self.drainMediaQueueLocked()
            }
        }
    }

    private func drainMediaQueueLocked() {
        guard !mediaSendInFlight, let conn = activeConnection, let next = mediaQueue.dequeue() else {
            return
        }
        publishMetricsLocked()

        mediaSendInFlight = true
        outboundSequence &+= 1
        let header = GemPacketHeader(
            packetType: next.packetType,
            flags: 0,
            payloadLength: UInt32(next.payload.count),
            sequenceNumber: outboundSequence
        )
        let packetBytes = GemPacket(header: header, payload: next.payload).encode()

        conn.send(content: packetBytes, completion: .contentProcessed { [weak self] error in
            guard let self else { return }
            // NWConnection delivers completion callbacks on the connection's queue (networkQueue).
            guard self.activeConnection === conn else { return }
            self.mediaSendInFlight = false
            if error != nil {
                self.dropActiveConnectionLocked()
                return
            }
            self.drainMediaQueueLocked()
        })
    }

    private func publishMetricsLocked() {
        let snapshot = mediaQueue.metrics
        metricsLock.withLock { $0 = snapshot }
    }

    private func startLocked(port: UInt16) {
        stopLocked()

        let tcpOptions = NWProtocolTCP.Options()
        tcpOptions.noDelay = true
        tcpOptions.enableKeepalive = true
        tcpOptions.keepaliveIdle = 2
        tcpOptions.keepaliveInterval = 1
        tcpOptions.keepaliveCount = 3

        let params = NWParameters(tls: nil, tcp: tcpOptions)
        params.allowLocalEndpointReuse = true

        guard let nwPort = NWEndpoint.Port(rawValue: port) else {
            notifyState(.failed("Invalid TCP port \(port)."))
            return
        }

        do {
            portTracker.beginListening(requestedPort: port)
            let newListener = try NWListener(using: params, on: nwPort)
            newListener.service = NWListener.Service(type: GemProtocolConstants.bonjourServiceType)

            newListener.stateUpdateHandler = { [weak self, weak newListener] state in
                guard let self, let activeListener = newListener, self.listener === activeListener else { return }
                switch state {
                case .ready:
                    let resolvedPort = self.portTracker.confirmBoundPort(activeListener.port?.rawValue)
                    self.notifyState(.listening(port: resolvedPort))
                case .failed(let err):
                    self.portTracker.markStopped()
                    self.notifyState(.failed(err.localizedDescription))
                case .cancelled:
                    self.portTracker.markStopped()
                default:
                    break
                }
            }

            newListener.newConnectionHandler = { [weak self] connection in
                self?.acceptConnectionLocked(connection)
            }

            listener = newListener
            newListener.start(queue: networkQueue)
        } catch {
            portTracker.markStopped()
            notifyState(.failed(error.localizedDescription))
        }
    }

    private func stopLocked() {
        portTracker.markStopped()
        if let existingListener = listener {
            existingListener.stateUpdateHandler = nil
            existingListener.newConnectionHandler = nil
            existingListener.cancel()
        }
        listener = nil
        dropActiveConnectionLocked()
        notifyState(.stopped)
    }

    private func acceptConnectionLocked(_ connection: NWConnection) {
        dropActiveConnectionLocked(notifyListening: false)
        activeConnection = connection
        deframer.reset()
        mediaQueue.reset(preserveDropCounter: false)
        mediaSendInFlight = false
        publishMetricsLocked()

        connection.stateUpdateHandler = { [weak self, weak connection] state in
            guard let self, let activeConn = connection else { return }
            switch state {
            case .ready:
                guard self.activeConnection === activeConn else { return }
                let desc = "\(activeConn.endpoint)"
                let kind = desc.contains("127.0.0.1") || desc.contains("::1") ? "USB" : "Wi-Fi"
                self.notifyState(.connected(peerDescription: desc, kind: kind))
                self.receiveLoopLocked(activeConn)
            case .failed, .cancelled:
                if self.activeConnection === activeConn {
                    self.dropActiveConnectionLocked()
                }
            default:
                break
            }
        }
        connection.start(queue: networkQueue)
    }

    private func receiveLoopLocked(_ connection: NWConnection) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, isComplete, error in
            guard let self, self.activeConnection === connection else { return }
            if let data, !data.isEmpty {
                do {
                    let packets = try self.deframer.append(data)
                    let handler = self.callbacks.withLock { $0.onPacketReceived }
                    for packet in packets {
                        handler?(packet)
                    }
                } catch {
                    self.dropActiveConnectionLocked()
                    return
                }
            }

            if isComplete || error != nil {
                self.dropActiveConnectionLocked()
                return
            }

            if self.activeConnection === connection {
                self.receiveLoopLocked(connection)
            }
        }
    }

    private func dropActiveConnectionLocked(notifyListening: Bool = true) {
        if let conn = activeConnection {
            conn.stateUpdateHandler = nil
            conn.cancel()
        }
        activeConnection = nil
        mediaSendInFlight = false
        mediaQueue.reset(preserveDropCounter: true)
        deframer.reset()
        publishMetricsLocked()
        if notifyListening && listener != nil && portTracker.isListening {
            notifyState(portTracker.stateAfterPeerDisconnect())
        }
    }

    private func notifyState(_ state: TransportConnectionState) {
        callbacks.withLock { $0.onStateChange }?(state)
    }
}
