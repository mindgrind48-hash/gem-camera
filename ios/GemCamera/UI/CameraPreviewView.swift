import AVFoundation
import SwiftUI
import UIKit

public struct PreviewTapLocation: Sendable, Equatable {
    public let devicePoint: CGPoint
    public let viewPoint: CGPoint

    public init(devicePoint: CGPoint, viewPoint: CGPoint) {
        self.devicePoint = devicePoint
        self.viewPoint = viewPoint
    }
}

public struct CameraPreviewView: UIViewRepresentable {
    public let session: AVCaptureSession
    public let orientationDegrees: Int
    public let onTapPoint: @MainActor (PreviewTapLocation) -> Void

    public init(
        session: AVCaptureSession,
        orientationDegrees: Int,
        onTapPoint: @escaping @MainActor (PreviewTapLocation) -> Void
    ) {
        self.session = session
        self.orientationDegrees = orientationDegrees
        self.onTapPoint = onTapPoint
    }

    public func makeCoordinator() -> Coordinator {
        Coordinator(onTapPoint: onTapPoint)
    }

    public func makeUIView(context: Context) -> PreviewUIView {
        let view = PreviewUIView()
        view.previewLayer.session = session
        view.previewLayer.videoGravity = .resizeAspectFill
        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleTap(_:)))
        view.addGestureRecognizer(tap)
        context.coordinator.previewView = view
        return view
    }

    public func updateUIView(_ uiView: PreviewUIView, context: Context) {
        context.coordinator.onTapPoint = onTapPoint
        if uiView.previewLayer.session !== session {
            uiView.previewLayer.session = session
        }
        if let connection = uiView.previewLayer.connection,
           connection.isVideoRotationAngleSupported(CGFloat(orientationDegrees)) {
            connection.videoRotationAngle = CGFloat(orientationDegrees)
        }
    }

    @MainActor
    public final class Coordinator: NSObject {
        weak var previewView: PreviewUIView?
        var onTapPoint: @MainActor (PreviewTapLocation) -> Void

        init(onTapPoint: @escaping @MainActor (PreviewTapLocation) -> Void) {
            self.onTapPoint = onTapPoint
        }

        @objc func handleTap(_ gesture: UITapGestureRecognizer) {
            guard let view = previewView else { return }
            let location = gesture.location(in: view)
            let devicePoint = view.previewLayer.captureDevicePointConverted(fromLayerPoint: location)
            onTapPoint(PreviewTapLocation(devicePoint: devicePoint, viewPoint: location))
        }
    }
}

public final class PreviewUIView: UIView {
    public override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
    public var previewLayer: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }

    public override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        previewLayer.videoGravity = .resizeAspectFill
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
}
