import SwiftUI
import UIKit
import WidgetKit

/// Watch-face complication and Smart Stack card. Shows what is playing with live track progress
/// (drawn by the system from the track's start and end, so it moves without timeline reloads);
/// when idle, shows how much music is on the watch. One tap opens the app and starts music.
struct RadioProvider: TimelineProvider {
    static let sample = ComplicationSnapshot(
        title: "Pale Blue Eyes", artist: "The Velvet Underground", station: "Late Wire",
        isPlaying: true, trackStart: .now.addingTimeInterval(-95), trackEnd: .now.addingTimeInterval(190),
        offlineTracks: 214, updated: .now)

    func placeholder(in context: Context) -> RadioEntry { RadioEntry(date: .now, snap: Self.sample, art: nil) }

    func getSnapshot(in context: Context, completion: @escaping (RadioEntry) -> Void) {
        let snap = ComplicationSnapshot.load()
        completion(context.isPreview && snap.updated == .distantPast
                   ? placeholder(in: context) : entry(.now, snap))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<RadioEntry>) -> Void) {
        let snap = ComplicationSnapshot.load()
        var entries = [entry(.now, snap)]
        // When the track runs out with no word from the app, fall back to the idle face.
        if snap.isLive(at: .now), let end = snap.trackEnd { entries.append(entry(end, snap)) }
        completion(Timeline(entries: entries, policy: .never))
    }

    private func entry(_ date: Date, _ snap: ComplicationSnapshot) -> RadioEntry {
        let art = ComplicationSnapshot.artURL.flatMap { try? Data(contentsOf: $0) }.flatMap(UIImage.init(data:))
        return RadioEntry(date: date, snap: snap, art: art)
    }
}

@main
struct RadioComplication: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "com.iantodd.ontotheradio.play", provider: RadioProvider()) { entry in
            RadioComplicationView(entry: entry)
                .containerBackground(.fill.tertiary, for: .widget)
                .widgetURL(URL(string: entry.live ? "ontotheradio://open" : "ontotheradio://play"))
        }
        .configurationDisplayName("Onto the Radio")
        .description("What's playing, with live progress. Tap to start music in your AirPods.")
        .supportedFamilies([.accessoryCircular, .accessoryCorner, .accessoryRectangular, .accessoryInline])
    }
}
