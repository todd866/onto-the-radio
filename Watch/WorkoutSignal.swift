import Foundation

/// "A workout is running", written by Pace's watch app into the App Group both apps share
/// (group.com.iantodd.workout). Onto the Radio only reads it. The two apps stay separate; this
/// is how OtR knows to offer a workout mix. Pace's copy of this file writes the same keys.
enum WorkoutSignal {
    static let group = "group.com.iantodd.workout"
    /// A session older than this with no end recorded is treated as abandoned.
    static let staleAfter: TimeInterval = 4 * 3600

    private static var defaults: UserDefaults? { UserDefaults(suiteName: group) }

    /// The running workout's start time, or nil when none is running.
    static var activeSince: Date? {
        guard let d = defaults, d.bool(forKey: "active") else { return nil }
        let started = Date(timeIntervalSince1970: d.double(forKey: "started"))
        return Date().timeIntervalSince(started) < staleAfter ? started : nil
    }

    static var isActive: Bool { activeSince != nil }

    /// Energy to aim the mix at (0...1); Pace may lower it on a low-readiness day.
    static var intensity: Double {
        let v = defaults?.double(forKey: "intensity") ?? 0
        return v > 0 ? min(1, v) : 0.8
    }
}
