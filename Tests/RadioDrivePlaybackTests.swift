import AppIntents
import XCTest
@testable import OntoTheRadio

final class RadioDrivePlaybackTests: XCTestCase {
    override class func setUp() {
        super.setUp()
        setenv("MUSIC_SILENT_QA", "1", 1)
    }

    @MainActor
    func testStartDrivePlaybackResetsGlancebarAndStartsMutedInQA() async throws {
        let suiteName = "com.iantodd.ontotheradio.drive.\(UUID().uuidString)"
        let suite = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { suite.removePersistentDomain(forName: suiteName) }

        let storeRoot = FileManager.default.temporaryDirectory.appendingPathComponent("otr-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: storeRoot) }
        let store = OfflineMediaStore(rootURL: storeRoot)

        let engine = RadioEngine(defaults: suite, offlineStore: store)
        engine.homeServerURL = ""
        engine.controlGlancebar = true

        let res = await engine.startDrivePlayback(stationKey: "lens:radio:chamber-focus", mood: "focus")

        XCTAssertFalse(engine.controlGlancebar)
        XCTAssertTrue(res.started)
        XCTAssertTrue(engine.isPlaying)
        XCTAssertTrue(engine.player.isMuted)
        XCTAssertEqual(engine.selectedLensID, "lens:radio:chamber-focus")
        XCTAssertEqual(engine.moodPreset, .focus)
        XCTAssertFalse(res.trackTitle.isEmpty)
    }

    @MainActor
    func testStartDrivePlaybackOfflineStationMismatchFallsBackToAnySavedStation() async throws {
        let suiteName = "com.iantodd.ontotheradio.drive.\(UUID().uuidString)"
        let suite = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { suite.removePersistentDomain(forName: suiteName) }

        let storeRoot = FileManager.default.temporaryDirectory.appendingPathComponent("otr-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: storeRoot) }
        let store = OfflineMediaStore(rootURL: storeRoot)

        let cachedWork = RadioWork(
            workId: "home:offline-alt-01",
            title: "Cached Alt Track",
            creator: "Test Artist",
            year: 2024,
            kind: "alt",
            summary: "Offline test track",
            streamUrl: "https://example.com/audio.m4a",
            durationSec: 180
        )
        XCTAssertNotNil(store.saveAudio(Data("fake-aac-bytes".utf8), for: cachedWork, ext: "m4a"))
        let savedLens = RadioLens(
            id: "home-station:alt",
            domain: "radio",
            name: "Alt",
            summary: "Saved offline station",
            issuer: "home-server",
            issuerHandle: "home.library",
            modelId: "",
            anchors: [],
            source: .home
        )
        try store.saveStations([SavedRadioStation(lens: savedLens, tracks: [cachedWork], server: nil)])

        let engine = RadioEngine(defaults: suite, offlineStore: store)
        engine.homeServerURL = ""
        engine.isOffline = true

        let res = await engine.startDrivePlayback(stationKey: "rap")

        XCTAssertTrue(res.started)
        XCTAssertTrue(engine.isPlaying)
        XCTAssertTrue(engine.player.isMuted)
        XCTAssertEqual(engine.savedStationID, "home-station:alt")
        XCTAssertEqual(engine.currentWork?.workId, "home:offline-alt-01")
    }

    // 28 Nov 2026: the car-start shortcut must not play the same music every drive.
    @MainActor
    func testDriveStartsRotateTheOpenerAndAReconnectCarriesOn() async throws {
        let suiteName = "com.iantodd.ontotheradio.drive.\(UUID().uuidString)"
        let suite = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { suite.removePersistentDomain(forName: suiteName) }
        let storeRoot = FileManager.default.temporaryDirectory.appendingPathComponent("otr-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: storeRoot) }
        let store = OfflineMediaStore(rootURL: storeRoot)

        let works = (1...5).map { i in
            RadioWork(workId: "home:drive-\(i)", title: "Drive Track \(i)", creator: "Artist \(i)", year: 2024,
                      kind: "alt", summary: "Offline", streamUrl: "https://example.com/\(i).m4a", durationSec: 180)
        }
        for w in works { XCTAssertNotNil(store.saveAudio(Data("aac-\(w.workId)".utf8), for: w, ext: "m4a")) }
        let lens = RadioLens(id: "home-station:alt", domain: "radio", name: "Alt", summary: "Saved", issuer: "home-server",
                             issuerHandle: "home.library", modelId: "", anchors: [], source: .home)
        try store.saveStations([SavedRadioStation(lens: lens, tracks: works, server: nil)])

        var openers: [String] = []
        for _ in works {
            let engine = RadioEngine(defaults: suite, offlineStore: store)   // a fresh launch per drive
            engine.homeServerURL = ""
            engine.isOffline = true
            let res = await engine.startDrivePlayback(stationKey: "alt")
            XCTAssertTrue(res.started)
            openers.append(try XCTUnwrap(engine.currentWork?.workId))

            // CarPlay reconnects mid-drive: the same song carries on.
            let again = await engine.startDrivePlayback(stationKey: "alt")
            XCTAssertTrue(again.started)
            XCTAssertEqual(engine.currentWork?.workId, openers.last)
        }
        XCTAssertEqual(Set(openers).count, works.count, "five drives open on five different tracks: \(openers)")
    }

    // 28 Nov 2026: OtR choices got repetitive; a queue looped and nothing knew what was heard.
    func testNextUnheardSkipsRecentSongsAndNeverRepeatsTheOneThatEnded() {
        let works = (1...5).map { RadioWork(workId: "home:\($0)", title: "T\($0)", creator: "A", year: 2024, kind: "x",
                                            summary: "", streamUrl: "https://e.com/\($0)", durationSec: 1) }
        XCTAssertEqual(RadioEngine.nextUnheard(in: works, after: 0, recent: ["home:2", "home:3"])?.workId, "home:4")
        XCTAssertEqual(RadioEngine.nextUnheard(in: works, after: 4, recent: ["home:1"])?.workId, "home:2", "wraps past heard")
        XCTAssertEqual(RadioEngine.nextUnheard(in: works, after: 1, recent: Set(works.map(\.workId)))?.workId, "home:3",
                       "all heard: simply the next")
        XCTAssertEqual(RadioEngine.nextUnheard(in: works, after: nil, recent: ["home:1"])?.workId, "home:2")
    }

    @MainActor
    func testPlayHistoryRemembersStartsOnThisPhone() throws {
        let suiteName = "com.iantodd.ontotheradio.history.\(UUID().uuidString)"
        let suite = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { suite.removePersistentDomain(forName: suiteName) }
        let storeRoot = FileManager.default.temporaryDirectory.appendingPathComponent("otr-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: storeRoot) }
        let engine = RadioEngine(defaults: suite, offlineStore: OfflineMediaStore(rootURL: storeRoot))
        let w = RadioWork(workId: "home:abc", title: "T", creator: "A", year: 2024, kind: "x", summary: "",
                          streamUrl: "https://e.com/a", durationSec: 1)
        let now = Date()
        engine.notePlayStarted(w, at: now.addingTimeInterval(-7 * 3600))
        XCTAssertFalse(engine.recentlyPlayedIDs(now: now).contains("home:abc"), "seven hours ago is not recent")
        engine.notePlayStarted(w, at: now.addingTimeInterval(-60))
        XCTAssertTrue(engine.recentlyPlayedIDs(now: now).contains("home:abc"))
    }

    @MainActor
    func testStartDrivePlaybackOfflineFallsBackToCachedOfflineWorks() async throws {
        let suiteName = "com.iantodd.ontotheradio.drive.\(UUID().uuidString)"
        let suite = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { suite.removePersistentDomain(forName: suiteName) }

        let storeRoot = FileManager.default.temporaryDirectory.appendingPathComponent("otr-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: storeRoot) }
        let store = OfflineMediaStore(rootURL: storeRoot)

        let cachedWork = RadioWork(
            workId: "home:offline-lib-01",
            title: "Cached Library Track",
            creator: "Offline Artist",
            year: 2024,
            kind: "chill",
            summary: "Cached offline library track",
            streamUrl: "https://example.com/lib.m4a",
            durationSec: 200
        )
        XCTAssertNotNil(store.saveAudio(Data("fake-aac-lib".utf8), for: cachedWork, ext: "m4a"))
        store.saveCatalog(OfflineCatalogSnapshot(
            homeWorks: [cachedWork],
            homeStations: [],
            works: ManifoldRadioClient.bundledWorks,
            lenses: ManifoldRadioClient.bundledLenses,
            contributors: []
        ))

        let engine = RadioEngine(defaults: suite, offlineStore: store)
        engine.homeServerURL = ""
        engine.isOffline = true

        let res = await engine.startDrivePlayback(stationKey: "rap")

        XCTAssertTrue(res.started)
        XCTAssertTrue(engine.isPlaying)
        XCTAssertTrue(engine.player.isMuted)
        XCTAssertEqual(engine.currentWork?.workId, "home:offline-lib-01")
    }

    func testStartDriveRadioIntentConformsToAudioPlaybackIntentWithoutOpeningApp() {
        let intent = StartDriveRadioIntent()
        XCTAssertTrue((intent as Any) is any AudioPlaybackIntent)
        XCTAssertFalse(StartDriveRadioIntent.openAppWhenRun)
        XCTAssertEqual(StartDriveRadioIntent.authenticationPolicy, .alwaysAllowed)
        XCTAssertNil(intent.station)
        XCTAssertNil(intent.mood)
    }

    func testEmbeddedControlsExtensionMetadata() throws {
        let plugInsURL = try XCTUnwrap(Bundle.main.builtInPlugInsURL)
        let controlsURL = plugInsURL.appendingPathComponent("OntoTheRadioControls.appex")
        let controlsBundle = try XCTUnwrap(
            Bundle(url: controlsURL),
            "Expected embedded OntoTheRadioControls.appex at \(controlsURL.path)"
        )
        XCTAssertEqual(controlsBundle.bundleIdentifier, "com.iantodd.ontotheradio.controls")

        let extensionInfo = try XCTUnwrap(controlsBundle.object(forInfoDictionaryKey: "NSExtension") as? [String: Any])
        XCTAssertEqual(extensionInfo["NSExtensionPointIdentifier"] as? String, "com.apple.widgetkit-extension")

        let appVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String
        let extVersion = controlsBundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String
        XCTAssertEqual(extVersion, appVersion)
    }
}
