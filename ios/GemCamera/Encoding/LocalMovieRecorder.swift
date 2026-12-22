import AVFoundation
import Foundation
import os

/// Manages local on-device QuickTime movie recording via `AVCaptureMovieFileOutput`.
/// - On iOS 26.0+, native Cinematic Video is recorded automatically whenever
///   `AVCaptureDeviceInput.isCinematicVideoCaptureEnabled` is active.
/// - On iOS 27.0+ (when compiled with Xcode 27 / iOS 27 SDK), also supports inspecting
///   and configuring `AVCaptureMovieFileOutput` editable Cinematic metadata capture,
///   disabling `automaticallyAdjustsCinematicVideoMetadataCaptureEnabled` before manual control
///   and strictly refusing metadata changes while recording is active.
public final class LocalMovieRecorder: NSObject, AVCaptureFileOutputRecordingDelegate, @unchecked Sendable {
    public let movieOutput = AVCaptureMovieFileOutput()
    private let completionLock = OSAllocatedUnfairLock<(@Sendable (Result<URL, Error>) -> Void)?>(initialState: nil)

    public var isRecording: Bool {
        movieOutput.isRecording
    }

    public var isCinematicMetadataCaptureSupportedOnCurrentRuntime: Bool {
        #if compiler(>=6.4) && !GEM_DISABLE_IOS27_SDK_APIS
        if #available(iOS 27.0, *) {
            return movieOutput.isCinematicVideoMetadataCaptureSupported
        }
        #endif
        return false
    }

    public var isCinematicMetadataCaptureEnabledOnCurrentRuntime: Bool {
        #if compiler(>=6.4) && !GEM_DISABLE_IOS27_SDK_APIS
        if #available(iOS 27.0, *) {
            return movieOutput.isCinematicVideoMetadataCaptureEnabled
        }
        #endif
        return false
    }

    /// Manually configures editable Cinematic metadata capture on iOS 27.0+ (compiled with iOS 27 SDK).
    /// Returns `true` only when metadata capture is actually active on the current runtime.
    @discardableResult
    public func configureCinematicMetadataCapture(enabled: Bool) -> Bool {
        if case .reject = RecordingTransitionPolicy.evaluate(
            operation: .cinematicMetadataChange,
            isRecording: movieOutput.isRecording
        ) {
            return isCinematicMetadataCaptureEnabledOnCurrentRuntime
        }
        #if compiler(>=6.4) && !GEM_DISABLE_IOS27_SDK_APIS
        if #available(iOS 27.0, *) {
            if enabled {
                guard movieOutput.isCinematicVideoMetadataCaptureSupported else {
                    return false
                }
                movieOutput.automaticallyAdjustsCinematicVideoMetadataCaptureEnabled = false
                movieOutput.isCinematicVideoMetadataCaptureEnabled = true
                return movieOutput.isCinematicVideoMetadataCaptureEnabled
            } else {
                if movieOutput.isCinematicVideoMetadataCaptureEnabled {
                    movieOutput.automaticallyAdjustsCinematicVideoMetadataCaptureEnabled = false
                    movieOutput.isCinematicVideoMetadataCaptureEnabled = false
                }
                return false
            }
        }
        #else
        _ = enabled
        #endif
        return false
    }

    public func attach(to session: AVCaptureSession) {
        guard !session.outputs.contains(movieOutput) else { return }
        if session.canAddOutput(movieOutput) {
            session.addOutput(movieOutput)
            movieOutput.movieFragmentInterval = CMTime(seconds: 10, preferredTimescale: 1)
        }
    }

    @discardableResult
    public func startRecording(orientationDegrees: Int, onFinish: @escaping @Sendable (Result<URL, Error>) -> Void) -> Bool {
        guard !movieOutput.isRecording else { return false }
        guard movieOutput.connections.contains(where: { $0.isActive && $0.isEnabled }) else {
            onFinish(.failure(CameraEngineError.configuration("Movie recording output has no active capture connection.")))
            return false
        }
        if let conn = movieOutput.connection(with: .video),
           conn.isVideoRotationAngleSupported(CGFloat(orientationDegrees)) {
            conn.videoRotationAngle = CGFloat(orientationDegrees)
        }

        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withFullDate, .withTime, .withDashSeparatorInDate]
        let stamp = formatter.string(from: Date()).replacingOccurrences(of: ":", with: "-")
        let uniqueSuffix = String(UUID().uuidString.prefix(8))
        let url = docs.appendingPathComponent("GemCamera_\(stamp)_\(uniqueSuffix).mov")

        completionLock.withLock { $0 = onFinish }
        movieOutput.startRecording(to: url, recordingDelegate: self)
        return true
    }

    @discardableResult
    public func stopRecording() -> Bool {
        guard movieOutput.isRecording else { return false }
        movieOutput.stopRecording()
        return true
    }

    public func syncVideoConnection(stabilizationMode: AVCaptureVideoStabilizationMode, orientationDegrees: Int, isMirrored: Bool) {
        guard let conn = movieOutput.connection(with: .video) else { return }
        conn.preferredVideoStabilizationMode = stabilizationMode
        if conn.isVideoRotationAngleSupported(CGFloat(orientationDegrees)) {
            conn.videoRotationAngle = CGFloat(orientationDegrees)
        }
        if conn.isVideoMirroringSupported {
            conn.isVideoMirrored = isMirrored
        }
    }

    public func fileOutput(
        _ output: AVCaptureFileOutput,
        didFinishRecordingTo outputFileURL: URL,
        from connections: [AVCaptureConnection],
        error: Error?
    ) {
        let handler = completionLock.withLock { h -> (@Sendable (Result<URL, Error>) -> Void)? in
            let current = h
            h = nil
            return current
        }
        if let error {
            handler?(.failure(error))
        } else {
            handler?(.success(outputFileURL))
        }
    }
}
