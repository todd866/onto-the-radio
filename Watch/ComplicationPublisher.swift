import Foundation
import Observation
import WidgetKit

/// Keeps the complication in step with playback: rewrites the shared snapshot and reloads the
/// widget timeline whenever the track, play state or offline count changes, foreground or not.
@MainActor
final class ComplicationPublisher {
    static let shared = ComplicationPublisher()
    private weak var engine: RadioEngine?
    private var last: ComplicationSnapshot?
    private var lastArtID: String?

    func start(engine: RadioEngine) {
        self.engine = engine
        observe()
    }

    private func observe() {
        guard let engine else { return }
        withObservationTracking {
            _ = engine.currentWork?.workId
            _ = engine.isPlaying
            _ = engine.offlineTrackCount
            _ = engine.durationSec
            _ = engine.activeLens?.name
            _ = engine.mixName
        } onChange: {
            Task { @MainActor [weak self] in
                // Let a burst of changes (new track: work, duration, play) settle into one write.
                try? await Task.sleep(for: .milliseconds(400))
                self?.publish()
                self?.observe()
            }
        }
        publish()
    }

    private func publish() {
        guard let engine else { return }
        let work = engine.currentWork
        let now = Date()
        var snap = ComplicationSnapshot(
            title: work?.title,
            artist: work?.creator,
            station: engine.mixName ?? engine.activeLens?.name,
            isPlaying: engine.isPlaying,
            trackStart: nil, trackEnd: nil,
            offlineTracks: engine.offlineTrackCount,
            updated: now)
        if work != nil, engine.durationSec > 1 {
            let start = now.addingTimeInterval(-engine.elapsedSec)
            snap.trackStart = start
            snap.trackEnd = start.addingTimeInterval(engine.durationSec)
        }
        // Ignore the timestamp when deciding whether anything a viewer would see has changed.
        var cmp = snap; cmp.updated = .distantPast; cmp.trackStart = nil; cmp.trackEnd = nil
        var prev = last; prev?.updated = .distantPast; prev?.trackStart = nil; prev?.trackEnd = nil
        guard cmp != prev else { return }

        let artID = work?.workId
        if artID != lastArtID {
            var art: Data? = nil
            if let work {
                if let url = engine.offlineStore.localArtURL(for: work) { art = try? Data(contentsOf: url) }
                if art == nil { art = work.localArtData }
                if let a = art, a.count > 400_000 { art = nil }
            }
            ComplicationSnapshot.saveArt(art)
        }
        snap.save()
        last = snap
        lastArtID = artID
        WidgetCenter.shared.reloadTimelines(ofKind: "com.iantodd.ontotheradio.play")
    }
}
