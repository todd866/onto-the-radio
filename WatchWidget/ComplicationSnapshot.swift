import Foundation

/// What the watch app is playing, shared with the complication through the App Group.
/// Written by the watch app on every track or play/pause change; read by the widget.
struct ComplicationSnapshot: Codable, Equatable {
    var title: String?
    var artist: String?
    var station: String?
    var isPlaying: Bool
    /// When the current track started, adjusted for elapsed time, so the widget can draw live progress.
    var trackStart: Date?
    var trackEnd: Date?
    var offlineTracks: Int
    var updated: Date

    static let appGroup = "group.com.iantodd.ontotheradio"
    static let empty = ComplicationSnapshot(isPlaying: false, offlineTracks: 0, updated: .distantPast)

    private static var dir: URL? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroup)
    }
    static var artURL: URL? { dir?.appendingPathComponent("complication-art.jpg") }
    private static var fileURL: URL? { dir?.appendingPathComponent("complication.json") }

    static func load() -> ComplicationSnapshot {
        guard let url = fileURL, let data = try? Data(contentsOf: url),
              let snap = try? JSONDecoder().decode(ComplicationSnapshot.self, from: data) else { return .empty }
        return snap
    }

    func save() {
        guard let url = Self.fileURL, let data = try? JSONEncoder().encode(self) else { return }
        try? data.write(to: url, options: .atomic)
    }

    static func saveArt(_ art: Data?) {
        guard let artURL else { return }
        if let art { try? art.write(to: artURL, options: .atomic) }
        else { try? FileManager.default.removeItem(at: artURL) }
    }

    /// Playing and the track has not yet run out.
    func isLive(at date: Date) -> Bool {
        guard isPlaying, let end = trackEnd else { return false }
        return date < end
    }
}
