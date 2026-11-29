import Foundation
#if os(iOS) && canImport(WatchConnectivity)
import WatchConnectivity

/// Fills the watch with the whole home library, not just the phone's 1.5 GB offline set.
///
/// The watch cannot reach the home server (tailnet), so the phone relays: it downloads songs in a
/// background URLSession (which carries on, and relaunches this app, while it is suspended),
/// hands each finished file to WatchConnectivity, and deletes its own copy once the watch has it.
/// Songs go liked-first, then most played (the server's `/api/library` order), at the server's
/// 256 kbps AAC. It stops while the watch has less than `watchReserveBytes` free, and keeps at
/// most `phoneBufferBytes` waiting on the phone so the phone does not fill up.
@MainActor
public final class WatchLibraryRelay: NSObject {
    public static let shared = WatchLibraryRelay()
    public static let sessionID = "com.iantodd.ontotheradio.watch-relay"

    static let libraryFile = "watchlib.json"
    static let watchReserveBytes: Int64 = 2_000_000_000
    static let phoneBufferBytes: Int64 = 1_200_000_000
    static let maxDownloads = 8
    static let refreshEvery: TimeInterval = 6 * 3600

    private weak var engine: RadioEngine?
    private var store: OfflineMediaStore { OfflineMediaStore.shared }
    /// Background-session completion handler handed over by the app delegate.
    public var backgroundCompletion: (() -> Void)?
    private var refreshing = false
    private var authRetryAt: Date = .distantPast

    private lazy var session: URLSession = {
        let cfg = URLSessionConfiguration.background(withIdentifier: Self.sessionID)
        cfg.sessionSendsLaunchEvents = true
        cfg.isDiscretionary = false
        // Bulk library copies wait for Wi-Fi: on mobile data (the car) they would eat the plan
        // and compete with the song actually playing.
        cfg.allowsCellularAccess = false
        cfg.allowsExpensiveNetworkAccess = false
        cfg.httpCookieStorage = .shared
        cfg.httpMaximumConnectionsPerHost = 4
        return URLSession(configuration: cfg, delegate: self, delegateQueue: nil)
    }()

    /// Where relayed files wait between download and delivery. Not part of the offline store, so
    /// they never count against the phone's own cache or show up in its library.
    nonisolated static var relayRoot: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("WatchRelay", isDirectory: true)
    }

    public func start(engine: RadioEngine) {
        self.engine = engine
        _ = session // reconnect to downloads left running by a previous launch
        for d in ["audio", "art"] {
            try? FileManager.default.createDirectory(at: Self.relayRoot.appendingPathComponent(d),
                                                     withIntermediateDirectories: true)
        }
        pump()
    }

    // MARK: Library list

    private var libraryURL: URL { store.rootURL.appendingPathComponent(Self.libraryFile) }

    func loadLibrary() -> [RadioWork] {
        guard let data = try? Data(contentsOf: libraryURL) else { return [] }
        return (try? JSONDecoder().decode([RadioWork].self, from: data)) ?? []
    }

    private func refreshLibraryIfStale() async {
        let age = (try? libraryURL.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
            .map { Date().timeIntervalSince($0) } ?? .infinity
        guard age > Self.refreshEvery, !refreshing, let engine, !engine.homeServerURL.isEmpty else { return }
        refreshing = true
        defer { refreshing = false }
        var works: [RadioWork]? = try? await HomeRadioClient.fetchLibrary(baseURL: engine.homeServerURL)
        if works == nil {
            // The server forgets sessions on restart: sign in again (tailnet) and retry once.
            await engine.refreshHomeLibrary(silent: true)
            works = try? await HomeRadioClient.fetchLibrary(baseURL: engine.homeServerURL)
        }
        guard let works, !works.isEmpty, let data = try? JSONEncoder().encode(works) else { return }
        try? data.write(to: libraryURL, options: .atomic)
    }

    // MARK: Pump

    /// Tops up downloads and queues finished files to the watch. Safe to call often.
    public func pump() {
        Task { @MainActor in
            await refreshLibraryIfStale()
            await topUp()
        }
    }

    private func topUp() async {
        let wc = WCSession.default
        guard WCSession.isSupported(), wc.activationState == .activated, wc.isPaired, wc.isWatchAppInstalled else { return }
        let library = loadLibrary()
        guard !library.isEmpty else { return }
        let ctx = wc.receivedApplicationContext
        let held = (ctx["inventory"] as? [String: Int64]) ?? [:]
        let heldStems = Set(held.keys.filter { $0.hasPrefix("audio/") }.map(WatchMirror.stem))
        let watchFree = (ctx["free"] as? Int64) ?? 0

        // Files already on the phone waiting for the watch: make sure each is queued.
        let fm = FileManager.default
        let inFlight = Set(wc.outstandingFileTransfers.compactMap { $0.file.metadata?["path"] as? String })
        // The watch needs the song list to name and play relayed songs.
        if held[Self.libraryFile] == nil, !inFlight.contains(Self.libraryFile) {
            wc.transferFile(libraryURL, metadata: ["path": Self.libraryFile])
        }
        var buffered: Int64 = 0
        var waiting = Set<String>()
        for d in ["audio", "art"] {
            let dir = Self.relayRoot.appendingPathComponent(d)
            for url in (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.fileSizeKey])) ?? [] {
                let rel = "\(d)/\(url.lastPathComponent)"
                let size = Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
                if d == "audio", heldStems.contains(WatchMirror.stem(rel)) {
                    try? fm.removeItem(at: url) // the watch already has it
                    continue
                }
                buffered += size
                waiting.insert(WatchMirror.stem(rel))
                if !inFlight.contains(rel) {
                    wc.transferFile(url, metadata: ["path": rel, "relay": "1"])
                }
            }
        }

        // Room left on the watch once everything already waiting lands there.
        var budget = watchFree - Self.watchReserveBytes - buffered
        let tasks = await session.allTasks
        let downloading = Set(tasks.compactMap { $0.taskDescription.map { WatchMirror.stem($0) } })
        guard watchFree > 0, budget > 0, buffered < Self.phoneBufferBytes else { return }
        var slots = Self.maxDownloads - tasks.filter { $0.state == .running }.count
        // Songs in the phone's own offline store reach the watch through WatchMirror.push.
        let phoneHas = Set(WatchMirror.shared.localFiles().map(\.rel).filter { $0.hasPrefix("audio/") }.map(WatchMirror.stem))

        for work in library where slots > 0 && budget > 0 {
            let key = store.mediaKey(for: work)
            if heldStems.contains(key) || waiting.contains(key) || downloading.contains(key) || phoneHas.contains(key) { continue }
            guard let s = work.streamUrl, let url = URL(string: s) else { continue }
            var req = URLRequest(url: url)
            req.setValue(ManifoldRadioClient.httpUserAgent, forHTTPHeaderField: "User-Agent")
            let task = session.downloadTask(with: req)
            task.taskDescription = "audio/\(key).m4a"
            task.resume()
            if let a = work.artUrl, let artURL = URL(string: a) {
                let artTask = session.downloadTask(with: artURL)
                artTask.taskDescription = "art/\(key).jpg"
                artTask.resume()
            }
            budget -= Int64(work.durationSec ?? 210) * 32_000 // 256 kbps
            slots -= 1
        }
    }

    /// The watch confirmed a relayed file: drop the phone's copy.
    func delivered(_ transfer: WCSessionFileTransfer, error: Error?) {
        guard transfer.file.metadata?["relay"] as? String == "1" else { return }
        if error == nil { try? FileManager.default.removeItem(at: transfer.file.fileURL) }
        pump()
    }
}

extension WatchLibraryRelay: URLSessionDownloadDelegate {
    nonisolated public func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                                       didFinishDownloadingTo location: URL) {
        guard let rel = downloadTask.taskDescription, WatchMirror.isMirrorPath(rel),
              let http = downloadTask.response as? HTTPURLResponse else { return }
        let fm = FileManager.default
        if (200..<300).contains(http.statusCode),
           !(http.value(forHTTPHeaderField: "Content-Type") ?? "").lowercased().hasPrefix("text/") {
            // Move synchronously: the temporary file is deleted when this callback returns.
            let dest = Self.relayRoot.appendingPathComponent(rel)
            try? fm.removeItem(at: dest)
            try? fm.moveItem(at: location, to: dest)
            Task { @MainActor in
                if WCSession.default.activationState == .activated {
                    WCSession.default.transferFile(dest, metadata: ["path": rel, "relay": "1"])
                }
            }
        } else if http.statusCode == 401 {
            Task { @MainActor in
                // Session lost (server restart): sign in again before the next round.
                guard Date() > WatchLibraryRelay.shared.authRetryAt else { return }
                WatchLibraryRelay.shared.authRetryAt = Date().addingTimeInterval(300)
                await WatchLibraryRelay.shared.engine?.refreshHomeLibrary(silent: true)
            }
        }
    }

    nonisolated public func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        Task { @MainActor in WatchLibraryRelay.shared.pump() }
    }

    nonisolated public func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        Task { @MainActor in
            WatchLibraryRelay.shared.backgroundCompletion?()
            WatchLibraryRelay.shared.backgroundCompletion = nil
        }
    }
}
#endif
