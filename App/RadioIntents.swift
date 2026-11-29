import AppIntents
import Foundation

struct StartDriveRadioIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "Play Drive Radio"
    static let description = IntentDescription("Starts curated Onto the Radio playback in the background for CarPlay and driving.")
    static let openAppWhenRun: Bool = false
    static let authenticationPolicy: IntentAuthenticationPolicy = .alwaysAllowed
    #if ONTO_CONTROLS_EXTENSION
    // Keep Shortcuts discovery on the host app target so the action is not duplicated.
    static let isDiscoverable: Bool = false
    #endif

    @Parameter(title: "Station")
    var station: String?

    @Parameter(title: "Mood")
    var mood: String?

    init() {}

    init(station: String? = nil, mood: String? = nil) {
        self.station = station
        self.mood = mood
    }

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        #if ONTO_CONTROLS_EXTENSION
        // AudioPlaybackIntent runs in the host app process; this keeps the Controls
        // extension lightweight without pulling in the full playback engine.
        return .result(dialog: IntentDialog(stringLiteral: "Starting Onto the Radio"))
        #else
        let result = await RadioEngine.shared.startDrivePlayback(stationKey: station, mood: mood)
        if result.started {
            return .result(dialog: IntentDialog(stringLiteral: "Playing \(result.stationName): \(result.trackTitle)"))
        }
        return .result(dialog: IntentDialog(stringLiteral: "Ready: \(result.stationName)"))
        #endif
    }
}

#if !ONTO_CONTROLS_EXTENSION
struct OntoTheRadioShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: StartDriveRadioIntent(),
            phrases: [
                "Play drive radio in \(.applicationName)",
                "Start music in \(.applicationName)"
            ],
            shortTitle: "Play Drive Radio",
            systemImageName: "car.fill"
        )
    }
}
#endif
