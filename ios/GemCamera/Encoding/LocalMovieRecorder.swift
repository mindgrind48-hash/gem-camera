import AVFoundation
import Foundation
import os

/// Manages local on-device QuickTime movie recording via AVCaptureMovieFileOutput,
/// including Cinematic Video metadata capture when supported by the active format.
public final class LocalMovieRecorder: NSObject, AVCaptureFileOutputRecordingDelegate, @unchecked Sendable {
    public let movieOutput = AVCaptureMovieFileOutput()
    private let completionLock = OSAllocatedUnfairLock<(@Sendable (Result<URL, Error>) -> Void)?>(initialState: nil)

    public var isRecording: Bool {
        movieOutput.isRecording
    }

    public func attach(to session: AVCaptureSession) {
        guard !session.outputs.contains(movieOutput) else { return }
        if session.canAddOutput(movieOutput) {
            session.addOutput(movieOutput)
            movieOutput.movieFragmentInterval = CMTime(seconds: 10, preferredTimescale: 1)
        }
    }

    public func startRecording(orientationDegrees: Int, onFinish: @escaping @Sendable (Result<URL, Error>) -> Void) {
        guard !movieOutput.isRecording else { return }
        if let conn = movieOutput.connection(with: .video),
           conn.isVideoRotationAngleSupported(CGFloat(orientationDegrees)) {
            conn.videoRotationAngle = CGFloat(orientationDegrees)
        }

        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withFullDate, .withTime, .withDashSeparatorInDate]
        let stamp = formatter.string(from: Date()).replacingOccurrences(of: ":", with: "-")
        let url = docs.appendingPathComponent("GemCamera_\(stamp).mov")

        completionLock.withLock { $0 = onFinish }
        movieOutput.startRecording(to: url, recordingDelegate: self)
    }

    public func stopRecording() {
        guard movieOutput.isRecording else { return }
        movieOutput.stopRecording()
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
