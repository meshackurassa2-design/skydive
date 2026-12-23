import PhoneProbeCore
import SwiftUI
import UIKit

/// Lets iOS relaunch Skydive in the background to finish the offline model download.
final class SkydiveAppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication,
                     handleEventsForBackgroundURLSession identifier: String,
                     completionHandler: @escaping () -> Void) {
        guard identifier == OfflineModelStore.sessionIdentifier else {
            completionHandler()
            return
        }
        OfflineModelStore.shared.backgroundCompletionHandler = completionHandler
        OfflineModelStore.shared.reattach()
    }
}

@main
struct PhoneProbeApp: App {
    @UIApplicationDelegateAdaptor(SkydiveAppDelegate.self) private var appDelegate

    init() {
        SessionActivity.clearPreviousSessions()
        ContinuedWork.shared.prepareConfiguration()
        NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: .main
        ) { _ in
            Task { await LocalLlamaActor.shared.unload() }
        }
    }
    var body: some Scene {
        WindowGroup { GlideHome() }
    }
}
