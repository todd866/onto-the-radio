import AVFoundation
import Foundation
import MediaPlayer
import Network
import Observation
#if os(macOS)
import AppKit
#else
import UIKit
#endif

public enum RadioRootTab: String, CaseIterable, Identifiable {
    case home = "Home"
    case map = "Map"
    case library = "Library"

    public var id: String { rawValue }
}

public enum NowPlayingStageMode: String, CaseIterable, Identifiable {
    case song = "Song"
    case map = "Map"

    public var id: String { rawValue }
}

public enum NowPlayingTab: String, CaseIterable, Identifiable {
    case upNext = "Up next"
    case why = "Why this"
    case map = "Map"
    case trust = "Trust"

    public var id: String { rawValue }
}

public extension Notification.Name {
    static let otrQuickAction = Notification.Name("com.iantodd.ontotheradio.quickAction")
}

@MainActor
public enum RadioQuickActionRouter {
    private static var pendingType: String?

    public static func dispatch(_ type: String) {
        pendingType = type
        NotificationCenter.default.post(name: .otrQuickAction, object: type)
    }

    public static func consumePending() -> String? {
        let current = pendingType
        pendingType = nil
        return current
    }
}

public enum LocalPlaybackRequest {
    case track(RadioWork)
    case offlineTrack(RadioWork)
    case station(SavedRadioStation)

    public var title: String {
        switch self {
        case .track(let work), .offlineTrack(let work): return work.title
        case .station(let station): return station.lens.name
        }
    }
}

@MainActor
@Observable
public final class RadioEngine {
    public static let shared = RadioEngine()

    public struct DrivePlaybackResult: Sendable {
        public let stationName: String
        public let trackTitle: String
        public let trackArtist: String
        public let started: Bool
    }

    public var hubURL: String
    public var homeServerURL: String
    public var contributorIssuer: String

    public var works: [RadioWork] = ManifoldRadioClient.bundledWorks
    public var homeWorks: [RadioWork] = []
    public var localWorks: [RadioWork] = []
    /// The whole home library the phone relays to the watch (watchlib.json); empty elsewhere.
    public var libraryWorks: [RadioWork] = []
    /// Name shown instead of the station while a generated mix plays (e.g. "Workout mix").
    public var mixName: String?
    public var lenses: [RadioLens] = ManifoldRadioClient.bundledLenses
    public var homeStations: [RadioLens] = []
    public var contributors: [ContributorReputation] = []

    public var selectedLensID: String = "lens:radio:late-wire"
    public var moodPreset: RadioMoodPreset = .all
    public var maxEnergy: Double = 1.0
    public var maxHeaviness: Double = 1.0
    public var searchQuery: String = ""
    public var activeTab: RadioRootTab = .home
    public var showSearch: Bool = false

    public var likedIDs: Set<String> = []
    public var dislikedIDs: Set<String> = []
    public var queuedNextIDs: [String] = []
    public var mapTarget: (x: Double, y: Double)? = nil
    public var mapTargetLabel: String? = nil

    public var currentWork: RadioWork?
    public var isPlaying: Bool = false
    public var elapsedSec: Double = 0
    public var durationSec: Double = 0
    public var showSettings: Bool = false
    public var showImporter: Bool = false
    public var showNowPlaying: Bool = false
    public var showNowPlayingDrawer: Bool = false
    public var nowPlayingStage: NowPlayingStageMode = .song
    public var nowPlayingTab: NowPlayingTab = .upNext
    public var homeServerConnected: Bool = false
    public var homeServerStatus: String = "Local + Manifold CC0"
    public var glancebarAvailable: Bool = false
    public var controlGlancebar: Bool = false {
        didSet {
            if controlGlancebar && !oldValue {
                pauseLocalPlaybackForGlancebar()
            }
        }
    }
    public var glancebarNow: GlancebarNowState? = nil
    public var playbackNotice: String? = nil
    public var aiFittedTitles: [String: String] = [:]
    public var appleMusicCache: [String: AppleMusicLookupResult] = [:]
    public var isOffline: Bool = false
    private var isExpensiveNetwork: Bool = false
    public var offlineTrackCount: Int = 0
    public var offlineBytes: Int64 = 0
    public var offlineSyncProgress: Double? = nil
    public var offlineSyncStatus: String = ""

    public let cloudPass = CloudPassStore()
    public let offlineStore: OfflineMediaStore

    public private(set) var savedStations: [SavedRadioStation] = []
    public private(set) var savedStationID: String? {
        didSet { defaults.set(savedStationID, forKey: "otr.playingSavedStation") }
    }
    public private(set) var savingStationID: String?
    public var pendingLocalPlayback: LocalPlaybackRequest?
    private var cacheGeneration = 0
    private var selectionGeneration = 0
    private var playingOfflineLibrary = false
    private var stationOrder: [RadioWork] = []

    public var availableSavedStations: [SavedRadioStation] {
        #if os(watchOS)
        // The watch's stations are a copy of the phone's, saved against a server the watch
        // cannot reach itself; every one it holds is its own to play.
        return savedStations
        #else
        let server = RadioKeychain.normalizedServer(homeServerURL)
        let home = savedStations.filter { $0.server == server }
        let homeIDs = Set(home.map(\.id))
        return home + savedStations.filter { $0.server == nil && !homeIDs.contains($0.id) }
        #endif
    }

    private var playingSavedStation: SavedRadioStation? {
        availableSavedStations.first { $0.id == savedStationID }
    }

    private static let homeServerDisconnectedKey = "otr.homeServerDisconnected"

    /// Validates a build-time default home server URL injected via Info.plist (`OntoDefaultHomeServer`).
    nonisolated public static func resolveDefaultHomeServer(_ raw: String?) -> String {
        let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !trimmed.isEmpty,
              !trimmed.contains("$("),
              let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host,
              !host.isEmpty else {
            return ""
        }
        return RadioKeychain.normalizedServer(trimmed)
    }

    nonisolated public static var defaultHomeServerURL: String {
        resolveDefaultHomeServer(Bundle.main.object(forInfoDictionaryKey: "OntoDefaultHomeServer") as? String)
    }

    private let defaults: UserDefaults
    private let homeSession: URLSession
    private var fullHomeCatalog: [RadioWork] = []
    let player = AVPlayer()
    @ObservationIgnored private var timeObserver: Any?
    @ObservationIgnored private var endObserver: NSObjectProtocol?
    @ObservationIgnored private var failureObserver: NSObjectProtocol?
    @ObservationIgnored private var itemStatusObs: NSKeyValueObservation?
    @ObservationIgnored private var glancebarPollTask: Task<Void, Never>?
    @ObservationIgnored private var consecutiveFailures: Int = 0
    @ObservationIgnored private var inFlightFitKeys: Set<String> = []
    @ObservationIgnored private var cacheTasks: [String: Task<Bool, Never>] = [:]
    @ObservationIgnored private var nowPlayingArt: (id: String, art: MPMediaItemArtwork)?
    @ObservationIgnored private var artFetchID: String?
    @ObservationIgnored private var stationSummaries: [String: (count: Int, bytes: Int64)] = [:]
    @ObservationIgnored private var networkMonitor: NWPathMonitor?
    private let silentQA: Bool

    public init(
        defaults: UserDefaults = .standard,
        homeSession: URLSession = .shared,
        offlineStore: OfflineMediaStore = .shared
    ) {
        self.defaults = defaults
        self.homeSession = homeSession
        self.offlineStore = offlineStore
        let savedHub = defaults.string(forKey: "otr.hubURL")?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        self.hubURL = savedHub.isEmpty ? ManifoldRadioClient.defaultHub : savedHub
        let savedHome = (defaults.string(forKey: "otr.homeServerURL") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !savedHome.isEmpty {
            self.homeServerURL = savedHome
        } else if defaults.bool(forKey: Self.homeServerDisconnectedKey) {
            self.homeServerURL = ""
        } else {
            self.homeServerURL = Self.defaultHomeServerURL
        }
        self.contributorIssuer = defaults.string(forKey: "otr.contributorIssuer") ?? ""
        self.silentQA = ProcessInfo.processInfo.arguments.contains("-onto.silentQA")
            || ProcessInfo.processInfo.environment["MUSIC_SILENT_QA"] == "1"

        if silentQA {
            player.isMuted = true
            player.volume = 0
        }

        if let savedLocal = defaults.data(forKey: "otr.localWorks"),
           let decoded = try? JSONDecoder().decode([RadioWork].self, from: savedLocal) {
            self.localWorks = decoded
        }
        if let savedLikes = defaults.stringArray(forKey: "otr.likedIDs") {
            self.likedIDs = Set(savedLikes)
        }
        if let savedDislikes = defaults.stringArray(forKey: "otr.dislikedIDs") {
            self.dislikedIDs = Set(savedDislikes)
        }
        if let savedFits = defaults.dictionary(forKey: "otr.aiFittedTitles") as? [String: String] {
            self.aiFittedTitles = savedFits
        }
        if let savedAM = defaults.data(forKey: "otr.appleMusicCache"),
           let decodedAM = try? JSONDecoder().decode([String: AppleMusicLookupResult].self, from: savedAM) {
            self.appleMusicCache = decodedAM
        }
        if let snap = offlineStore.loadCatalog() {
            if !snap.works.isEmpty { self.works = snap.works }
            if !snap.lenses.isEmpty { self.lenses = snap.lenses }
            self.fullHomeCatalog = snap.homeWorks
            self.homeWorks = snap.homeWorks
            self.homeStations = snap.homeStations
            self.contributors = snap.contributors
            if !snap.homeWorks.isEmpty {
                self.homeServerStatus = "Offline ready · \(snap.homeWorks.count) catalog"
            }
        }
        savedStations = offlineStore.loadStations()
        if let id = defaults.string(forKey: "otr.playingSavedStation"),
           availableSavedStations.contains(where: { $0.id == id }) {
            savedStationID = id
            selectedLensID = id
        }
        refreshOfflineStats()

        self.currentWork = playableQueue.first?.work ?? (savedStationID == nil ? works.first : nil)
        if let dur = currentWork?.durationSec {
            self.durationSec = Double(dur)
        }
        installObservers()
        if !silentQA {
            setupRemoteCommands()
            startNetworkMonitor()
        }
    }

    public var allLenses: [RadioLens] {
        let live = homeStations + lenses
        let ids = Set(live.map(\.id))
        return live + availableSavedStations.map(\.lens).filter { !ids.contains($0.id) }
    }

    public var activeLens: RadioLens? {
        allLenses.first(where: { $0.id == selectedLensID }) ?? allLenses.first
    }

    public var allWorks: [RadioWork] {
        var seen = Set<String>()
        var combined: [RadioWork] = []
        for w in localWorks + homeWorks + works + availableSavedStations.flatMap(\.tracks) + libraryWorks {
            if seen.insert(w.workId).inserted {
                var resolved = w
                if let am = appleMusicCache[w.workId] {
                    if (resolved.artUrl ?? "").isEmpty { resolved.artUrl = am.artUrl }
                    if (resolved.previewUrl ?? "").isEmpty { resolved.previewUrl = am.previewUrl }
                    if (resolved.appleMusicUrl ?? "").isEmpty { resolved.appleMusicUrl = am.appleMusicUrl }
                }
                combined.append(resolved)
            }
        }
        return combined
    }

    public var jazzPicks: [RadioWork] {
        let items = allWorks.filter { w in
            if w.category == "jazz" { return true }
            let k = w.kind.lowercased()
            return k.contains("jazz") || k.contains("post-bop")
        }
        return items.sorted { a, b in
            if a.isPlayable != b.isPlayable { return a.isPlayable && !b.isPlayable }
            let am = a.creator.lowercased().contains("miles davis")
            let bm = b.creator.lowercased().contains("miles davis")
            if am != bm { return am && !bm }
            let af = !(a.streamUrl ?? "").isEmpty
            let bf = !(b.streamUrl ?? "").isEmpty
            if af != bf { return af && !bf }
            return a.title < b.title
        }
    }

    public var classicalPicks: [RadioWork] {
        let items = allWorks.filter { w in
            if w.category == "classical" { return true }
            let k = w.kind.lowercased()
            return k.contains("classical") || k.contains("chamber") || k.contains("minimalism") || k.contains("impressionist")
        }
        return items.sorted { a, b in
            if a.isPlayable != b.isPlayable { return a.isPlayable && !b.isPlayable }
            let ah = (a.heaviness ?? 0) + (a.energy ?? 0)
            let bh = (b.heaviness ?? 0) + (b.energy ?? 0)
            if abs(ah - bh) > 0.05 { return ah > bh }
            return a.title < b.title
        }
    }

    public func isOfflinePlayable(_ work: RadioWork) -> Bool {
        if work.localBookmark != nil {
            guard let url = resolvePlaybackURL(for: work) else { return false }
            defer { url.stopAccessingSecurityScopedResource() }
            return FileManager.default.isReadableFile(atPath: url.path)
        }
        return offlineStore.isAudioCached(work)
    }

    public var offlineWorks: [RadioWork] {
        // File writes become visible to views when the store's byte/count snapshot updates.
        _ = offlineTrackCount
        _ = offlineBytes
        var seen = Set<String>()
        var result: [RadioWork] = []
        for w in localWorks + homeWorks + works + availableSavedStations.flatMap(\.tracks) + libraryWorks where seen.insert(w.workId).inserted {
            if isOfflinePlayable(w) {
                result.append(w)
            }
        }
        return result
    }

    public var homeQuickPicks: [RadioWork] {
        if playingSavedStation != nil || playingOfflineLibrary {
            return playableQueue.prefix(4).map(\.work)
        }
        if isOffline { return Array(offlineWorks.prefix(4)) }
        let priority = localWorks + homeWorks
        var picks: [RadioWork] = []
        var seen = Set<String>()
        for w in priority where w.isPlayable && seen.insert(w.workId).inserted {
            picks.append(w)
            if picks.count >= 4 { return picks }
        }
        let gatewayOrder = [
            "mbid:95142316-7154-4f25-bd45-224352617045", // Miles Davis - So What
            "mbid:92c48433-431b-52c5-ba0a-02cb4086a048", // Holst - Mars
            "mbid:e941c1ff-3620-50f4-8590-9df10c78eceb", // BADBADNOTGOOD - Time Moves Slow
            "mbid:20462048-c5fa-5ab4-8c39-08baa105ed0a", // Prokofiev - Dance of the Knights
        ]
        let byId = Dictionary(uniqueKeysWithValues: allWorks.map { ($0.workId, $0) })
        for gid in gatewayOrder {
            if let w = byId[gid], w.isPlayable, seen.insert(w.workId).inserted {
                picks.append(w)
                if picks.count >= 4 { return picks }
            }
        }
        for entry in playableQueue where seen.insert(entry.work.workId).inserted {
            picks.append(entry.work)
            if picks.count >= 4 { break }
        }
        return picks
    }

    public func fittedTitle(for work: RadioWork, maxChars: Int = 24) -> String {
        if let curated = work.shortTitle, !curated.isEmpty, curated.count <= maxChars,
           !curated.contains("...") && !curated.contains("…") {
            return curated
        }
        let cacheKey = "\(work.workId):\(maxChars)"
        if let cached = aiFittedTitles[cacheKey], cached.count <= maxChars,
           !cached.contains("...") && !cached.contains("…") {
            return cached
        }
        let cleanRaw = work.title.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleanRaw.count <= maxChars && !cleanRaw.contains("...") && !cleanRaw.contains("…") {
            return cleanRaw
        }
        if !silentQA {
            requestAIFit(for: work, maxChars: maxChars, cacheKey: cacheKey)
        }
        return AITitleFitter.heuristicFit(cleanRaw, maxChars: maxChars)
    }

    private func requestAIFit(for work: RadioWork, maxChars: Int, cacheKey: String) {
        guard inFlightFitKeys.insert(cacheKey).inserted else { return }
        let raw = work.title
        Task {
            let rewritten = await AITitleFitter.aiRewriteIfAvailable(raw, maxChars: maxChars)
            await MainActor.run {
                self.inFlightFitKeys.remove(cacheKey)
                guard let rewritten, !rewritten.isEmpty, rewritten.count <= maxChars else { return }
                self.aiFittedTitles[cacheKey] = rewritten
                self.defaults.set(self.aiFittedTitles, forKey: "otr.aiFittedTitles")
            }
        }
    }

    public var rankedQueue: [RankedRadioTrack] {
        rank(allWorks, with: activeLens)
    }

    private func rank(_ tracks: [RadioWork], with lens: RadioLens?) -> [RankedRadioTrack] {
        RadioMath.rankTracks(
            tracks: tracks,
            lens: lens,
            maxEnergy: maxEnergy,
            maxHeaviness: maxHeaviness,
            likedIDs: likedIDs,
            dislikedIDs: dislikedIDs,
            mapTarget: mapTarget,
            preferHighEnergy: moodPreset.prefersHigherEnergy
        )
    }

    public var catalogPlayable: [RankedRadioTrack] {
        let ranked = isOffline ? rank(offlineWorks, with: activeLens) : rankedQueue
        #if os(watchOS)
        // The watch plays only the owner's music it holds (copied from the phone), never the
        // bundled sample catalogue: home tracks stream from the tailnet, which it cannot reach.
        return ranked.filter { isOfflinePlayable($0.work) }
        #else
        return ranked.filter { $0.work.isPlayable }
        #endif
    }

    public var playableQueue: [RankedRadioTrack] {
        if playingOfflineLibrary {
            return offlineWorks.map { RankedRadioTrack(work: $0, score: 1) }
        }
        if let saved = playingSavedStation ?? (isOffline ? availableSavedStations.first(where: { $0.id == selectedLensID }) : nil) {
            return saved.tracks.filter(isOfflinePlayable).map { RankedRadioTrack(work: $0, score: 1) }
        }
        let base = stationOrder.isEmpty
            ? catalogPlayable
            : stationOrder.filter { !isOffline || isOfflinePlayable($0) }.map { RankedRadioTrack(work: $0, score: 1) }
        if queuedNextIDs.isEmpty { return base }
        let byId = Dictionary(uniqueKeysWithValues: base.map { ($0.work.workId, $0) })
        var pinned: [RankedRadioTrack] = []
        var pinnedSet = Set<String>()
        for id in queuedNextIDs {
            if let hit = byId[id], pinnedSet.insert(id).inserted {
                pinned.append(hit)
            }
        }
        let rest = base.filter { !pinnedSet.contains($0.work.workId) }
        return pinned + rest
    }

    public var discoveryWorks: [RankedRadioTrack] {
        rankedQueue.filter { !$0.work.isPlayable }
    }

    public var filteredPlayable: [RankedRadioTrack] {
        let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let catalog = catalogPlayable
        guard !q.isEmpty else { return catalog }
        return catalog.filter { matchesSearch($0.work, query: q) }
    }

    public var filteredDiscovery: [RankedRadioTrack] {
        let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return discoveryWorks }
        return discoveryWorks.filter { matchesSearch($0.work, query: q) }
    }

    public func nearestWorks(to work: RadioWork, limit: Int = 5) -> [RankedRadioTrack] {
        let byId = Dictionary(uniqueKeysWithValues: allWorks.map { ($0.workId, $0) })
        if let nbs = work.neighbours, !nbs.isEmpty {
            let mapped = nbs.compactMap { n -> RankedRadioTrack? in
                guard let w = byId[n.workId] else { return nil }
                return RankedRadioTrack(work: w, score: n.sim)
            }
            if !mapped.isEmpty {
                return Array(mapped.prefix(limit))
            }
        }
        guard let v = work.vec32, !v.isEmpty else {
            return Array(rankedQueue.filter { $0.work.workId != work.workId }.prefix(limit))
        }
        return Array(
            allWorks
                .filter { $0.workId != work.workId }
                .compactMap { cand -> RankedRadioTrack? in
                    guard let cv = cand.vec32, !cv.isEmpty else { return nil }
                    return RankedRadioTrack(work: cand, score: max(0, RadioMath.cosine(v, cv)))
                }
                .sorted { $0.score > $1.score }
                .prefix(limit)
        )
    }

    public func syncFromManifold() async {
        guard !isOffline else { return }
        do {
            let snap = try await ManifoldRadioClient.fetchSnapshot(hubBase: hubURL)
            if !snap.works.isEmpty {
                works = snap.works
                if let cur = currentWork,
                   cur.localBookmark == nil,
                   let fresh = snap.works.first(where: { $0.workId == cur.workId }) {
                    currentWork = fresh
                }
            }
            if !snap.lenses.isEmpty {
                lenses = snap.lenses
                if !allLenses.contains(where: { $0.id == selectedLensID }), let first = allLenses.first {
                    selectedLensID = first.id
                }
            }
            contributors = snap.contributors
            persistOfflineCatalog()
            if savedStationID == nil && (currentWork == nil || currentWork?.isPlayable == false) {
                currentWork = playableQueue.first?.work ?? rankedQueue.first?.work
            }
        } catch {
            // Bundled verified CC0 works & lenses stay active offline
        }
        if !homeServerURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !homeServerConnected {
            if let pw = RadioKeychain.loadPassword(server: homeServerURL) {
                await connectHomeServer(password: pw, silent: true)
            } else {
                await refreshHomeLibrary(silent: true)
            }
        }
        await cloudPass.refresh()
        if !silentQA {
            hydrateAppleMusicIfNeeded()
        }
    }

    private func hydrateAppleMusicIfNeeded() {
        let missing = allWorks.filter { w in
            w.localBookmark == nil
                && !w.workId.hasPrefix("home:")
                && (w.artUrl ?? "").isEmpty
        }.prefix(8)
        guard !missing.isEmpty else { return }
        let snapshot = Array(missing)
        Task {
            var changed = false
            for w in snapshot {
                if let res = await AppleMusicCatalog.lookup(title: w.shortTitle ?? w.title, creator: w.creator) {
                    await MainActor.run {
                        self.appleMusicCache[w.workId] = res
                    }
                    changed = true
                }
            }
            if changed {
                await MainActor.run {
                    if let encoded = try? JSONEncoder().encode(self.appleMusicCache) {
                        self.defaults.set(encoded, forKey: "otr.appleMusicCache")
                    }
                }
            }
        }
    }

    public func connectHomeServer(password: String, silent: Bool = false) async {
        let server = RadioKeychain.normalizedServer(homeServerURL)
        guard !server.isEmpty else {
            homeServerStatus = "Enter server URL"
            return
        }
        defaults.set(false, forKey: Self.homeServerDisconnectedKey)
        homeServerURL = server
        saveSettings()
        do {
            if !password.isEmpty {
                _ = try await HomeRadioClient.signIn(baseURL: server, password: password, session: homeSession)
                RadioKeychain.savePassword(password, server: server)
            }
            try await loadHomeData(server: server)
        } catch {
            guard server == RadioKeychain.normalizedServer(homeServerURL) else { return }
            homeServerConnected = false
            resetGlancebarState()
            if !silent {
                homeServerStatus = error.localizedDescription
            }
        }
    }

    public func refreshHomeLibrary(silent: Bool = false) async {
        let server = RadioKeychain.normalizedServer(homeServerURL)
        guard !server.isEmpty else { return }
        do {
            try await loadHomeData(server: server)
        } catch {
            guard server == RadioKeychain.normalizedServer(homeServerURL) else { return }
            homeServerConnected = false
            resetGlancebarState()
            if !silent {
                homeServerStatus = error.localizedDescription
            }
        }
    }

    private func mergeHomeWorks(primary: [RadioWork], secondary: [RadioWork]) -> [RadioWork] {
        var seen = Set<String>()
        var combined: [RadioWork] = []
        for work in primary + secondary where seen.insert(work.workId).inserted {
            combined.append(work)
        }
        return combined
    }

    private func loadHomeData(server: String) async throws {
        let home = try await HomeRadioClient.fetchHome(baseURL: server, session: homeSession)
        let hydrated = (try? await HomeRadioClient.fetchStationQueue(
            baseURL: server,
            mood: "all",
            count: 200,
            session: homeSession
        )) ?? []
        guard server == RadioKeychain.normalizedServer(homeServerURL) else { return }
        let catalog = mergeHomeWorks(primary: hydrated, secondary: home.tracks)
        fullHomeCatalog = catalog
        homeWorks = catalog
        homeStations = home.stations
        homeServerConnected = true
        defaults.set(false, forKey: Self.homeServerDisconnectedKey)
        homeServerStatus = "Connected · \(catalog.count) tracks"
        if savedStationID == nil, selectedLensID == "lens:radio:late-wire", let firstStation = homeStations.first {
            selectedLensID = firstStation.id
        }
        if savedStationID == nil, !isPlaying, let firstHome = homeWorks.first {
            let curID = currentWork?.workId ?? ""
            if currentWork == nil || (!curID.hasPrefix("home:") && !curID.hasPrefix("local:")) {
                currentWork = firstHome
                durationSec = Double(firstHome.durationSec ?? 210)
            }
        } else if currentWork == nil, let first = playableQueue.first?.work {
            currentWork = first
        }
        persistOfflineCatalog()
        refreshOfflineStats()
        if !silentQA && !isOffline && !isExpensiveNetwork && offlineTrackCount < 30 && offlineSyncProgress == nil {
            Task { @MainActor [weak self] in
                await self?.syncOfflinePack(limit: 40)
            }
        }
        if let now = try? await HomeRadioClient.fetchGlancebarNow(baseURL: server, session: homeSession), server == RadioKeychain.normalizedServer(homeServerURL) {
            glancebarAvailable = true
            glancebarNow = now
            startGlancebarPoll()
        } else {
            resetGlancebarState()
        }
    }

    public func disconnectHomeServer() {
        selectionGeneration += 1
        cancelCacheTasks()
        savingStationID = nil
        offlineSyncProgress = nil
        savedStationID = nil
        stationOrder = []
        resetGlancebarState()
        controlGlancebar = false
        pendingLocalPlayback = nil
        let server = RadioKeychain.normalizedServer(homeServerURL)
        if !server.isEmpty {
            RadioKeychain.deletePassword(server: server)
        }
        defaults.set(true, forKey: Self.homeServerDisconnectedKey)
        homeServerURL = ""
        saveSettings()
        fullHomeCatalog = []
        homeWorks = []
        homeStations = []
        homeServerConnected = false
        homeServerStatus = "Local + Manifold CC0"
        persistOfflineCatalog()
        if selectedLensID.hasPrefix("home-station:"), let first = lenses.first {
            selectedLensID = first.id
        }
    }

    public var isControllingGlancebar: Bool {
        controlGlancebar
    }

    public var glancebarRawTitle: String {
        let t = glancebarNow?.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return t.isEmpty ? "Glancebar idle" : t
    }

    public var glancebarRawSubtitle: String {
        let a = glancebarNow?.artist?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !a.isEmpty { return a }
        let h = glancebarNow?.host?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return h.isEmpty ? "Mac" : h
    }

    public var glancebarIsPlaying: Bool {
        glancebarNow?.state == "playing"
    }

    public var glancebarIsLiked: Bool {
        glancebarNow?.liked == true
    }

    public var glancebarArtSeed: String {
        "glancebar:\(glancebarRawTitle):\(glancebarRawSubtitle)"
    }

    public func toggleGlancebarControl() {
        controlGlancebar.toggle()
        if controlGlancebar {
            pauseLocalPlaybackForGlancebar()
            Task { await self.refreshGlancebarNow() }
        }
    }

    public func refreshGlancebarNow() async {
        guard !isOffline else { return }
        let server = RadioKeychain.normalizedServer(homeServerURL)
        guard !server.isEmpty else { return }
        if let now = try? await HomeRadioClient.fetchGlancebarNow(baseURL: server, session: homeSession), server == RadioKeychain.normalizedServer(homeServerURL) {
            glancebarAvailable = true
            glancebarNow = now
        }
    }

    public func sendGlancebarCommand(_ cmd: String) async {
        let server = RadioKeychain.normalizedServer(homeServerURL)
        guard !server.isEmpty else { return }
        do {
            let now = try await HomeRadioClient.sendGlancebarCommand(baseURL: server, cmd: cmd, session: homeSession)
            guard server == RadioKeychain.normalizedServer(homeServerURL) else { return }
            if let now {
                glancebarAvailable = true
                glancebarNow = now
            } else {
                await refreshGlancebarNow()
            }
        } catch {
            setNotice("Mac remote failed: \(error.localizedDescription)")
        }
    }

    public func toggleGlancebarLike() {
        Task { await self.sendGlancebarCommand("like") }
    }

    public func dislikeGlancebarTrack() {
        Task { await self.sendGlancebarCommand("dislike") }
    }

    private func pauseLocalPlaybackForGlancebar() {
        player.pause()
        isPlaying = false
        updateNowPlayingInfo()
    }

    private func resetGlancebarState() {
        glancebarPollTask?.cancel()
        glancebarPollTask = nil
        glancebarAvailable = false
        glancebarNow = nil
    }

    private func startGlancebarPoll() {
        glancebarPollTask?.cancel()
        guard !silentQA, homeServerConnected else { return }
        glancebarPollTask = Task { @MainActor [weak self] in
            while let self, !Task.isCancelled, self.homeServerConnected, !self.silentQA {
                try? await Task.sleep(for: .seconds(4))
                guard !Task.isCancelled, self.homeServerConnected, !self.silentQA else { break }
                await self.refreshGlancebarNow()
            }
        }
    }

    public func selectLens(_ lens: RadioLens) {
        if isOffline && !controlGlancebar {
            if let station = availableSavedStations.first(where: { $0.id == lens.id }) {
                playSavedStation(station)
            } else {
                setNotice("This station hasn’t been saved")
            }
            return
        }
        mixName = nil
        selectionGeneration += 1
        let selection = selectionGeneration
        selectedLensID = lens.id
        playingOfflineLibrary = false
        savedStationID = nil
        stationOrder = []
        mapTarget = nil
        mapTargetLabel = nil
        if controlGlancebar {
            if lens.id.hasPrefix("home-station:") {
                let stationKey = String(lens.id.dropFirst("home-station:".count))
                Task { await self.sendGlancebarCommand("mood:\(stationKey)") }
            }
            return
        }
        guard lens.id.hasPrefix("home-station:") else {
            if let top = playableQueue.first?.work { play(top, autoStart: isPlaying) }
            return
        }
        let server = homeServerURL
        Task {
            let picks = try? await fetchStationTracks(lens, server: server, vary: true)
            guard selectionGeneration == selection, server == homeServerURL, !controlGlancebar else { return }
            if let picks, let first = picks.first {
                stationOrder = picks
                homeWorks = mergeHomeWorks(primary: picks, secondary: fullHomeCatalog)
                play(first)
            } else if let station = availableSavedStations.first(where: { $0.id == lens.id }) {
                playSavedStation(station)
            } else {
                setNotice("Station unavailable")
            }
        }
    }

    private func fetchStationTracks(_ lens: RadioLens, server: String, vary: Bool = false) async throws -> [RadioWork] {
        if lens.id.hasPrefix("home-station:") {
            let key = String(lens.id.dropFirst("home-station:".count))
            let tracks = try await HomeRadioClient.fetchStationQueue(baseURL: server, mood: "station:\(key)", count: 40,
                                                                     vary: vary, session: homeSession)
            return mergeHomeWorks(primary: tracks, secondary: [])
        }
        let ordered = rank(allWorks, with: lens)
        return Array(ordered.map(\.work).filter { $0.localBookmark != nil || !($0.streamUrl ?? "").isEmpty }.prefix(40))
    }

    public func playSavedStation(_ station: SavedRadioStation, startAt: RadioWork? = nil) {
        let start = startAt.flatMap { s in station.tracks.first(where: { $0.workId == s.workId && isOfflinePlayable($0) }) }
        guard let first = start ?? station.tracks.first(where: isOfflinePlayable) else {
            setNotice("No downloaded tracks in this station")
            return
        }
        guard !controlGlancebar else {
            pendingLocalPlayback = .station(station)
            return
        }
        mixName = nil
        selectionGeneration += 1
        selectedLensID = station.id
        playingOfflineLibrary = false
        savedStationID = station.id
        stationOrder = []
        queuedNextIDs = []
        play(first)
    }

    public func selectMood(_ preset: RadioMoodPreset) {
        let resolved: RadioMoodPreset = (preset == moodPreset && preset != .all) ? .all : preset
        moodPreset = resolved
        maxEnergy = resolved.maxEnergy
        maxHeaviness = resolved.maxHeaviness
        if isControllingGlancebar {
            let cmd: String
            switch resolved {
            case .chill, .late, .focus:
                cmd = "mood:chill"
            case .pulse, .high:
                cmd = "mood:dance"
            case .all:
                cmd = "mood:any"
            }
            Task { await self.sendGlancebarCommand(cmd) }
            return
        }
        if let cur = currentWork, !playableQueue.contains(where: { $0.work.workId == cur.workId }),
           let top = playableQueue.first?.work {
            play(top, autoStart: isPlaying)
        }
    }

    public func tuneToMap(x: Double, y: Double) {
        mapTarget = (x, y)
        let ranked = playableQueue
        if let best = ranked.first?.work {
            mapTargetLabel = best.title
            play(best, autoStart: isPlaying)
        } else {
            mapTargetLabel = String(format: "(%.2f, %.2f)", x, y)
        }
    }

    public func clearMapTarget() {
        mapTarget = nil
        mapTargetLabel = nil
    }

    public func toggleLike(_ work: RadioWork) {
        if likedIDs.contains(work.workId) {
            likedIDs.remove(work.workId)
        } else {
            likedIDs.insert(work.workId)
            dislikedIDs.remove(work.workId)
            sendHomeEvent(work, event: "like")
        }
        persistTaste()
    }

    public func dislikeAndSkip(_ work: RadioWork) {
        dislikedIDs.insert(work.workId)
        likedIDs.remove(work.workId)
        persistTaste()
        sendHomeEvent(work, event: "dislike")
        if currentWork?.workId == work.workId {
            skipNext()
        }
    }

    public func queueNext(_ work: RadioWork) {
        guard work.isPlayable else { return }
        queuedNextIDs.removeAll { $0 == work.workId }
        queuedNextIDs.insert(work.workId, at: 0)
        setNotice("Up next: \(work.title)")
    }

    public func playFromOfflineLibrary(_ work: RadioWork) {
        guard !controlGlancebar, isOfflinePlayable(work) else {
            if controlGlancebar { pendingLocalPlayback = .offlineTrack(work) }
            return
        }
        savedStationID = nil
        playingOfflineLibrary = true
        mixName = nil
        play(work)
    }

    /// A workout mix from the songs this device holds: the most energetic third (at least 40),
    /// skipping recent plays and dislikes, shuffled so each session starts differently.
    /// `intensity` 0...1 is the energy aimed at (0.8 for lifting; lower on a low-readiness day).
    @discardableResult
    public func playWorkoutMix(intensity: Double = 0.8) -> Bool {
        let recent = recentlyPlayedIDs()
        let pool = offlineWorks.filter { !dislikedIDs.contains($0.workId) }
        guard !pool.isEmpty else {
            setNotice("No songs on this device yet")
            return false
        }
        func fit(_ w: RadioWork) -> Double {
            let e = w.energy ?? 0.45
            let liked = likedIDs.contains(w.workId) ? 0.05 : 0
            let stale = recent.contains(w.workId) ? 0.5 : 0
            return abs(e - intensity) - liked + stale
        }
        let ranked = pool.sorted { fit($0) < fit($1) }
        let mix = Array(ranked.prefix(max(40, pool.count / 3))).shuffled()
        selectionGeneration += 1
        playingOfflineLibrary = false
        savedStationID = nil
        stationOrder = mix
        mixName = "Workout mix"
        play(mix[0], autoStart: true)
        return true
    }

    public func play(_ work: RadioWork, autoStart: Bool = true) {
        guard work.isPlayable else {
            setNotice("Tap Apple Music or YouTube in Now Playing to listen")
            return
        }
        if controlGlancebar {
            if autoStart { pendingLocalPlayback = .track(work) }
            return
        }
        selectionGeneration += 1
        if playingOfflineLibrary && !isOfflinePlayable(work) { playingOfflineLibrary = false }
        if isOffline && !isOfflinePlayable(work) {
            setNotice("This track hasn’t been downloaded")
            return
        }
        if let pack = availableSavedStations.first(where: { $0.id == defaults.string(forKey: "otr.playingSavedStation") }),
           !pack.tracks.contains(where: { $0.workId == work.workId }) {
            savedStationID = nil
        }
        consecutiveFailures = 0
        playLocal(work, autoStart: autoStart)
    }

    public func confirmLocalPlayback(_ request: LocalPlaybackRequest) {
        pendingLocalPlayback = nil
        controlGlancebar = false
        switch request {
        case .track(let work): play(work)
        case .offlineTrack(let work): playFromOfflineLibrary(work)
        case .station(let station): playSavedStation(station)
        }
    }

    private func playLocal(_ work: RadioWork, autoStart: Bool) {
        currentWork = work
        queuedNextIDs.removeAll { $0 == work.workId }
        if autoStart {
            notePlayStarted(work)
            sendHomeEvent(work, event: "start")
        }
        elapsedSec = 0
        durationSec = work.isPreviewOnly ? 30 : Double(work.durationSec ?? 180)
        playbackNotice = nil

        let targetURL = resolvePlaybackURL(for: work)
        guard let url = targetURL else {
            player.replaceCurrentItem(with: nil)
            isPlaying = false
            updateNowPlayingInfo()
            return
        }

        let item: AVPlayerItem
        if url.isFileURL {
            item = AVPlayerItem(url: url)
        } else {
            if !silentQA && work.workId.hasPrefix("home:") {
                cacheWorkInBackground(work)
            }
            var opts: [String: Any] = [
                AVURLAssetHTTPUserAgentKey: ManifoldRadioClient.httpUserAgent
            ]
            if let cookies = HTTPCookieStorage.shared.cookies(for: url), !cookies.isEmpty {
                opts[AVURLAssetHTTPCookiesKey] = cookies
            }
            let asset = AVURLAsset(url: url, options: opts)
            item = AVPlayerItem(asset: asset)
        }

        observeItemStatus(item)
        player.replaceCurrentItem(with: item)
        if silentQA {
            player.isMuted = true
            player.volume = 0
        }
        if autoStart {
            activateAudioSessionIfNeeded()
            player.play()
            isPlaying = true
        } else {
            player.pause()
            isPlaying = false
        }
        updateNowPlayingInfo()
    }

    public func togglePlay() {
        if isControllingGlancebar {
            Task { await self.sendGlancebarCommand("toggle") }
            return
        }
        if isPlaying {
            player.pause()
            isPlaying = false
            updateNowPlayingInfo()
        } else {
            if player.currentItem == nil || player.currentItem?.status == .failed || (isOffline && currentWork.map { !isOfflinePlayable($0) } == true) {
                if let w = currentWork, w.isPlayable, (!isOffline || isOfflinePlayable(w)) {
                    play(w, autoStart: true)
                } else if let first = playableQueue.first?.work {
                    play(first, autoStart: true)
                }
            } else {
                activateAudioSessionIfNeeded()
                if silentQA {
                    player.isMuted = true
                    player.volume = 0
                }
                player.play()
                isPlaying = true
                updateNowPlayingInfo()
            }
        }
    }

    public func seek(to seconds: Double) {
        if isControllingGlancebar { return }
        let clamped = min(max(0, seconds), max(1, durationSec))
        elapsedSec = clamped
        player.seek(to: CMTime(seconds: clamped, preferredTimescale: 600))
        updateNowPlayingInfo()
    }

    public func skipNext() {
        if isControllingGlancebar {
            Task { await self.sendGlancebarCommand("next") }
            return
        }
        let q = playableQueue
        guard !q.isEmpty else {
            player.pause()
            isPlaying = false
            updateNowPlayingInfo()
            return
        }
        let autoStart = isPlaying
        let idx = currentWork.flatMap { cur in q.firstIndex(where: { $0.work.workId == cur.workId }) }
        // The end of a home station's queue: a fresh varied queue, not the same songs again
        // from the top (28 Nov 2026: a 40-song queue looped every ~2.5 h).
        if let idx, idx == q.count - 1, queuedNextIDs.isEmpty, refreshStationQueue(autoStart: autoStart) {
            return
        }
        if let next = Self.nextUnheard(in: q.map(\.work), after: idx, recent: recentlyPlayedIDs()) {
            play(next, autoStart: autoStart)
        }
    }

    /// The next song after `index`, skipping songs started in the last six hours while any
    /// other is left; with all heard, simply the next one.
    nonisolated static func nextUnheard(in works: [RadioWork], after index: Int?, recent: Set<String>) -> RadioWork? {
        guard !works.isEmpty else { return nil }
        let start = index.map { $0 + 1 } ?? 0
        for step in 0..<works.count {
            let j = (start + step) % works.count
            if j == index { continue }                          // not the song that just ended
            if !recent.contains(works[j].workId) { return works[j] }
        }
        return works[start % works.count]
    }

    /// Asks the home server for a new varied queue for the current home station and plays its
    /// first unheard song. False when there is nothing to refresh (offline, not a home station).
    private func refreshStationQueue(autoStart: Bool) -> Bool {
        guard !isOffline, !homeServerURL.isEmpty, savedStationID == nil, !playingOfflineLibrary,
              let lens = activeLens, lens.id.hasPrefix("home-station:") else { return false }
        let server = homeServerURL
        let generation = selectionGeneration
        let finished = currentWork?.workId
        Task { @MainActor [weak self] in
            guard let self else { return }
            let picks = try? await self.fetchStationTracks(lens, server: server, vary: true)
            guard generation == self.selectionGeneration, server == self.homeServerURL else { return }
            let recent = self.recentlyPlayedIDs()
            if let picks, !picks.isEmpty {
                self.stationOrder = picks
                self.homeWorks = self.mergeHomeWorks(primary: picks, secondary: self.fullHomeCatalog)
                let pick = picks.first(where: { !recent.contains($0.workId) && $0.workId != finished }) ?? picks[0]
                self.play(pick, autoStart: autoStart)
            } else if let next = Self.nextUnheard(in: self.playableQueue.map(\.work), after: nil, recent: recent) {
                self.play(next, autoStart: autoStart)
            }
        }
        return true
    }

    public func skipPrevious() {
        if isControllingGlancebar {
            Task { await self.sendGlancebarCommand("prev") }
            return
        }
        if elapsedSec > 4 {
            seek(to: 0)
            return
        }
        let q = playableQueue
        guard !q.isEmpty else { return }
        if let cur = currentWork, let idx = q.firstIndex(where: { $0.work.workId == cur.workId }) {
            let prevIdx = (idx - 1 + q.count) % q.count
            play(q[prevIdx].work, autoStart: isPlaying)
        } else if let first = q.first?.work {
            play(first, autoStart: isPlaying)
        }
    }

    public func importLocalFiles(_ urls: [URL]) {
        var added: [RadioWork] = []
        for url in urls {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            #if os(macOS)
            let bmk = try? url.bookmarkData(options: [.withSecurityScope])
            #else
            let bmk = try? url.bookmarkData()
            #endif
            let baseName = url.deletingPathExtension().lastPathComponent
            let work = RadioWork(
                workId: "local:\(baseName.lowercased().replacingOccurrences(of: " ", with: "-"))",
                title: baseName,
                creator: "Local library",
                year: Calendar.current.component(.year, from: Date()),
                kind: url.pathExtension.lowercased(),
                summary: "Local audio file",
                energy: 0.45,
                heaviness: 0.35,
                streamUrl: nil,
                durationSec: 210,
                vec32: nil,
                localBookmark: bmk,
                sourceLabel: "Local"
            )
            added.append(work)
        }
        if !added.isEmpty {
            localWorks.insert(contentsOf: added, at: 0)
            persistLocalWorks()
            if let first = added.first {
                play(first, autoStart: true)
            }
            for work in added {
                extractLocalMetadata(for: work)
            }
        }
    }

    private func persistLocalWorks() {
        let lightweight = localWorks.map { item -> RadioWork in
            var copy = item
            if (copy.localArtData?.count ?? 0) > 120_000 {
                copy.localArtData = nil
            }
            return copy
        }
        if let encoded = try? JSONEncoder().encode(lightweight) {
            defaults.set(encoded, forKey: "otr.localWorks")
        }
    }

    private func extractLocalMetadata(for work: RadioWork) {
        guard let url = resolvePlaybackURL(for: work) else { return }
        Task {
            defer {
                if url.isFileURL { url.stopAccessingSecurityScopedResource() }
            }
            let asset = AVURLAsset(url: url)
            let metadata = (try? await asset.load(.commonMetadata)) ?? []
            let durTime = try? await asset.load(.duration)

            var extractedTitle: String?
            var extractedArtist: String?
            var extractedArt: Data?

            for item in metadata {
                guard let key = item.commonKey else { continue }
                switch key {
                case .commonKeyTitle:
                    if let s = try? await item.load(.stringValue), !s.isEmpty { extractedTitle = s }
                case .commonKeyArtist:
                    if let s = try? await item.load(.stringValue), !s.isEmpty { extractedArtist = s }
                case .commonKeyArtwork:
                    if let d = try? await item.load(.dataValue), !d.isEmpty { extractedArt = d }
                default:
                    break
                }
            }

            let durSec: Int? = if let sec = durTime?.seconds, sec.isFinite, sec > 0 { Int(sec.rounded()) } else { nil }
            await MainActor.run {
                guard let idx = self.localWorks.firstIndex(where: { $0.workId == work.workId }) else { return }
                if let t = extractedTitle { self.localWorks[idx].title = t }
                if let a = extractedArtist { self.localWorks[idx].creator = a }
                if let art = extractedArt { self.localWorks[idx].localArtData = art }
                if let d = durSec { self.localWorks[idx].durationSec = d }
                let updated = self.localWorks[idx]
                if self.currentWork?.workId == updated.workId {
                    self.currentWork = updated
                    if let d = durSec { self.durationSec = Double(d) }
                }
                self.persistLocalWorks()
            }
        }
    }

    public func clearLocalFiles() {
        localWorks = []
        defaults.removeObject(forKey: "otr.localWorks")
    }

    public func saveSettings() {
        let trimmedHome = homeServerURL.trimmingCharacters(in: .whitespacesAndNewlines)
        defaults.set(hubURL.trimmingCharacters(in: .whitespacesAndNewlines), forKey: "otr.hubURL")
        defaults.set(trimmedHome, forKey: "otr.homeServerURL")
        if !trimmedHome.isEmpty {
            defaults.set(false, forKey: Self.homeServerDisconnectedKey)
        }
        defaults.set(contributorIssuer.trimmingCharacters(in: .whitespacesAndNewlines), forKey: "otr.contributorIssuer")
    }

    private func persistTaste() {
        defaults.set(Array(likedIDs), forKey: "otr.likedIDs")
        defaults.set(Array(dislikedIDs), forKey: "otr.dislikedIDs")
    }

    private func matchesSearch(_ w: RadioWork, query: String) -> Bool {
        w.title.lowercased().contains(query)
            || w.creator.lowercased().contains(query)
            || w.kind.lowercased().contains(query)
            || w.summary.lowercased().contains(query)
    }

    public func resolvePlaybackURL(for work: RadioWork) -> URL? {
        if let bmk = work.localBookmark {
            var stale = false
            #if os(macOS)
            let u = try? URL(resolvingBookmarkData: bmk, options: [.withSecurityScope], bookmarkDataIsStale: &stale)
            #else
            let u = try? URL(resolvingBookmarkData: bmk, options: [], bookmarkDataIsStale: &stale)
            #endif
            _ = u?.startAccessingSecurityScopedResource()
            return u
        }
        if let cached = offlineStore.localAudioURL(for: work) {
            return cached
        }
        guard !isOffline && savedStationID == nil && !playingOfflineLibrary else { return nil }
        if let s = work.streamUrl, !s.isEmpty, let u = URL(string: s) {
            return u
        }
        if let p = work.previewUrl, !p.isEmpty, let u = URL(string: p) {
            return u
        }
        return nil
    }

    public func refreshOfflineStats() {
        stationSummaries.removeAll()
        let stats = offlineStore.stats()
        offlineTrackCount = stats.trackCount
        offlineBytes = stats.totalBytes
    }

    public func persistOfflineCatalog() {
        let snap = OfflineCatalogSnapshot(
            homeWorks: fullHomeCatalog.isEmpty ? homeWorks : fullHomeCatalog,
            homeStations: homeStations,
            works: works,
            lenses: lenses,
            contributors: contributors
        )
        offlineStore.saveCatalog(snap)
    }

    private func cancelCacheTasks() {
        cacheGeneration += 1
        for task in cacheTasks.values { task.cancel() }
        cacheTasks.removeAll()
    }

    public func clearOfflineCache() {
        if savedStationID != nil || playingOfflineLibrary {
            player.replaceCurrentItem(with: nil)
            isPlaying = false
            updateNowPlayingInfo()
        }
        cancelCacheTasks()
        savingStationID = nil
        savedStationID = nil
        savedStations = []
        playingOfflineLibrary = false
        offlineStore.clearMedia()
        refreshOfflineStats()
        offlineSyncProgress = nil
        offlineSyncStatus = "Cleared offline cache"
    }

    public func stationSummary(_ station: SavedRadioStation) -> (count: Int, bytes: Int64) {
        // Keep playback's progress updates from rescanning each station's files.
        _ = offlineTrackCount
        _ = offlineBytes
        let key = "\(station.server ?? "")|\(station.id)"
        if let summary = stationSummaries[key] { return summary }
        var count = 0
        var bytes: Int64 = 0
        for track in station.tracks where isOfflinePlayable(track) {
            count += 1
            if let url = resolvePlaybackURL(for: track) {
                defer { if track.localBookmark != nil { url.stopAccessingSecurityScopedResource() } }
                bytes += Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
            }
        }
        stationSummaries[key] = (count, bytes)
        return (count, bytes)
    }

    public func saveStation(_ lens: RadioLens) async {
        guard offlineSyncProgress == nil else { return }
        let generation = cacheGeneration
        let server = homeServerURL
        savingStationID = lens.id
        offlineSyncProgress = 0
        defer {
            if generation == cacheGeneration {
                savingStationID = nil
                offlineSyncProgress = nil
            }
        }
        do {
            let station: SavedRadioStation
            if let saved = availableSavedStations.first(where: { $0.id == lens.id }) {
                station = saved
            } else {
                let tracks: [RadioWork]
                if selectedLensID == lens.id && !stationOrder.isEmpty {
                    tracks = stationOrder
                } else {
                    if isOffline && lens.isHomeStation { setNotice("Connect to save this station"); return }
                    tracks = try await fetchStationTracks(lens, server: server)
                }
                guard generation == cacheGeneration, server == homeServerURL else { return }
                guard !tracks.isEmpty else { setNotice("No downloadable tracks"); return }
                station = SavedRadioStation(lens: lens, tracks: tracks, server: tracks.contains(where: { $0.workId.hasPrefix("home:") }) ? RadioKeychain.normalizedServer(server) : nil)
                let updated = savedStations.filter { !($0.id == station.id && $0.server == station.server) } + [station]
                try offlineStore.saveStations(updated)
                savedStations = updated
            }
            for (index, track) in station.tracks.enumerated() {
                guard generation == cacheGeneration, server == homeServerURL else { return }
                if !isOffline && !isOfflinePlayable(track) { _ = await cacheAudioAndArt(for: track) }
                guard generation == cacheGeneration, server == homeServerURL else { return }
                offlineSyncProgress = Double(index + 1) / Double(station.tracks.count)
                refreshOfflineStats()
            }
            let count = stationSummary(station).count
            if count > 0, selectedLensID == station.id, savedStationID == nil {
                defaults.set(station.id, forKey: "otr.playingSavedStation")
            }
            offlineSyncStatus = "\(lens.name) · \(count)/\(station.tracks.count) downloaded"
            setNotice(offlineSyncStatus)
        } catch {
            if generation == cacheGeneration { setNotice("Couldn’t save \(lens.name)") }
        }
    }

    public func syncOfflinePack(limit: Int = 50) async {
        guard offlineSyncProgress == nil else { return }
        let generation = cacheGeneration
        var seen = Set<String>()
        var candidates: [RadioWork] = []
        let homePriority = playableQueue.map(\.work).filter { $0.workId.hasPrefix("home:") }
            + fullHomeCatalog
            + homeWorks
        for w in homePriority where seen.insert(w.workId).inserted {
            guard w.isPlayable, w.localBookmark == nil else { continue }
            guard !offlineStore.isAudioCached(w) else { continue }
            guard (w.streamUrl ?? "").isEmpty == false else { continue }
            candidates.append(w)
            if candidates.count >= limit { break }
        }
        guard !candidates.isEmpty else {
            refreshOfflineStats()
            offlineSyncStatus = "All \(offlineTrackCount) offline tracks ready"
            return
        }
        offlineSyncProgress = 0
        offlineSyncStatus = "Downloading 0/\(candidates.count)…"
        var saved = 0
        for (idx, work) in candidates.enumerated() {
            if await cacheAudioAndArt(for: work) {
                saved += 1
            }
            guard generation == cacheGeneration else { return }
            refreshOfflineStats()
            offlineSyncProgress = Double(idx + 1) / Double(candidates.count)
            offlineSyncStatus = "Cached \(saved) of \(idx + 1)/\(candidates.count)"
        }
        persistOfflineCatalog()
        offlineSyncProgress = nil
        offlineSyncStatus = "Ready · \(offlineTrackCount) tracks offline"
    }

    private func startNetworkMonitor() {
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            let unavailable = path.status != .satisfied
            let expensive = path.isExpensive || path.isConstrained
            Task { @MainActor [weak self] in
                guard let self else { return }
                let wasOffline = self.isOffline
                self.isOffline = unavailable
                self.isExpensiveNetwork = expensive
                if unavailable && !self.isPlaying && !self.controlGlancebar,
                   let cur = self.currentWork,
                   (self.player.currentItem?.asset as? AVURLAsset)?.url.isFileURL != true {
                    self.player.replaceCurrentItem(with: nil)
                    if let offlineHit = self.isOfflinePlayable(cur) ? cur : self.playableQueue.first?.work {
                        self.play(offlineHit, autoStart: false)
                    }
                } else if wasOffline && !unavailable {
                    await self.syncFromManifold()
                }
            }
        }
        monitor.start(queue: DispatchQueue(label: "com.iantodd.ontotheradio.netmon"))
        networkMonitor = monitor
    }

    private func aacPreferredURL(for url: URL) -> URL {
        guard url.path.contains("/api/audio/") else { return url }
        guard var comps = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url }
        var items = comps.queryItems ?? []
        if let idx = items.firstIndex(where: { $0.name == "q" }) {
            items[idx].value = "aac"
        } else {
            items.append(URLQueryItem(name: "q", value: "aac"))
        }
        comps.queryItems = items
        return comps.url ?? url
    }

    private func cacheWorkInBackground(_ work: RadioWork) {
        guard !offlineStore.isAudioCached(work) else { return }
        let generation = cacheGeneration
        Task {
            guard generation == cacheGeneration else { return }
            _ = await cacheAudioAndArt(for: work)
            refreshOfflineStats()
        }
    }

    private func cacheAudioAndArt(for work: RadioWork) async -> Bool {
        if let task = cacheTasks[work.workId] { return await task.value }
        let generation = cacheGeneration
        let task = Task { await downloadAudioAndArt(for: work, generation: generation) }
        cacheTasks[work.workId] = task
        let saved = await task.value
        if generation == cacheGeneration { cacheTasks.removeValue(forKey: work.workId) }
        return saved
    }

    private func downloadAudioAndArt(for work: RadioWork, generation: Int) async -> Bool {
        guard !Task.isCancelled, generation == cacheGeneration else { return false }
        var cachedAudio = offlineStore.isAudioCached(work)
        if !cachedAudio, let streamStr = work.streamUrl, let rawURL = URL(string: streamStr) {
            let fetchURL = aacPreferredURL(for: rawURL)
            var req = URLRequest(url: fetchURL)
            req.setValue(ManifoldRadioClient.httpUserAgent, forHTTPHeaderField: "User-Agent")
            if let (data, resp) = try? await homeSession.data(for: req),
               let http = resp as? HTTPURLResponse,
               (200..<300).contains(http.statusCode),
               !data.isEmpty, !(http.value(forHTTPHeaderField: "Content-Type") ?? "").lowercased().hasPrefix("text/"),
               generation == cacheGeneration {
                let isWave = ["audio/wav", "audio/x-wav", "audio/wave"].contains(http.mimeType ?? "")
                let ext = isWave ? "wav" : (rawURL.pathExtension.isEmpty ? "m4a" : rawURL.pathExtension)
                if offlineStore.saveAudio(data, for: work, ext: ext) != nil {
                    cachedAudio = true
                }
            }
        }
        if generation == cacheGeneration, let artStr = work.artUrl,
           let artURL = URL(string: artStr),
           offlineStore.localArtURL(forRemoteURL: artURL) == nil,
           let artKey = offlineStore.mediaKey(fromArtURL: artURL) {
            var artReq = URLRequest(url: artURL)
            artReq.setValue(ManifoldRadioClient.httpUserAgent, forHTTPHeaderField: "User-Agent")
            if let (artData, artResp) = try? await homeSession.data(for: artReq),
               let http = artResp as? HTTPURLResponse,
               (200..<300).contains(http.statusCode), generation == cacheGeneration {
                offlineStore.saveArt(artData, for: artKey)
            }
        }
        return cachedAudio
    }

    public func playSimilar(to work: RadioWork) {
        let candidates = nearestWorks(to: work, limit: 10).map(\.work).filter(\.isPlayable)
        if let first = candidates.first {
            play(first, autoStart: true)
        } else {
            skipNext()
        }
    }

    private func sendHomeEvent(_ work: RadioWork, event: String) {
        // Every home song is reported while online, cached or saved ones included (by track id):
        // before 28 Nov 2026 only queue picks were, so the repeats left no trace.
        guard !isOffline, !homeServerURL.isEmpty, work.workId.hasPrefix("home:") else { return }
        let token = work.pickToken ?? ""
        let trackID = String(work.workId.dropFirst("home:".count))
        let server = homeServerURL
        let pos = elapsedSec
        let session = homeSession
        Task {
            await HomeRadioClient.sendEvent(baseURL: server, pickToken: token, event: event, pos: pos,
                                            trackID: trackID, session: session)
        }
    }

    // MARK: Play history (this phone)

    static let playHistoryKey = "otr.playHistory"
    static let playHistoryLimit = 400
    static let recentPlayWindow: TimeInterval = 6 * 3600

    /// Song ids started on this phone, newest last, with when ("id@epoch").
    func notePlayStarted(_ work: RadioWork, at date: Date = Date()) {
        var rows = defaults.stringArray(forKey: Self.playHistoryKey) ?? []
        rows.append("\(work.workId)@\(Int(date.timeIntervalSince1970))")
        defaults.set(Array(rows.suffix(Self.playHistoryLimit)), forKey: Self.playHistoryKey)
    }

    /// Songs started in the last `window` seconds.
    func recentlyPlayedIDs(within window: TimeInterval = recentPlayWindow, now: Date = Date()) -> Set<String> {
        let cutoff = now.timeIntervalSince1970 - window
        var out = Set<String>()
        for row in defaults.stringArray(forKey: Self.playHistoryKey) ?? [] {
            guard let at = row.lastIndex(of: "@"), let t = Double(row[row.index(after: at)...]), t >= cutoff else { continue }
            out.insert(String(row[..<at]))
        }
        return out
    }

    private func setNotice(_ msg: String) {
        playbackNotice = msg
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(3.5))
            if self?.playbackNotice == msg {
                self?.playbackNotice = nil
            }
        }
    }

    private func activateAudioSessionIfNeeded() {
        guard !silentQA else { return }
        #if os(iOS) || os(tvOS)
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .default)
            try session.setActive(true)
        } catch {
            // Safe fallback if simulator denies category change
        }
        #elseif os(watchOS)
        // watchOS only plays long-form audio over Bluetooth. `activate` connects AirPods that
        // are already near the watch on its own, and shows the system device picker only when
        // none is connected; playback resumes once a route is up (or stops if it is dismissed).
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .default, policy: .longFormAudio)
        session.activate(options: []) { [weak self] ok, _ in
            Task { @MainActor in
                guard let self else { return }
                if ok {
                    if self.isPlaying { self.player.play() }
                } else {
                    self.player.pause()
                    self.isPlaying = false
                    self.setNotice("Connect AirPods to play")
                    self.updateNowPlayingInfo()
                }
            }
        }
        #endif
    }

    /// Re-reads the catalog, saved stations and file counts after another device (the paired
    /// iPhone) has written into the offline store.
    public func reloadOfflineStore() {
        if let snap = offlineStore.loadCatalog() {
            if !snap.works.isEmpty { works = snap.works }
            if !snap.lenses.isEmpty { lenses = snap.lenses }
            fullHomeCatalog = snap.homeWorks
            homeWorks = snap.homeWorks
            homeStations = snap.homeStations
            contributors = snap.contributors
        }
        savedStations = offlineStore.loadStations()
        #if os(watchOS)
        if let data = try? Data(contentsOf: offlineStore.rootURL.appendingPathComponent("watchlib.json")),
           let lib = try? JSONDecoder().decode([RadioWork].self, from: data) {
            libraryWorks = lib
        }
        #endif
        refreshOfflineStats()
        if !isPlaying, currentWork.map(isOfflinePlayable) != true, let first = offlineWorks.first {
            currentWork = first
        }
    }

    private func installObservers() {
        let interval = CMTime(seconds: 0.5, preferredTimescale: 600)
        timeObserver = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            Task { @MainActor in
                guard let self else { return }
                let sec = time.seconds
                if sec.isFinite && sec >= 0 {
                    self.elapsedSec = sec
                }
                if let itemDur = self.player.currentItem?.duration.seconds, itemDur.isFinite && itemDur > 0 {
                    self.durationSec = itemDur
                }
            }
        }

        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: nil,
            queue: .main
        ) { [weak self] note in
            Task { @MainActor in
                if let finished = note.object as? AVPlayerItem { self?.playbackDidEnd(finished) }
            }
        }
        failureObserver = NotificationCenter.default.addObserver(forName: .AVPlayerItemFailedToPlayToEndTime,
                                                                 object: nil, queue: .main) { [weak self] note in
            Task { @MainActor in
                if let item = note.object as? AVPlayerItem { self?.advanceAfterFailure(of: item) }
            }
        }
    }

    func playbackDidEnd(_ item: AVPlayerItem) {
        guard item === player.currentItem, isPlaying, !controlGlancebar else { return }
        if let currentWork { sendHomeEvent(currentWork, event: "finish") }
        skipNext()
    }

    private func observeItemStatus(_ item: AVPlayerItem) {
        itemStatusObs = item.observe(\.status, options: [.new]) { [weak self] observed, _ in
            guard observed.status == .failed else { return }
            Task { @MainActor in self?.advanceAfterFailure(of: observed) }
        }
    }

    private func advanceAfterFailure(of item: AVPlayerItem) {
        guard item === player.currentItem, !controlGlancebar, let work = currentWork else { return }
        let queue = playableQueue
        let index = queue.firstIndex { $0.work.workId == work.workId }
        if index != nil { consecutiveFailures += 1 }
        if isPlaying && savedStationID == nil && !playingOfflineLibrary && consecutiveFailures >= 2 && startBestOfflineFallback(preferredLensID: selectedLensID) {
            return
        }
        if isPlaying, consecutiveFailures < queue.count {
            let next = index.map { ($0 + 1) % queue.count } ?? 0
            playLocal(queue[next].work, autoStart: true)
        } else {
            player.pause()
            isPlaying = false
            updateNowPlayingInfo()
            setNotice("Stream unavailable for \(work.title)")
        }
    }

    private func setupRemoteCommands() {
        let center = MPRemoteCommandCenter.shared()
        center.playCommand.addTarget { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                if self.isControllingGlancebar {
                    if !self.glancebarIsPlaying { self.togglePlay() }
                } else if !self.isPlaying {
                    self.togglePlay()
                }
            }
            return .success
        }
        center.pauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                if self.isControllingGlancebar {
                    if self.glancebarIsPlaying { self.togglePlay() }
                } else if self.isPlaying {
                    self.togglePlay()
                }
            }
            return .success
        }
        center.togglePlayPauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.togglePlay() }
            return .success
        }
        center.nextTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.skipNext() }
            return .success
        }
        center.previousTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.skipPrevious() }
            return .success
        }
        center.changePlaybackPositionCommand.addTarget { [weak self] ev in
            guard let posEv = ev as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            Task { @MainActor in self?.seek(to: posEv.positionTime) }
            return .success
        }
    }

    private func updateNowPlayingInfo() {
        guard !silentQA, let cur = currentWork else { return }
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: cur.title,
            MPMediaItemPropertyArtist: cur.creator,
            MPMediaItemPropertyPlaybackDuration: durationSec,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: elapsedSec,
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? 1.0 : 0.0,
        ]
        if let lensName = activeLens?.name {
            info[MPMediaItemPropertyAlbumTitle] = lensName
        }
        if let art = nowPlayingArtwork(for: cur) {
            info[MPMediaItemPropertyArtwork] = art
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    /// Cover art for the lock screen, Control Center, CarPlay and the watch: the offline copy
    /// when there is one, else fetched once (with the home server's cookie) and the Now Playing
    /// entry refreshed when it lands.
    private func nowPlayingArtwork(for work: RadioWork) -> MPMediaItemArtwork? {
        if let hit = nowPlayingArt, hit.id == work.workId { return hit.art }
        let remote = work.artUrl.flatMap(URL.init(string:))
        let local = remote.flatMap(offlineStore.localArtURL(forRemoteURL:)) ?? offlineStore.localArtURL(for: work)
        if let local, let data = try? Data(contentsOf: local), let art = Self.makeArtwork(data) {
            nowPlayingArt = (work.workId, art)
            return art
        }
        guard let remote, artFetchID != work.workId else { return nil }
        artFetchID = work.workId
        let id = work.workId
        let session = homeSession
        let store = offlineStore
        Task { @MainActor [weak self] in
            var req = URLRequest(url: remote)
            req.setValue(ManifoldRadioClient.httpUserAgent, forHTTPHeaderField: "User-Agent")
            guard let (data, resp) = try? await session.data(for: req),
                  let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode),
                  let art = Self.makeArtwork(data) else { return }
            if let key = store.mediaKey(fromArtURL: remote) { store.saveArt(data, for: key) }
            guard let self, self.currentWork?.workId == id else { return }
            self.nowPlayingArt = (id, art)
            self.updateNowPlayingInfo()
        }
        return nil
    }

    private static func makeArtwork(_ data: Data) -> MPMediaItemArtwork? {
        #if os(macOS)
        guard let image = NSImage(data: data) else { return nil }
        #else
        guard let image = UIImage(data: data) else { return nil }
        #endif
        return MPMediaItemArtwork(boundsSize: image.size) { _ in image }
    }

    // MARK: - Drive / CarPlay Background Autoplay

    public func handleDeepLink(_ url: URL) {
        guard url.scheme?.lowercased() == "ontotheradio" else { return }
        let comps = URLComponents(url: url, resolvingAgainstBaseURL: false)
        let host = url.host?.lowercased() ?? ""
        // "open" just brings the app forward (the complication uses it while music is playing).
        if host == "open" { return }
        if host == "sync" {
            let rawLimit = Int(comps?.queryItems?.first(where: { $0.name == "limit" })?.value ?? "") ?? 60
            let clampedLimit = min(120, max(10, rawLimit))
            Task { @MainActor [weak self] in
                guard let self else { return }
                if !self.homeServerConnected && !self.homeServerURL.isEmpty && !self.isOffline {
                    await self.withTimeout(seconds: 4.0) {
                        await self.refreshHomeLibrary(silent: true)
                    }
                }
                await self.syncOfflinePack(limit: clampedLimit)
            }
            return
        }
        let station = comps?.queryItems?.first(where: { $0.name == "station" })?.value
        let mood = comps?.queryItems?.first(where: { $0.name == "mood" })?.value
        Task { @MainActor [weak self] in
            guard let self else { return }
            _ = await self.startDrivePlayback(stationKey: station, mood: mood)
        }
    }

    @discardableResult
    private func startBestOfflineFallback(preferredLensID: String?) -> Bool {
        // Varied, not first-in-list (28 Nov 2026: the car start must not play the same music
        // every drive): the matching saved station if there is one, else any saved station at
        // random; within it, a start track that has not opened a recent drive.
        let playable = availableSavedStations.filter { $0.tracks.contains(where: isOfflinePlayable) }
        let station = playable.first(where: { $0.id == preferredLensID }) ?? playable.randomElement()
        if let station {
            playSavedStation(station, startAt: driveOpener(from: station.tracks.filter(isOfflinePlayable)))
            return true
        }
        if let pick = driveOpener(from: offlineWorks) {
            playFromOfflineLibrary(pick)
            return true
        }
        return false
    }

    static let driveRecentOpenersKey = "otr.driveRecentOpeners"
    static let driveRecentOpenersLimit = 30
    static let driveOpenerPool = 12

    /// A start track for a drive: drawn at random from the best `driveOpenerPool` of `works`
    /// (already best-first), skipping tracks that opened one of the last 30 drives when it can.
    func driveOpener(from works: [RadioWork]) -> RadioWork? {
        let recent = Set(defaults.stringArray(forKey: Self.driveRecentOpenersKey) ?? [])
        let fresh = works.filter { !recent.contains($0.workId) }
        return Array((fresh.isEmpty ? works : fresh).prefix(Self.driveOpenerPool)).randomElement()
    }

    func noteDriveOpener(_ work: RadioWork) {
        var recent = defaults.stringArray(forKey: Self.driveRecentOpenersKey) ?? []
        recent.removeAll { $0 == work.workId }
        recent.append(work.workId)
        defaults.set(Array(recent.suffix(Self.driveRecentOpenersLimit)), forKey: Self.driveRecentOpenersKey)
    }

    public func startDrivePlayback(stationKey: String?, mood: String? = nil) async -> DrivePlaybackResult {
        // CarPlay reconnecting (a stop at the servo, a Bluetooth blip) re-runs the shortcut:
        // music already playing on this phone carries on rather than starting over.
        if isPlaying, !controlGlancebar, let current = currentWork {
            return DrivePlaybackResult(stationName: activeLens?.name ?? "Onto the Radio",
                                       trackTitle: current.title, trackArtist: current.creator, started: true)
        }
        controlGlancebar = false
        pendingLocalPlayback = nil

        #if os(watchOS)
        // The watch holds the owner's music copied from the phone; play that, never samples.
        if startBestOfflineFallback(preferredLensID: nil) {
            return DrivePlaybackResult(stationName: activeLens?.name ?? "Onto the Radio",
                                       trackTitle: currentWork?.title ?? "", trackArtist: currentWork?.creator ?? "",
                                       started: isPlaying)
        }
        playbackNotice = "Your music is still copying from iPhone"
        return DrivePlaybackResult(stationName: "Onto the Radio", trackTitle: "", trackArtist: "", started: false)
        #endif

        if let moodRaw = mood?.trimmingCharacters(in: .whitespacesAndNewlines), !moodRaw.isEmpty,
           let preset = RadioMoodPreset.allCases.first(where: { $0.rawValue.caseInsensitiveCompare(moodRaw) == .orderedSame }) {
            moodPreset = preset
            maxEnergy = preset.maxEnergy
            maxHeaviness = preset.maxHeaviness
        }

        let cleanServer = RadioKeychain.normalizedServer(homeServerURL)
        if !isOffline && !cleanServer.isEmpty && homeStations.isEmpty {
            await withTimeout(seconds: 2.0) { [weak self] in
                await self?.refreshHomeLibrary(silent: true)
            }
        }

        let trimmedKey = stationKey?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let matchedLens = resolveDriveLens(for: trimmedKey)

        if isOffline || cleanServer.isEmpty {
            if startBestOfflineFallback(preferredLensID: matchedLens?.id) {
                if let opened = currentWork, isPlaying { noteDriveOpener(opened) }
                let resolvedStation = activeLens?.name ?? (trimmedKey.isEmpty ? "Offline Radio" : trimmedKey)
                return DrivePlaybackResult(
                    stationName: resolvedStation,
                    trackTitle: currentWork?.title ?? resolvedStation,
                    trackArtist: currentWork?.creator ?? "",
                    started: isPlaying
                )
            }
        }

        if let lens = matchedLens {
            selectionGeneration += 1
            selectedLensID = lens.id
            playingOfflineLibrary = false
            savedStationID = nil
            stationOrder = []
            mapTarget = nil
            mapTargetLabel = nil

            if (isOffline || !homeServerConnected) && startBestOfflineFallback(preferredLensID: lens.id) {
                // Started cached station or offline library
            } else if lens.id.hasPrefix("home-station:"), !cleanServer.isEmpty, !isOffline {
                let serverSnapshot = homeServerURL
                let picks = await fetchWithTimeout(seconds: 2.0) { [weak self] in
                    try? await self?.fetchStationTracks(lens, server: serverSnapshot, vary: true)
                }
                if let picks, let first = picks.first {
                    stationOrder = picks
                    homeWorks = mergeHomeWorks(primary: picks, secondary: fullHomeCatalog)
                    play(first, autoStart: true)
                } else if !startBestOfflineFallback(preferredLensID: lens.id),
                          let top = driveOpener(from: playableQueue.map(\.work)) {
                    play(top, autoStart: true)
                }
            } else if let top = driveOpener(from: playableQueue.map(\.work)) {
                play(top, autoStart: true)
            } else {
                _ = startBestOfflineFallback(preferredLensID: lens.id)
            }
        } else if !trimmedKey.isEmpty, !cleanServer.isEmpty, !isOffline {
            let stationMood = trimmedKey.hasPrefix("station:") ? trimmedKey : "station:\(trimmedKey)"
            let session = homeSession
            let picks = await fetchWithTimeout(seconds: 2.0) {
                try? await HomeRadioClient.fetchStationQueue(baseURL: cleanServer, mood: stationMood, count: 40,
                                                             vary: true, session: session)
            }
            if let picks, let first = picks.first {
                let syntheticID = trimmedKey.hasPrefix("home-station:") ? trimmedKey : "home-station:\(trimmedKey)"
                let displayName = trimmedKey.replacingOccurrences(of: "station:", with: "").uppercased()
                let syntheticLens = RadioLens(
                    id: syntheticID,
                    domain: "radio",
                    name: displayName,
                    summary: "Drive mix",
                    issuer: "home-server",
                    issuerHandle: "home.library",
                    modelId: "",
                    anchors: [],
                    source: .home
                )
                if !homeStations.contains(where: { $0.id == syntheticID }) {
                    homeStations.append(syntheticLens)
                }
                selectionGeneration += 1
                selectedLensID = syntheticID
                playingOfflineLibrary = false
                savedStationID = nil
                stationOrder = picks
                homeWorks = mergeHomeWorks(primary: picks, secondary: fullHomeCatalog)
                play(first, autoStart: true)
            } else if !startBestOfflineFallback(preferredLensID: nil),
                      let top = driveOpener(from: playableQueue.map(\.work)) {
                play(top, autoStart: true)
            }
        } else if !startBestOfflineFallback(preferredLensID: nil),
                  let top = driveOpener(from: playableQueue.map(\.work)) {
            play(top, autoStart: true)
        }
        if let opened = currentWork, isPlaying { noteDriveOpener(opened) }

        let resolvedStation = activeLens?.name ?? (trimmedKey.isEmpty ? "Onto the Radio" : trimmedKey)
        return DrivePlaybackResult(
            stationName: resolvedStation,
            trackTitle: currentWork?.title ?? resolvedStation,
            trackArtist: currentWork?.creator ?? "",
            started: isPlaying
        )
    }

    private func resolveDriveLens(for key: String) -> RadioLens? {
        guard !key.isEmpty else {
            return homeStations.first ?? availableSavedStations.first?.lens ?? allLenses.first
        }
        let folded = key.lowercased()
        let candidates = allLenses
        if let exact = candidates.first(where: {
            let lid = $0.id.lowercased()
            return lid == folded
                || lid == "home-station:\(folded)"
                || lid == "home-station:lens:radio:\(folded)"
                || lid == "lens:radio:\(folded)"
        }) {
            return exact
        }
        if let byName = candidates.first(where: { $0.name.lowercased() == folded }) {
            return byName
        }
        return nil
    }

    private func withTimeout(seconds: Double, operation: @escaping @Sendable () async -> Void) async {
        await withTaskGroup(of: Void.self) { group in
            group.addTask { await operation() }
            group.addTask { try? await Task.sleep(for: .seconds(seconds)) }
            _ = await group.next()
            group.cancelAll()
        }
    }

    private func fetchWithTimeout<T: Sendable>(seconds: Double, operation: @escaping @Sendable () async -> T?) async -> T? {
        await withTaskGroup(of: T?.self) { group in
            group.addTask { await operation() }
            group.addTask {
                try? await Task.sleep(for: .seconds(seconds))
                return nil
            }
            if let first = await group.next(), let val = first {
                group.cancelAll()
                return val
            }
            let second = await group.next() ?? nil
            group.cancelAll()
            return second
        }
    }
}
