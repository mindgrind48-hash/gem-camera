import SwiftUI
import UIKit

@main
struct GemCameraApp: App {
    @StateObject private var coordinator = SyncCoordinator()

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
                    await coordinator.start()
                }
        }
    }
}
