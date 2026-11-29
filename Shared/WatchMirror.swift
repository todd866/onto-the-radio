import Foundation
import Observation
#if canImport(WatchConnectivity) && (os(iOS) || os(watchOS))
import WatchConnectivity

/// Keeps the watch's offline store a copy of the iPhone's, so the watch plays without the phone.
///
/// The home server sits on the tailnet, which the watch cannot join, so the phone carries the
/// music across: it queues every file in its `OfflineRadio` folder (catalog, saved stations,
/// audio, art) that the watch does not hold, and sends the full file list so the watch drops
/// what the phone has evicted. The watch reports what it holds through the application
/// context. WatchConnectivity carries on with queued transfers while either app is suspended.
@MainActor
@Observable
public final class WatchMirror: NSObject {
    public static let shared = WatchMirror()

    /// Files the watch holds, by path relative to the store root, with their sizes.
    public private(set) var watchInventory: [String: Int64] = [:]
    public private(set) var status: String = ""

    private var store: OfflineMediaStore { OfflineMediaStore.shared }
    @ObservationIgnored private weak var engine: RadioEngine?

    public func start(engine: RadioEngine) {
        self.engine = engine
        guard WCSession.isSupported() else { return }
        let session = WCSession.default
        session.delegate = self
        session.activate()
    }

    // MARK: Store listing (both sides)

    nonisolated static let jsonFiles = ["catalog.json", "stations.json", "watchlib.json"]

    /// A relative path the mirror may write: one of the JSON files or a flat file in audio/ or art/.
    nonisolated static func isMirrorPath(_ rel: String) -> Bool {
        if jsonFiles.contains(rel) { return true }
        let parts = rel.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2, parts[0] == "audio" || parts[0] == "art" else { return false }
        let name = parts[1]
        guard !name.isEmpty, !name.hasPrefix(".") else { return false }
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_."))
        return name.unicodeScalars.allSatisfy { allowed.contains($0) }
    }

    /// Every mirrored file in the local store, newest first, with size and modification time.
    func localFiles() -> [(rel: String, size: Int64, date: Date)] {
        let fm = FileManager.default
        let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]
        var out: [(String, Int64, Date)] = []
        for name in Self.jsonFiles {
            let url = store.rootURL.appendingPathComponent(name)
            if let v = try? url.resourceValues(forKeys: Set(keys)), v.isRegularFile == true {
                out.append((name, Int64(v.fileSize ?? 0), v.contentModificationDate ?? .distantPast))
            }
        }
        for (dirName, dir) in [("audio", store.audioDir), ("art", store.artDir)] {
            let urls = (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles])) ?? []
            for url in urls {
                guard let v = try? url.resourceValues(forKeys: Set(keys)), v.isRegularFile == true else { continue }
                out.append(("\(dirName)/\(url.lastPathComponent)", Int64(v.fileSize ?? 0), v.contentModificationDate ?? .distantPast))
            }
        }
        return out.sorted { $0.2 > $1.2 }.map { (rel: $0.0, size: $0.1, date: $0.2) }
    }

    func url(for rel: String) -> URL { store.rootURL.appendingPathComponent(rel) }

    /// "audio/ab12.m4a" becomes "ab12": audio and its cover share the media key.
    nonisolated static func stem(_ rel: String) -> String {
        ((rel as NSString).lastPathComponent as NSString).deletingPathExtension
    }

    #if os(iOS)
    // MARK: Phone side

    /// What the watch has confirmed receiving, by relative path, as "size:mtime". Written only
    /// when a transfer finishes, so a file is not queued again while the watch app sleeps.
    private static let deliveredKey = "otr.watchMirror.delivered"
    /// The watch install the ledger belongs to; a reinstalled watch app starts a fresh ledger.
    private static let installKey = "otr.watchMirror.install"

    @ObservationIgnored private var lastManifest: [String]?

    static func signature(size: Int64, date: Date) -> String {
        "\(size):\(Int64(date.timeIntervalSince1970))"
    }

    private var delivered: [String: String] {
        get { UserDefaults.standard.dictionary(forKey: Self.deliveredKey) as? [String: String] ?? [:] }
        set { UserDefaults.standard.set(newValue, forKey: Self.deliveredKey) }
    }

    /// Queues what the watch is missing. Safe to call often: files in flight or already
    /// delivered are skipped.
    public func push() {
        let session = WCSession.default
        guard WCSession.isSupported(), session.activationState == .activated,
              session.isPaired, session.isWatchAppInstalled else { return }
        let ctx = session.receivedApplicationContext
        let held = (ctx["inventory"] as? [String: Int64]) ?? [:]
        if let install = ctx["install"] as? String, install != UserDefaults.standard.string(forKey: Self.installKey) {
            UserDefaults.standard.set(install, forKey: Self.installKey)
            delivered = [:]
        }
        watchInventory = held
        let ledger = delivered
        let inFlight = Set(session.outstandingFileTransfers.compactMap { $0.file.metadata?["path"] as? String })
        let files = localFiles()

        // Catalog and stations first so the watch knows what the audio is, then each track
        // (newest first) followed by its cover, so what arrives is playable with its art.
        let artByStem = Dictionary(files.filter { $0.rel.hasPrefix("art/") }.map { (Self.stem($0.rel), $0) },
                                   uniquingKeysWith: { a, _ in a })
        var ordered = files.filter { Self.jsonFiles.contains($0.rel) }
        var placedArt = Set<String>()
        for a in files where a.rel.hasPrefix("audio/") {
            ordered.append(a)
            if let art = artByStem[Self.stem(a.rel)] { ordered.append(art); placedArt.insert(art.rel) }
        }
        ordered += files.filter { $0.rel.hasPrefix("art/") && !placedArt.contains($0.rel) }
        for f in ordered where !inFlight.contains(f.rel) {
            let sig = Self.signature(size: f.size, date: f.date)
            if ledger[f.rel] == sig { continue }
            if !Self.jsonFiles.contains(f.rel), held[f.rel] == f.size { continue }
            session.transferFile(url(for: f.rel), metadata: ["path": f.rel, "sig": sig])
        }
        // The full list lets the watch drop files this phone has evicted. Latest-only, so a
        // stale list never trails a newer one.
        let manifest = files.map(\.rel).sorted()
        do {
            if manifest != lastManifest {
                try session.updateApplicationContext(["manifest": manifest])
                lastManifest = manifest
            }
        } catch {
            status = "Watch list not sent: \(error.localizedDescription)"
            return
        }
        let pending = session.outstandingFileTransfers.count
        status = pending == 0 ? "Watch up to date" : "Sending \(pending) file(s) to watch"
    }

    fileprivate func noteDelivered(_ transfer: WCSessionFileTransfer, error: Error?) {
        if error == nil, let rel = transfer.file.metadata?["path"] as? String,
           let sig = transfer.file.metadata?["sig"] as? String {
            var ledger = delivered
            ledger[rel] = sig
            delivered = ledger
        }
        let pending = WCSession.default.outstandingFileTransfers.count
        status = pending == 0 ? "Watch up to date" : "Sending \(pending) file(s) to watch"
    }
    #endif

    #if os(watchOS)
    // MARK: Watch side

    public var heldTrackCount: Int { localFiles().filter { $0.rel.hasPrefix("audio/") }.count }
    /// Tracks the phone holds (from its last file list), so the watch can show "12 of 165".
    public private(set) var expectedTrackCount: Int = 0
    @ObservationIgnored private var lastReported: [String: Int64]?

    /// Wakes the phone app (in the background if need be) so it queues what the watch lacks.
    /// Without this the phone only sends music while its own app happens to be open.
    public func requestSync() {
        let session = WCSession.default
        guard session.activationState == .activated, session.isReachable else { return }
        session.sendMessage(["want": "sync"], replyHandler: nil, errorHandler: nil)
    }

    func reportInventory() {
        var inv: [String: Int64] = [:]
        for f in localFiles() { inv[f.rel] = f.size }
        watchInventory = inv
        guard WCSession.default.activationState == .activated, inv != lastReported else { return }
        lastReported = inv
        let key = "otr.watchMirror.install"
        let install = UserDefaults.standard.string(forKey: key) ?? {
            let fresh = UUID().uuidString
            UserDefaults.standard.set(fresh, forKey: key)
            return fresh
        }()
        do {
            try WCSession.default.updateApplicationContext(["inventory": inv, "install": install, "free": Self.freeBytes()])
        } catch {
            status = "Could not report to iPhone: \(error.localizedDescription)"
        }
    }

    /// Moves a received file into the store. Runs inside the delegate callback, before the
    /// system deletes the temporary file.
    nonisolated static func install(_ file: WCSessionFile, root: URL) -> Bool {
        guard let rel = file.metadata?["path"] as? String, isMirrorPath(rel) else { return false }
        let fm = FileManager.default
        let dest = root.appendingPathComponent(rel)
        try? fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
        if rel.hasPrefix("audio/") {
            // One file per track: a re-encode with a new extension replaces the old one.
            let stem = dest.deletingPathExtension().lastPathComponent
            let dir = dest.deletingLastPathComponent()
            for other in (try? fm.contentsOfDirectory(atPath: dir.path)) ?? []
            where (other as NSString).deletingPathExtension == stem && other != dest.lastPathComponent {
                try? fm.removeItem(at: dir.appendingPathComponent(other))
            }
        }
        _ = try? fm.removeItem(at: dest)
        do {
            try fm.moveItem(at: file.fileURL, to: dest)
            if file.metadata?["relay"] as? String == "1" {
                // Relayed library songs are not on the phone's file list; never prune them.
                let key = "otr.watchMirror.relayed"
                var kept = Set(UserDefaults.standard.stringArray(forKey: key) ?? [])
                kept.insert(stem(rel))
                UserDefaults.standard.set(Array(kept), forKey: key)
            }
            var vals = URLResourceValues()
            vals.isExcludedFromBackup = true
            var mutable = dest
            try? mutable.setResourceValues(vals)
            return true
        } catch {
            return false
        }
    }

    /// Space the watch can still give to music.
    nonisolated static func freeBytes() -> Int64 {
        let attrs = try? FileManager.default.attributesOfFileSystem(forPath: NSHomeDirectory())
        return (attrs?[.systemFreeSize] as? NSNumber)?.int64Value ?? 0
    }

    /// Songs the phone relays from the whole home library (watchlib.json), by media key.
    func libraryStems() -> Set<String> {
        guard let data = try? Data(contentsOf: url(for: "watchlib.json")),
              let works = try? JSONDecoder().decode([RadioWork].self, from: data) else { return [] }
        return Set(works.map { store.mediaKey(for: $0) })
    }

    func applyManifest(_ manifest: [String]) {
        let lib = libraryStems()
        let phoneSongs = Set(manifest.filter { $0.hasPrefix("audio/") }.map(Self.stem))
        expectedTrackCount = phoneSongs.union(lib).count
        UserDefaults.standard.set(expectedTrackCount, forKey: "otr.watchMirror.expected")
        // Keep what the phone lists and every relayed library song; drop the rest.
        let keep = Set(manifest)
        let relayed = Set(UserDefaults.standard.stringArray(forKey: "otr.watchMirror.relayed") ?? [])
        for f in localFiles() where !keep.contains(f.rel) && !Self.jsonFiles.contains(f.rel)
            && !lib.contains(Self.stem(f.rel)) && !relayed.contains(Self.stem(f.rel)) {
            try? FileManager.default.removeItem(at: url(for: f.rel))
        }
    }

    @ObservationIgnored private var reloadScheduled = false

    /// Coalesces a burst of received files into one engine reload and one inventory report.
    func scheduleReload() {
        guard !reloadScheduled else { return }
        reloadScheduled = true
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.5))
            reloadScheduled = false
            engine?.reloadOfflineStore()
            let n = heldTrackCount
            if expectedTrackCount == 0 { expectedTrackCount = UserDefaults.standard.integer(forKey: "otr.watchMirror.expected") }
            status = n == 0 ? "No music on watch yet" : "\(n) tracks on watch"
            reportInventory()
        }
    }
    #endif
}

extension WatchMirror: WCSessionDelegate {
    nonisolated public func session(_ session: WCSession, activationDidCompleteWith state: WCSessionActivationState, error: Error?) {
        Task { @MainActor in
            #if os(iOS)
            self.push()
            #else
            self.scheduleReload()
            self.requestSync()
            #endif
        }
    }

    #if os(iOS)
    nonisolated public func sessionDidBecomeInactive(_ session: WCSession) {}
    nonisolated public func sessionDidDeactivate(_ session: WCSession) { session.activate() }
    nonisolated public func sessionWatchStateDidChange(_ session: WCSession) {
        Task { @MainActor in self.push() }
    }
    nonisolated public func session(_ session: WCSession, didReceiveApplicationContext ctx: [String: Any]) {
        Task { @MainActor in self.push() }
    }
    nonisolated public func session(_ session: WCSession, didFinish fileTransfer: WCSessionFileTransfer, error: Error?) {
        Task { @MainActor in
            self.noteDelivered(fileTransfer, error: error)
            WatchLibraryRelay.shared.delivered(fileTransfer, error: error)
        }
    }
    /// The watch asking for music wakes this app in the background; queue what it lacks.
    nonisolated public func session(_ session: WCSession, didReceiveMessage message: [String: Any]) {
        Task { @MainActor in
            self.push()
            WatchLibraryRelay.shared.pump()
        }
    }
    #endif

    #if os(watchOS)
    nonisolated public func sessionReachabilityDidChange(_ session: WCSession) {
        Task { @MainActor in self.requestSync() }
    }
    nonisolated public func session(_ session: WCSession, didReceive file: WCSessionFile) {
        let root = OfflineMediaStore.shared.rootURL
        _ = Self.install(file, root: root)
        Task { @MainActor in self.scheduleReload() }
    }
    nonisolated public func session(_ session: WCSession, didReceiveApplicationContext ctx: [String: Any]) {
        guard let manifest = ctx["manifest"] as? [String] else { return }
        Task { @MainActor in
            self.applyManifest(manifest)
            self.scheduleReload()
        }
    }
    #endif
}
#endif
