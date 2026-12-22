import SwiftUI
import UIKit

@main
struct GemCameraApp: App {
    @StateObject private var coordinator = SyncCoordinator()

    private var shouldStartCameraAutomatically: Bool {
        ProcessInfo.processInfo.environment["GEM_CAMERA_DISABLE_AUTOSTART"] != "1"
    }

    var body: some Scene {
        WindowGroup {
            MainCameraView(coordinator: coordinator)
                .preferredColorScheme(.dark)
                .onAppear {
                    UIApplication.shared.isIdleTimerDisabled = true
                    UIDevice.current.isBatteryMonitoringEnabled = true
                }
                .onDisappear {
                    UIApplication.shared.isIdleTimerDisabled = false
                }
                .task {
                    // Hosted XCTest runs inside the app process. Do not start a physical
                    // camera session or trigger privacy prompts while unit tests boot.
                    guard shouldStartCameraAutomatically else { return }
                    await coordinator.start()
                }
        }
    }
}
