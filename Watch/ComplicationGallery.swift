#if DEBUG
import SwiftUI
import WidgetKit

/// Launch with `-complicationGallery` to see every complication family with sample data
/// (playing, paused, idle) in tinted and full-colour rendering. Used for screenshots only.
struct ComplicationGallery: View {
    private var art: UIImage? {
        let r = ImageRenderer(content: LinearGradient(colors: [.orange, .purple], startPoint: .topLeading, endPoint: .bottomTrailing)
            .overlay(Image(systemName: "music.note").font(.system(size: 40)).foregroundStyle(.white))
            .frame(width: 120, height: 120))
        r.scale = 2
        return r.uiImage
    }
    private var entries: [(String, RadioEntry)] {
        let now = Date()
        let live = ComplicationSnapshot(title: "Pale Blue Eyes", artist: "The Velvet Underground", station: "Late Wire",
            isPlaying: true, trackStart: now.addingTimeInterval(-95), trackEnd: now.addingTimeInterval(190),
            offlineTracks: 214, updated: now)
        var paused = live; paused.isPlaying = false
        let idle = ComplicationSnapshot(isPlaying: false, offlineTracks: 214, updated: now)
        return [("Playing", RadioEntry(date: now, snap: live, art: art)),
                ("Paused", RadioEntry(date: now, snap: paused, art: art)),
                ("Idle", RadioEntry(date: now, snap: idle, art: nil))]
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(entries, id: \.0) { name, entry in
                    Text(name).font(.caption2).foregroundStyle(.secondary)
                    cell(entry, .accessoryRectangular, true).frame(width: 180, height: 76)
                    HStack(spacing: 8) {
                        cell(entry, .accessoryCircular, false).frame(width: 50, height: 50)
                        cell(entry, .accessoryCorner, false).frame(width: 40, height: 40)
                    }
                    cell(entry, .accessoryInline, false).frame(width: 180, height: 20)
                }
            }
            .scaleEffect(0.62, anchor: .topLeading)
        }
    }

    private func cell(_ e: RadioEntry, _ f: WidgetFamily, _ full: Bool) -> some View {
        RadioComplicationView(entry: e, familyOverride: f, fullColorOverride: full)
            .padding(4)
            .background(RoundedRectangle(cornerRadius: 10).fill(Color.white.opacity(0.08)))
    }
}
#endif
