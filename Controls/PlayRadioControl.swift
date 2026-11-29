import AppIntents
import SwiftUI
import WidgetKit

/// One-press Lock Screen, Control Centre, and Action Button control that starts
/// Onto the Radio in the background via StartDriveRadioIntent (AudioPlaybackIntent).
@available(iOS 18.0, *)
struct PlayRadioControl: ControlWidget {
    static let kind = "com.iantodd.ontotheradio.controls.play"

    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: Self.kind) {
            ControlWidgetButton(action: StartDriveRadioIntent()) {
                Label("Play Radio", systemImage: "radio.fill")
            }
        }
        .displayName("Play Radio")
        .description("Start Onto the Radio in one press.")
    }
}

@main
struct OntoTheRadioControlsBundle: WidgetBundle {
    var body: some Widget {
        PlayRadioControl()
    }
}
