import SwiftUI
#if os(iOS)
import UIKit

final class RadioAppDelegate: NSObject, UIApplicationDelegate {
    func application(
        _ application: UIApplication,
        configurationForConnecting connectingSceneSession: UISceneSession,
        options: UIScene.ConnectionOptions
    ) -> UISceneConfiguration {
        if let shortcut = options.shortcutItem {
            RadioQuickActionRouter.dispatch(shortcut.type)
        }
        let cfg = UISceneConfiguration(name: nil, sessionRole: connectingSceneSession.role)
        cfg.delegateClass = RadioSceneDelegate.self
        return cfg
    }

    /// Relay downloads for the watch finished while the app was suspended.
    func application(_ application: UIApplication, handleEventsForBackgroundURLSession identifier: String,
                     completionHandler: @escaping () -> Void) {
        guard identifier == WatchLibraryRelay.sessionID else { completionHandler(); return }
        Task { @MainActor in
            WatchLibraryRelay.shared.backgroundCompletion = completionHandler
            WatchLibraryRelay.shared.start(engine: RadioEngine.shared)
        }
    }
}

final class RadioSceneDelegate: NSObject, UIWindowSceneDelegate {
    func windowScene(
        _ windowScene: UIWindowScene,
        performActionFor shortcutItem: UIApplicationShortcutItem,
        completionHandler: @escaping (Bool) -> Void
    ) {
        RadioQuickActionRouter.dispatch(shortcutItem.type)
        completionHandler(true)
    }
}
#endif

@main
struct OntoTheRadioApp: App {
    #if os(iOS)
    @UIApplicationDelegateAdaptor(RadioAppDelegate.self) private var appDelegate
    #endif
    @State private var engine = RadioEngine.shared
    @Environment(\.scenePhase) private var scenePhase

    #if os(iOS)
    init() {
        WatchMirror.shared.start(engine: RadioEngine.shared)
        WatchLibraryRelay.shared.start(engine: RadioEngine.shared)
    }
    #endif

    var body: some Scene {
        WindowGroup {
            RadioScreen(engine: engine)
                .onOpenURL { url in
                    engine.handleDeepLink(url)
                }
                #if os(iOS)
                // Copy the offline store to the watch so it plays without this phone.
                .onChange(of: scenePhase) { _, phase in
                    if phase == .active { WatchMirror.shared.push(); WatchLibraryRelay.shared.pump() }
                }
                .onChange(of: engine.offlineTrackCount) { _, _ in WatchMirror.shared.push() }
                .onChange(of: engine.savedStations.count) { _, _ in WatchMirror.shared.push() }
                #endif
                #if os(macOS)
                .frame(minWidth: 440, idealWidth: 920, minHeight: 580, idealHeight: 680)
                #endif
        }
        #if os(macOS)
        .commands {
            CommandMenu("Playback") {
                Button(engine.isPlaying ? "Pause" : "Play") {
                    engine.togglePlay()
                }
                .keyboardShortcut(.space, modifiers: [])

                Button("Next Track") {
                    engine.skipNext()
                }
                .keyboardShortcut(.rightArrow, modifiers: .command)

                Button("Previous Track") {
                    engine.skipPrevious()
                }
                .keyboardShortcut(.leftArrow, modifiers: .command)
            }
        }
        #endif
    }
}
