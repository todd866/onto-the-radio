import AVFoundation
import SwiftUI
import UIKit
import XCTest
@testable import OntoTheRadio

final class OntoTheRadioTests: XCTestCase {
    override class func setUp() {
        super.setUp()
        setenv("MUSIC_SILENT_QA", "1", 1)
    }

    func testCosineAndLensRankingPrioritizePlayableAnchors() {
        let tracks = ManifoldRadioClient.bundledWorks
        let chamber = ManifoldRadioClient.bundledLenses.first { $0.id == "lens:radio:chamber-focus" }
        XCTAssertNotNil(chamber)

        let ranked = RadioMath.rankTracks(
            tracks: tracks,
            lens: chamber,
            maxEnergy: 1.0,
            maxHeaviness: 1.0
        )
        XCTAssertEqual(ranked.count, tracks.count)
        XCTAssertEqual(ranked.first?.work.workId, "mbid:7f5c1a38-44d3-4259-9a81-16f17eb8bc31")
        XCTAssertGreaterThan(ranked.first?.score ?? 0, 0.95)
    }

    func testEnergyCapFiltersHighEnergyItemsWhenLowerTracksExist() {
        let tracks = ManifoldRadioClient.bundledWorks
        let calm = RadioMath.rankTracks(
            tracks: tracks,
            lens: ManifoldRadioClient.bundledLenses.first,
            maxEnergy: 0.20,
            maxHeaviness: 0.20
        )
        XCTAssertEqual(calm.count, 2)
        XCTAssertFalse(calm.contains { $0.work.workId == "mbid:41b02769-8872-4a45-8754-2b79383c3614" })
    }

    func testBundledStreamsUseVerifiedNonBrokenWikimediaMP3URLs() {
        XCTAssertGreaterThanOrEqual(ManifoldRadioClient.bundledWorks.count, 15)
        for work in ManifoldRadioClient.bundledWorks {
            XCTAssertTrue(work.isPlayable, "Bundled work must be playable: \(work.title)")
            if let url = work.streamUrl, !url.isEmpty {
                XCTAssertTrue(url.hasPrefix("https://"))
                XCTAssertTrue(url.hasSuffix(".mp3"))
                XCTAssertFalse(url.contains("/9/98/Gymnopedie_No_1.ogg"))
                XCTAssertFalse(url.contains("_Goldberg_Variations%2C_BWV_988_-_01_Aria.flac"))
                XCTAssertFalse(url.contains("/4/47/BWV_1007_-_Prelude.ogg"))
            }
            if let preview = work.previewUrl, !preview.isEmpty {
                XCTAssertTrue(preview.hasPrefix("https://"))
            }
            XCTAssertFalse((work.shortTitle ?? "").isEmpty, "Missing shortTitle for \(work.title)")
            XCTAssertFalse((work.hook ?? "").isEmpty, "Missing hook for \(work.title)")
            XCTAssertFalse((work.shortTitle ?? "").contains("..."))
            XCTAssertFalse((work.shortTitle ?? "").contains("…"))
            XCTAssertNotNil(work.x)
            XCTAssertNotNil(work.y)
        }
    }

    @MainActor
    func testSkipNextOnlyAdvancesPlayableWorksAndTasteSteersQueue() throws {
        let suiteName = "com.iantodd.ontotheradio.test.\(UUID().uuidString)"
        let suite = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { suite.removePersistentDomain(forName: suiteName) }

        let engine = RadioEngine(defaults: suite)
        // Inject an unplayable reference-pool work with extreme score
        let unplayable = RadioWork(
            workId: "mbid:unplayable-ref",
            title: "Reference Track",
            creator: "Ref Artist",
            year: 1994,
            kind: "electronic",
            summary: "Coords only",
            energy: 0.2,
            heaviness: 0.1,
            streamUrl: nil,
            vec32: [48, -22, 27, 9, -14, 29, 18, -8, 11, 22, -4, 16, 5, -7, 12, 8],
            x: 0.4,
            y: -0.1
        )
        engine.works = ManifoldRadioClient.bundledWorks + [unplayable]
        XCTAssertTrue(engine.discoveryWorks.contains { $0.work.workId == unplayable.workId })
        XCTAssertFalse(engine.playableQueue.contains { $0.work.workId == unplayable.workId })

        for _ in 0..<(engine.playableQueue.count + 2) {
            engine.skipNext()
            XCTAssertTrue(engine.currentWork?.isPlayable ?? false)
            XCTAssertNotEqual(engine.currentWork?.workId, unplayable.workId)
        }

        let targetTrack = try XCTUnwrap(engine.playableQueue.last?.work)
        engine.toggleLike(targetTrack)
        XCTAssertTrue(engine.likedIDs.contains(targetTrack.workId))

        engine.tuneToMap(x: -0.6284, y: 0.4621)
        XCTAssertEqual(engine.currentWork?.workId, "mbid:f0d2b6c2-9f4e-4b3b-891c-8398409e2736")
        engine.tuneToMap(x: 0.4934, y: 0.2367)
        XCTAssertEqual(engine.currentWork?.workId, "mbid:f4b1a3d0-52e1-5218-a4e1-2830a0b74211")

        engine.selectMood(.chill)
        XCTAssertEqual(engine.moodPreset, .chill)
        engine.selectMood(.chill)
        XCTAssertEqual(engine.moodPreset, .all)

        engine.activeTab = .map
        XCTAssertEqual(engine.activeTab, .map)
        engine.activeTab = .library
        XCTAssertEqual(engine.activeTab, .library)
    }

    func testAITitleFitterProducesZeroEllipsesAndFitsBudget() {
        let samples = [
            ("Goldberg Variations, BWV 988: Aria", 19),
            ("The Planets, Op. 32: I. Mars, the Bringer of War", 19),
            ("Romeo and Juliet, Op. 64: Dance of the Knights", 22),
            ("Générique (Ascenseur pour l'échafaud)", 19),
            ("Cello Suite No. 1 in G Major, Prelude", 19),
            ("Recomposed: Vivaldi Four Seasons – Spring 1 - Remastered", 24),
            ("Gymnopédie No. 1 (Lent et douloureux)", 19),
        ]
        for (raw, budget) in samples {
            let fitted = AITitleFitter.heuristicFit(raw, maxChars: budget)
            XCTAssertFalse(fitted.isEmpty, "Empty fitted result for \(raw)")
            XCTAssertLessThanOrEqual(fitted.count, budget, "Exceeded budget for \(raw) -> \(fitted)")
            XCTAssertFalse(fitted.contains("..."), "Ellipsis in fitted title: \(fitted)")
            XCTAssertFalse(fitted.contains("…"), "Unicode ellipsis in fitted title: \(fitted)")
        }

        let subtitleSamples: [(String, String?, Int)] = [
            ("Johann Sebastian Bach · Kimiko Ishizaka (CC0)", "Crisp solo keyboard", 34),
            ("Modest Mussorgsky", "Dark orchestral menace", 34),
            ("Miles Davis", "Electric Rhodes trance", 34),
            ("Antonio Vivaldi", "Baroque speed shred", 22),
        ]
        for (creator, hook, budget) in subtitleSamples {
            let sub = AITitleFitter.compactSubtitle(creator: creator, hook: hook, maxChars: budget)
            XCTAssertFalse(sub.isEmpty)
            XCTAssertLessThanOrEqual(sub.count, budget, "Subtitle exceeded budget: \(sub)")
            XCTAssertFalse(sub.contains("..."))
            XCTAssertFalse(sub.contains("…"))
        }
    }

    @MainActor
    func testJazzAndClassicalGatewayShelvesPopulatedAndPlayable() {
        let suiteName = "com.iantodd.ontotheradio.gateway.\(UUID().uuidString)"
        let suite = UserDefaults(suiteName: suiteName)!
        defer { suite.removePersistentDomain(forName: suiteName) }

        let engine = RadioEngine(defaults: suite)
        XCTAssertFalse(engine.jazzPicks.isEmpty)
        XCTAssertFalse(engine.classicalPicks.isEmpty)
        XCTAssertTrue(engine.jazzPicks.contains(where: { $0.creator.localizedCaseInsensitiveContains("Miles Davis") }))
        XCTAssertTrue(engine.classicalPicks.contains(where: { $0.title.localizedCaseInsensitiveContains("Mars") }))
        XCTAssertTrue(engine.jazzPicks.contains(where: \.isPlayable))
        XCTAssertTrue(engine.classicalPicks.contains(where: \.isPlayable))
        XCTAssertTrue(engine.allLenses.contains(where: { $0.id == "lens:radio:jazz-miles-orbit" }))
        XCTAssertTrue(engine.allLenses.contains(where: { $0.id == "lens:radio:classical-heavy" }))

        for work in engine.jazzPicks + engine.classicalPicks {
            let fitted = engine.fittedTitle(for: work, maxChars: 19)
            XCTAssertLessThanOrEqual(fitted.count, 19, "Shelf title too long: \(fitted)")
            XCTAssertFalse(fitted.contains("..."))
            XCTAssertFalse(fitted.contains("…"))
        }
    }

    @MainActor
    func testHeadlessRenderHomeAndNowPlayingLightAndDark() throws {
        let suiteName = "com.iantodd.ontotheradio.render.\(UUID().uuidString)"
        let suite = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { suite.removePersistentDomain(forName: suiteName) }

        let engine = RadioEngine(defaults: suite)
        engine.elapsedSec = 42
        engine.durationSec = 189
        engine.contributors = [
            ContributorReputation(
                issuer: "ed25519:steward",
                handle: "canon.steward",
                tier: "steward",
                trust: 0.986,
                verifiedVectors: 48,
                meanCanaryCosine: 0.996,
                credits: 620
            )
        ]

        XCTAssertEqual(engine.hubURL, "https://manifold-chi.vercel.app")
        XCTAssertFalse(engine.playableQueue.isEmpty)
        XCTAssertNotNil(engine.currentWork)

        let size = CGSize(width: 390, height: 844)
        for style: UIUserInterfaceStyle in [.light, .dark] {
            let scheme: ColorScheme = style == .dark ? .dark : .light
            let tag = style == .dark ? "dark" : "light"

            try renderPNG(
                view: RadioScreen(engine: engine).environment(\.colorScheme, scheme),
                style: style,
                size: size,
                to: "/tmp/ontotheradio-home-\(tag).png"
            )
            try renderPNG(
                view: NowPlayingView(engine: engine).environment(\.colorScheme, scheme),
                style: style,
                size: size,
                to: "/tmp/ontotheradio-np-\(tag).png"
            )
        }
    }

    @MainActor
    private func renderPNG<V: View>(view: V, style: UIUserInterfaceStyle, size: CGSize, to path: String) throws {
        let controller = UIHostingController(rootView: view)
        controller.overrideUserInterfaceStyle = style
        controller.view.bounds = CGRect(origin: .zero, size: size)
        controller.view.frame = CGRect(origin: .zero, size: size)
        let window = UIWindow(frame: CGRect(origin: .zero, size: size))
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        window.overrideUserInterfaceStyle = style
        window.rootViewController = controller
        window.isHidden = false
        window.layoutIfNeeded()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))

        let fmt = UIGraphicsImageRendererFormat()
        fmt.scale = 2
        let img = UIGraphicsImageRenderer(size: size, format: fmt).image { _ in
            controller.view.drawHierarchy(in: controller.view.bounds, afterScreenUpdates: true)
        }
        let png = try XCTUnwrap(img.pngData())
        try png.write(to: URL(fileURLWithPath: path))
        XCTAssertGreaterThan(png.count, 10_000)
    }

    func testGlancebarNowStateDecodingPlayingPausedStopped() throws {
        let playingJSON = """
        {"state":"playing","title":"So What","artist":"Miles Davis","liked":true,"host":"studio-mac","epoch":1732400000.5}
        """.data(using: .utf8)!
        let playing = try JSONDecoder().decode(GlancebarNowState.self, from: playingJSON)
        XCTAssertEqual(playing.state, "playing")
        XCTAssertEqual(playing.title, "So What")
        XCTAssertEqual(playing.artist, "Miles Davis")
        XCTAssertEqual(playing.liked, true)
        XCTAssertEqual(playing.host, "studio-mac")
        XCTAssertEqual(playing.epoch, 1732400000.5)

        let pausedJSON = """
        {"state":"paused","title":"Gymnopédie No. 1","artist":"Erik Satie","liked":false,"host":"studio-mac","epoch":1732400010}
        """.data(using: .utf8)!
        let paused = try JSONDecoder().decode(GlancebarNowState.self, from: pausedJSON)
        XCTAssertEqual(paused.state, "paused")
        XCTAssertEqual(paused.title, "Gymnopédie No. 1")
        XCTAssertEqual(paused.artist, "Erik Satie")
        XCTAssertEqual(paused.liked, false)
        XCTAssertEqual(paused.epoch, 1732400010.0)

        let stoppedJSON = """
        {"state":"stopped"}
        """.data(using: .utf8)!
        let stopped = try JSONDecoder().decode(GlancebarNowState.self, from: stoppedJSON)
        XCTAssertEqual(stopped.state, "stopped")
        XCTAssertNil(stopped.title)
        XCTAssertNil(stopped.artist)
        XCTAssertNil(stopped.liked)
        XCTAssertNil(stopped.host)
        XCTAssertNil(stopped.epoch)
    }

    func testHomeRadioClientGlancebarFetchAndCommandAndErrors() async throws {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [MockGlancebarURLProtocol.self]
        let session = URLSession(configuration: cfg)

        MockGlancebarURLProtocol.handler = { req in
            let url = try XCTUnwrap(req.url)
            if url.path == "/api/glancebar/now" {
                let body = #"{"state":"playing","title":"Blue in Green","artist":"Miles Davis","liked":false,"host":"studio-mac","epoch":1234}"#
                    .data(using: .utf8)!
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, body)
            }
            if url.path == "/api/glancebar/cmd" {
                let body = #"{"ok":true,"now":{"state":"paused","title":"Blue in Green","artist":"Miles Davis","liked":true,"host":"studio-mac","epoch":1235}}"#
                    .data(using: .utf8)!
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, body)
            }
            return (HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }

        let now = try await HomeRadioClient.fetchGlancebarNow(baseURL: "https://mock.example.com", session: session)
        XCTAssertEqual(now.state, "playing")
        XCTAssertEqual(now.title, "Blue in Green")
        XCTAssertEqual(now.liked, false)

        let updated = try await HomeRadioClient.sendGlancebarCommand(baseURL: "https://mock.example.com", cmd: "like", session: session)
        XCTAssertEqual(updated?.state, "paused")
        XCTAssertEqual(updated?.liked, true)

        MockGlancebarURLProtocol.handler = { req in
            let url = try XCTUnwrap(req.url)
            return (HTTPURLResponse(url: url, statusCode: 401, httpVersion: nil, headerFields: nil)!, Data())
        }
        do {
            _ = try await HomeRadioClient.fetchGlancebarNow(baseURL: "https://mock.example.com", session: session)
            XCTFail("Expected unauthorized")
        } catch let err as HomeRadioError {
            if case .unauthorized = err {} else { XCTFail("Expected .unauthorized, got \(err)") }
        }

        MockGlancebarURLProtocol.handler = { req in
            let url = try XCTUnwrap(req.url)
            return (HTTPURLResponse(url: url, statusCode: 503, httpVersion: nil, headerFields: nil)!, Data())
        }
        do {
            _ = try await HomeRadioClient.sendGlancebarCommand(baseURL: "https://mock.example.com", cmd: "toggle", session: session)
            XCTFail("Expected serverError")
        } catch let err as HomeRadioError {
            if case .serverError(let code) = err {
                XCTAssertEqual(code, 503)
            } else {
                XCTFail("Expected .serverError, got \(err)")
            }
        }
    }

    @MainActor
    func testRadioEngineGlancebarControlPausesLocalPlayerAndResetsOnDisconnect() throws {
        let suiteName = "com.iantodd.ontotheradio.glancebar.\(UUID().uuidString)"
        let suite = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { suite.removePersistentDomain(forName: suiteName) }

        let engine = RadioEngine(defaults: suite)
        let firstWork = try XCTUnwrap(engine.playableQueue.first?.work)
        engine.play(firstWork, autoStart: true)
        XCTAssertTrue(engine.isPlaying)

        engine.homeServerURL = "https://mock.example.com"
        engine.homeServerConnected = true
        engine.homeServerStatus = "Connected · 1 tracks"
        engine.glancebarAvailable = true
        engine.glancebarNow = GlancebarNowState(
            state: "playing",
            title: "Goldberg Variations, BWV 988: Aria",
            artist: "Johann Sebastian Bach",
            liked: true,
            host: "studio-mac",
            epoch: 1732400000
        )

        engine.controlGlancebar = true
        XCTAssertFalse(engine.isPlaying)
        XCTAssertEqual(engine.player.rate, 0)
        XCTAssertTrue(engine.isControllingGlancebar)

        let fitted = AITitleFitter.heuristicFit(engine.glancebarRawTitle, maxChars: 20)
        XCTAssertLessThanOrEqual(fitted.count, 20)
        XCTAssertFalse(fitted.contains("..."))
        XCTAssertFalse(fitted.contains("…"))

        // Render Glancebar mode in Light & Dark cleanly
        let size = CGSize(width: 390, height: 844)
        for style: UIUserInterfaceStyle in [.light, .dark] {
            let scheme: ColorScheme = style == .dark ? .dark : .light
            let tag = style == .dark ? "dark" : "light"
            try renderPNG(
                view: RadioScreen(engine: engine).environment(\.colorScheme, scheme),
                style: style,
                size: size,
                to: "/tmp/ontotheradio-glancebar-home-\(tag).png"
            )
            try renderPNG(
                view: NowPlayingView(engine: engine).environment(\.colorScheme, scheme),
                style: style,
                size: size,
                to: "/tmp/ontotheradio-glancebar-np-\(tag).png"
            )
        }

        // Toggle off and back on via toggleGlancebarControl()
        engine.toggleGlancebarControl()
        XCTAssertFalse(engine.controlGlancebar)
        engine.play(firstWork, autoStart: true)
        XCTAssertTrue(engine.isPlaying)
        engine.homeServerURL = "" // ensure toggle doesn't hit network
        engine.toggleGlancebarControl()
        XCTAssertTrue(engine.controlGlancebar)
        XCTAssertFalse(engine.isPlaying)
        XCTAssertEqual(engine.player.rate, 0)

        // Disconnect resets all Glancebar and home-server state cleanly
        engine.disconnectHomeServer()
        XCTAssertFalse(engine.homeServerConnected)
        XCTAssertFalse(engine.glancebarAvailable)
        XCTAssertFalse(engine.controlGlancebar)
        XCTAssertNil(engine.glancebarNow)
        XCTAssertTrue(engine.homeWorks.isEmpty)
        XCTAssertTrue(engine.homeStations.isEmpty)
        XCTAssertEqual(engine.homeServerStatus, "Local + Manifold CC0")
    }

    func testLensProvenanceSurvivesCacheAndExcludesUnattributedClaims() throws {
        var lens = try XCTUnwrap(ManifoldRadioClient.bundledLenses.first)
        XCTAssertNil(lens.signatureValid)
        XCTAssertEqual(lens.provenanceDescription, "Included with app")
        lens.source = nil
        lens.signatureValid = true
        XCTAssertFalse(lens.hubVerified)
        XCTAssertEqual(lens.provenanceDescription, "Source unconfirmed")
        lens.source = .manifold
        let cached = try JSONDecoder().decode(RadioLens.self, from: JSONEncoder().encode(lens))
        XCTAssertTrue(cached.hubVerified)
        lens.signatureValid = nil
        XCTAssertFalse(lens.hubVerified)
        lens.id = "home-station:legacy"
        lens.signatureValid = true
        lens.source = nil
        XCTAssertFalse(lens.hubVerified)
        XCTAssertEqual(lens.provenanceDescription, "Home server")
    }

    func testResolveDefaultHomeServerValidation() {
        XCTAssertEqual(RadioEngine.resolveDefaultHomeServer("https://radio.example.com:8447/"), "https://radio.example.com:8447")
        XCTAssertEqual(RadioEngine.resolveDefaultHomeServer("  http://localhost:8787  "), "http://localhost:8787")
        XCTAssertEqual(RadioEngine.resolveDefaultHomeServer(""), "")
        XCTAssertEqual(RadioEngine.resolveDefaultHomeServer("$(OTR_DEFAULT_HOME_SERVER)"), "")
        XCTAssertEqual(RadioEngine.resolveDefaultHomeServer("ftp://radio.example.com"), "")
    }

    @MainActor
    func testPasswordlessHomeConnectPromotesFirstTrackAndDisconnectPersists() async throws {
        let suiteName = "com.iantodd.ontotheradio.autoconnect.\(UUID().uuidString)"
        let suite = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { suite.removePersistentDomain(forName: suiteName) }

        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [MockGlancebarURLProtocol.self]
        let session = URLSession(configuration: cfg)

        MockGlancebarURLProtocol.handler = { req in
            let url = try XCTUnwrap(req.url)
            if url.path == "/api/home" {
                let body = """
                {
                  "shelves": [
                    {
                      "id": "library",
                      "title": "Glancebar Lossless",
                      "tiles": [
                        {"kind":"song","s":"abc123","title":"Home Track","sub":"Home Artist · Album (2025)","artist":"Home Artist","art":true,"color":"#0ea5e9"}
                      ]
                    },
                    {
                      "id": "stations",
                      "title": "Stations",
                      "tiles": [
                        {"kind":"station","title":"Dance","sub":"12 tracks","color":"#e11d48","station":{"id":"dance","name":"Dance","color":"#e11d48","count":12}}
                      ]
                    }
                  ]
                }
                """.data(using: .utf8)!
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, body)
            }
            if url.path == "/api/glancebar/now" {
                let body = #"{"state":"playing","title":"Blue Monday","artist":"New Order","liked":true,"host":"Mac","epoch":1732400100}"#.data(using: .utf8)!
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, body)
            }
            return (HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }

        let engine = RadioEngine(defaults: suite, homeSession: session)
        engine.homeServerURL = "https://mock.example.com"
        await engine.refreshHomeLibrary()

        XCTAssertTrue(engine.homeServerConnected)
        XCTAssertEqual(engine.homeWorks.count, 1)
        XCTAssertEqual(engine.currentWork?.workId, "home:abc123")
        XCTAssertEqual(engine.selectedLensID, "home-station:dance")
        let station = try XCTUnwrap(engine.homeStations.first)
        XCTAssertNil(station.signatureValid)
        XCTAssertNil(station.completionRate)
        XCTAssertNil(station.subscribers)
        XCTAssertTrue(engine.glancebarAvailable)
        XCTAssertEqual(engine.glancebarRawTitle, "Blue Monday")

        engine.disconnectHomeServer()
        XCTAssertEqual(engine.homeServerURL, "")
        let reloaded = RadioEngine(defaults: suite, homeSession: session)
        XCTAssertEqual(reloaded.homeServerURL, "")
    }

    @MainActor
    func testFullHomeHydrationPreservesCatalogAcrossStationSwitchesAndRendersB8() async throws {
        let suiteName = "com.iantodd.ontotheradio.hydration.\(UUID().uuidString)"
        let suite = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { suite.removePersistentDomain(forName: suiteName) }

        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [MockGlancebarURLProtocol.self]
        let session = URLSession(configuration: cfg)

        MockGlancebarURLProtocol.handler = { req in
            let url = try XCTUnwrap(req.url)
            if url.path == "/api/home" {
                let body = """
                {
                  "shelves": [
                    {
                      "id": "library",
                      "title": "Glancebar Lossless",
                      "tiles": [
                        {"kind":"song","s":"tile01","title":"Tile One","sub":"Artist One · Album (2025)","artist":"Artist One","art":true,"color":"#0ea5e9","point":{"x":-0.45,"y":0.42},"e":0.22,"h":0.14,"dur":198,"genre":"Ambient","year":2025}
                      ]
                    },
                    {
                      "id": "stations",
                      "title": "Stations",
                      "tiles": [
                        {"kind":"station","title":"Alt","sub":"191 tracks","color":"#6366f1","station":{"id":"alt","name":"Alt","color":"#6366f1","count":191}},
                        {"kind":"station","title":"Chill","sub":"66 tracks","color":"#0ea5e9","station":{"id":"chill","name":"Chill","color":"#0ea5e9","count":66}}
                      ]
                    }
                  ]
                }
                """.data(using: .utf8)!
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, body)
            }
            if url.path == "/api/queue" {
                let rawBody = Self.requestBodyData(req)
                let bodyObj = (try? JSONSerialization.jsonObject(with: rawBody) as? [String: Any]) ?? [:]
                let mood = bodyObj["mood"] as? String ?? "all"
                let requestedN = bodyObj["n"] as? Int ?? 18
                let picks: [[String: Any]]
                if mood == "station:alt" {
                    picks = [
                        ["s":"alt01","a":"Gang of Youths","t":"Le Symbolique","al":"angel in realtime.","y":2022,"g":"Alternative","e":0.52,"h":0.34,"tag":"Alt","dur":280,"color":"#6366f1","art":true,"pt":"pt.alt01","x":0.31,"yy":0.49],
                        ["s":"alt02","a":"Bombay Bicycle Club","t":"I Can Hardly Speak","al":"Everything Else","y":2020,"g":"Alternative","e":0.58,"h":0.39,"tag":"Alt","dur":225,"color":"#6366f1","art":true,"pt":"pt.alt02","x":0.42,"yy":0.36],
                    ]
                } else {
                    if requestedN != 200 {
                        return (HTTPURLResponse(url: url, statusCode: 400, httpVersion: nil, headerFields: nil)!, Data())
                    }
                    picks = [
                        ["s":"tile01","a":"Artist One","t":"Tile One","al":"Album","y":2025,"g":"Ambient","e":0.22,"h":0.14,"tag":"Chill","dur":198,"color":"#0ea5e9","art":true,"pt":"pt.tile01","x":-0.45,"yy":0.42],
                        ["s":"dance01","a":"ODESZA","t":"Healing Grid","al":"The Last Goodbye","y":2022,"g":"Electronic","e":0.79,"h":0.42,"tag":"Dance","dur":186,"color":"#e11d48","art":true,"pt":"pt.dance01","x":0.55,"yy":-0.48],
                        ["s":"rap01","a":"RJD2","t":"Ghostwriter","al":"Deadringer","y":2002,"g":"Hip-Hop/Rap","e":0.64,"h":0.58,"tag":"Rap","dur":317,"color":"#f59e0b","art":true,"pt":"pt.rap01","x":-0.42,"yy":-0.52],
                        ["s":"alt02","a":"Bombay Bicycle Club","t":"I Can Hardly Speak","al":"Everything Else","y":2020,"g":"Alternative","e":0.58,"h":0.39,"tag":"Alt","dur":225,"color":"#6366f1","art":true,"pt":"pt.alt02","x":0.42,"yy":0.36],
                        ["s":"alt01","a":"Gang of Youths","t":"Le Symbolique","al":"angel in realtime.","y":2022,"g":"Alternative","e":0.52,"h":0.34,"tag":"Alt","dur":280,"color":"#6366f1","art":true,"pt":"pt.alt01","x":0.31,"yy":0.49],
                    ]
                }
                let data = try JSONSerialization.data(withJSONObject: ["picks": picks])
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, data)
            }
            if url.path == "/api/glancebar/now" {
                let body = #"{"state":"playing","title":"Feel First Life","artist":"Jon Hopkins","liked":false,"host":"Mac","epoch":1732400200}"#.data(using: .utf8)!
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, body)
            }
            return (HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }

        let engine = RadioEngine(defaults: suite, homeSession: session)
        engine.homeServerURL = "https://mock.example.com"
        await engine.refreshHomeLibrary()

        XCTAssertTrue(engine.homeServerConnected)
        XCTAssertEqual(engine.homeWorks.count, 5)
        XCTAssertEqual(engine.homeServerStatus, "Connected · 5 tracks")
        XCTAssertEqual(engine.homeWorks.first?.pickToken, "pt.tile01")
        XCTAssertEqual(engine.homeWorks.first?.x, -0.45)
        XCTAssertEqual(engine.homeWorks.first?.y, 0.42)
        XCTAssertEqual(engine.homeWorks.first?.durationSec, 198)

        let altLens = try XCTUnwrap(engine.homeStations.first(where: { $0.id == "home-station:alt" }))
        engine.selectLens(altLens)
        for _ in 0..<30 {
            if engine.homeWorks.first?.workId == "home:alt01" { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        // Station picks promoted to the front in connector order, while remaining catalog stays available
        XCTAssertEqual(engine.homeWorks.count, 5)
        XCTAssertEqual(engine.homeWorks.prefix(2).map(\.workId), ["home:alt01", "home:alt02"])
        XCTAssertEqual(engine.playableQueue.prefix(2).map(\.work.workId), ["home:alt01", "home:alt02"])
        XCTAssertTrue(engine.allWorks.contains(where: { $0.workId == "home:rap01" && $0.x != nil && $0.y != nil }))

        // Headless Light & Dark PNG verification across Home, Map, Library, and Now Playing
        let size = CGSize(width: 390, height: 844)
        for style: UIUserInterfaceStyle in [.light, .dark] {
            let scheme: ColorScheme = style == .dark ? .dark : .light
            let tag = style == .dark ? "dark" : "light"

            for tab in RadioRootTab.allCases {
                engine.activeTab = tab
                let tabSlug = tab.rawValue.lowercased()
                try renderPNG(
                    view: RadioScreen(engine: engine).environment(\.colorScheme, scheme),
                    style: style,
                    size: size,
                    to: "/tmp/ontotheradio-b8-\(tabSlug)-\(tag).png"
                )
            }
            try renderPNG(
                view: NowPlayingView(engine: engine).environment(\.colorScheme, scheme),
                style: style,
                size: size,
                to: "/tmp/ontotheradio-b8-np-\(tag).png"
            )
        }
    }

    @MainActor
    func testOfflineCatalogAudioArtAndPrioritizationRendersB9() async throws {
        let suiteName = "com.iantodd.ontotheradio.offline.\(UUID().uuidString)"
        let suite = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let tmpRoot = FileManager.default.temporaryDirectory.appendingPathComponent("otr-offline-test-\(UUID().uuidString)", isDirectory: true)
        defer {
            suite.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: tmpRoot)
        }

        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [MockGlancebarURLProtocol.self]
        let session = URLSession(configuration: cfg)

        let fakePNG = UIGraphicsImageRenderer(size: CGSize(width: 2, height: 2)).pngData { context in
            UIColor.systemBlue.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 2, height: 2))
        }
        var requestedAudioQueries: [String] = []
        MockGlancebarURLProtocol.handler = { req in
            let url = try XCTUnwrap(req.url)
            if url.path.hasPrefix("/api/audio/") {
                requestedAudioQueries.append(url.query ?? "")
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "audio/wav"])!, silentWave(seconds: 1))
            }
            if url.path.hasPrefix("/api/art/") {
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, fakePNG)
            }
            return (HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }

        let store = OfflineMediaStore(rootURL: tmpRoot)
        let wCached = RadioWork(
            workId: "home:off01",
            title: "Midnight Drift",
            creator: "Jon Hopkins",
            year: 2018,
            kind: "Electronic",
            summary: "Ambient",
            streamUrl: "https://mock.example.com/api/audio/off01",
            durationSec: 210,
            x: -0.4,
            y: 0.4,
            artUrl: "https://mock.example.com/api/art/off01",
            colorHex: "#0ea5e9"
        )
        let wRemote = RadioWork(
            workId: "home:rem02",
            title: "Solar Flare",
            creator: "Bicep",
            year: 2021,
            kind: "Electronic",
            summary: "Dance",
            streamUrl: "https://mock.example.com/api/audio/rem02",
            durationSec: 240,
            x: 0.5,
            y: -0.4,
            artUrl: "https://mock.example.com/api/art/rem02",
            colorHex: "#e11d48"
        )
        let st = RadioLens(
            id: "home-station:chill",
            domain: "music",
            name: "Chill",
            summary: "65 tracks",
            issuer: "home",
            issuerHandle: "home",
            modelId: "home-library",
            anchors: [],
            colorHex: "#0ea5e9"
        )
        store.saveCatalog(OfflineCatalogSnapshot(
            homeWorks: [wRemote, wCached],
            homeStations: [st],
            works: ManifoldRadioClient.bundledWorks,
            lenses: ManifoldRadioClient.bundledLenses,
            contributors: []
        ))
        let audioFile = store.saveAudio(silentWave(seconds: 1), for: wCached, ext: "wav")
        XCTAssertNotNil(audioFile)
        XCTAssertNotNil(store.saveArt(fakePNG, for: "off01"))

        let engine = RadioEngine(defaults: suite, homeSession: session, offlineStore: store)
        XCTAssertEqual(engine.homeWorks.count, 2)
        XCTAssertEqual(engine.offlineTrackCount, 1)
        XCTAssertGreaterThan(engine.offlineBytes, 0)
        XCTAssertEqual(engine.resolvePlaybackURL(for: wCached)?.isFileURL, true)
        XCTAssertEqual(engine.resolvePlaybackURL(for: wRemote)?.isFileURL, false)
        XCTAssertEqual(store.localArtURL(forRemoteURL: try XCTUnwrap(URL(string: "https://mock.example.com/api/art/off01")))?.isFileURL, true)

        engine.isOffline = true
        XCTAssertEqual(engine.homeQuickPicks.first?.workId, "home:off01")
        XCTAssertEqual(engine.playableQueue.map(\.work.workId), ["home:off01"])
        XCTAssertEqual(engine.offlineWorks.map(\.workId), ["home:off01"])

        engine.isOffline = false
        await engine.syncOfflinePack(limit: 2)
        XCTAssertEqual(requestedAudioQueries, ["q=aac"])
        XCTAssertEqual(engine.offlineTrackCount, 2)
        XCTAssertTrue(engine.isOfflinePlayable(wRemote))
        XCTAssertNotNil(store.localArtURL(for: wRemote))

        var observedAction: String?
        let obs = NotificationCenter.default.addObserver(forName: .otrQuickAction, object: nil, queue: nil) { note in
            observedAction = note.object as? String
        }
        defer { NotificationCenter.default.removeObserver(obs) }
        RadioQuickActionRouter.dispatch("com.iantodd.ontotheradio.offline")
        XCTAssertEqual(observedAction, "com.iantodd.ontotheradio.offline")

        let size = CGSize(width: 390, height: 844)
        for style: UIUserInterfaceStyle in [.light, .dark] {
            let scheme: ColorScheme = style == .dark ? .dark : .light
            let tag = style == .dark ? "dark" : "light"
            engine.activeTab = .home
            try renderPNG(
                view: RadioScreen(engine: engine).environment(\.colorScheme, scheme),
                style: style,
                size: size,
                to: "/tmp/ontotheradio-b9-home-\(tag).png"
            )
            engine.activeTab = .library
            try renderPNG(
                view: RadioScreen(engine: engine).environment(\.colorScheme, scheme),
                style: style,
                size: size,
                to: "/tmp/ontotheradio-b9-library-\(tag).png"
            )
        }
    }

    @MainActor
    func testSavedStationDecodesOfflineAdvancesAndRetriesInStationOrder() async throws {
        let suiteID = "otr.station.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteID))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(suiteID)
        defer {
            defaults.removePersistentDomain(forName: suiteID)
            try? FileManager.default.removeItem(at: root)
        }
        let store = OfflineMediaStore(rootURL: root)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockGlancebarURLProtocol.self]
        let session = URLSession(configuration: config)
        let url = "https://fixture.example"
        defaults.set(url, forKey: "otr.homeServerURL")
        let station = RadioLens(id: "home-station:flight", domain: "radio", name: "Flight mix", summary: "", issuer: "home", issuerHandle: "home", modelId: "", anchors: [])
        var requestedAudio: [String] = []
        var queueRequests = 0
        var missing = true
        var offline = false
        MockGlancebarURLProtocol.handler = { req in
            let endpoint = try XCTUnwrap(req.url)
            guard endpoint.host == "fixture.example" else { throw URLError(.notConnectedToInternet) }
            XCTAssertFalse(offline, "Saved station made a network request")
            switch endpoint.path {
            case "/api/queue":
                queueRequests += 1
                let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: Self.requestBodyData(req)) as? [String: Any])
                XCTAssertEqual(payload["mood"] as? String, "station:flight")
                let picks = ["start", "middle", "end"].map { ["s": $0, "a": "Fixture", "t": $0] }
                return (HTTPURLResponse(url: endpoint, statusCode: 200, httpVersion: nil, headerFields: nil)!, try JSONSerialization.data(withJSONObject: ["picks": picks]))
            default:
                let id = endpoint.lastPathComponent
                requestedAudio.append(id)
                let code = id == "middle" && missing ? 503 : 200
                let bytes = silentWave(seconds: id == "start" ? 1 : 30)
                return (HTTPURLResponse(url: endpoint, statusCode: code, httpVersion: nil, headerFields: ["Content-Type": "audio/wav"])!, bytes)
            }
        }
        defer { MockGlancebarURLProtocol.handler = nil }
        let initial = RadioEngine(defaults: defaults, homeSession: session, offlineStore: store)
        XCTAssertTrue(initial.player.isMuted)
        initial.homeStations = [station]
        initial.selectedLensID = station.id
        await initial.saveStation(station)
        let pack = try XCTUnwrap(initial.availableSavedStations.first)
        XCTAssertEqual(pack.tracks.map(\.title), ["start", "middle", "end"])
        XCTAssertEqual(initial.stationSummary(pack).count, 2)
        XCTAssertEqual(RadioEngine(defaults: defaults, homeSession: session, offlineStore: store).playableQueue.map(\.work.title), ["start", "end"])
        initial.isOffline = true
        initial.playSavedStation(pack)
        XCTAssertEqual(initial.playableQueue.map(\.work.title), ["start", "end"])
        XCTAssertEqual(initial.homeQuickPicks.map(\.title), ["start", "end"])
        for title in ["end", "start", "end"] {
            initial.skipNext()
            XCTAssertEqual(initial.currentWork?.title, title)
            XCTAssertTrue((initial.player.currentItem?.asset as? AVURLAsset)?.url.isFileURL == true)
        }
        initial.togglePlay()
        initial.isOffline = false
        missing = false
        await initial.saveStation(station)
        initial.isOffline = true
        initial.activeTab = .library
        for style: UIUserInterfaceStyle in [.light, .dark] {
            let scheme: ColorScheme = style == .light ? .light : .dark
            let tag = style == .light ? "light" : "dark"
            try renderPNG(view: RadioScreen(engine: initial, libraryFilter: .offline).environment(\.colorScheme, scheme),
                          style: style, size: CGSize(width: 390, height: 844), to: "/tmp/ontotheradio-saved-station-\(tag).png")
            try renderPNG(view: RadioScreen(engine: initial, libraryFilter: .offline).environment(\.colorScheme, scheme),
                          style: style, size: CGSize(width: 1280, height: 720), to: "/tmp/ontotheradio-saved-station-wide-\(tag).png")
        }
        XCTAssertEqual(queueRequests, 1)
        XCTAssertEqual(requestedAudio, ["start", "middle", "end", "middle"])
        XCTAssertEqual(initial.stationSummary(pack).count, 3)
        initial.playSavedStation(pack)
        initial.player.pause()
        offline = true
        let restored = RadioEngine(defaults: defaults, homeSession: session, offlineStore: OfflineMediaStore(rootURL: root))
        restored.isOffline = true
        XCTAssertEqual(restored.activeLens?.name, "Flight mix")
        XCTAssertEqual(restored.playableQueue.map(\.work.title), ["start", "middle", "end"])
        #if targetEnvironment(simulator)
        // Decode without a hardware audio clock. Exercise the real transport and its end
        // handler together once the decoder has reached EOF, so device I/O cannot race it.
        restored.play(try XCTUnwrap(restored.currentWork), autoStart: false)
        let firstItem = try XCTUnwrap(restored.player.currentItem)
        let firstFrames = try await decodeToEnd(firstItem)
        XCTAssertEqual(firstFrames, 8_000)
        XCTAssertEqual(restored.currentWork?.title, "start")
        restored.togglePlay()
        XCTAssertTrue(restored.player.currentItem === firstItem)
        restored.playbackDidEnd(firstItem)
        XCTAssertEqual(restored.currentWork?.title, "middle")
        // Pause the real player while independently decoding the second recording.
        // Otherwise both decoders can finish it during slow simulator runs.
        restored.togglePlay()
        XCTAssertFalse(restored.isPlaying)
        let middleItem = try XCTUnwrap(restored.player.currentItem)
        let middleFrames = try await decodeToEnd(middleItem)
        XCTAssertEqual(middleFrames, 240_000)
        #else
        restored.togglePlay()
        for _ in 0..<120 {
            if restored.currentWork?.title == "middle" && restored.player.currentTime().seconds > 0.05 { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertEqual(restored.currentWork?.title, "middle", "The first decoded recording must advance on its real end callback")
        XCTAssertGreaterThan(restored.player.currentTime().seconds, 0.05)
        #endif
        restored.skipNext()
        XCTAssertEqual(restored.currentWork?.title, "end")
        XCTAssertTrue((restored.player.currentItem?.asset as? AVURLAsset)?.url.isFileURL == true)
        restored.player.pause()
        restored.controlGlancebar = true
        restored.glancebarAvailable = true
        restored.play(pack.tracks[0])
        XCTAssertTrue(restored.isControllingGlancebar)
        let request = try XCTUnwrap(restored.pendingLocalPlayback)
        XCTAssertEqual(request.title, "start")
        XCTAssertEqual(restored.currentWork?.title, "end")
        restored.confirmLocalPlayback(request)
        XCTAssertFalse(restored.controlGlancebar)
        XCTAssertEqual(restored.currentWork?.title, "start")
        restored.player.pause()
    }

    @MainActor
    func testMacTransportStaysRemoteWhenStatusIsUnavailable() async throws {
        let suite = "otr.destination.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: dir)
            MockGlancebarURLProtocol.handler = nil
        }
        defaults.set("https://fixture.example", forKey: "otr.homeServerURL")
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockGlancebarURLProtocol.self]
        let session = URLSession(configuration: config)
        let engine = RadioEngine(defaults: defaults, homeSession: session, offlineStore: OfflineMediaStore(rootURL: dir))
        let commands = ["toggle", "next", "prev", "like", "dislike"]
        let replies = Dictionary(uniqueKeysWithValues: commands.map { ($0, expectation(description: $0)) })
        MockGlancebarURLProtocol.handler = { req in
            let url = try XCTUnwrap(req.url)
            guard url.host == "fixture.example" else { throw URLError(.notConnectedToInternet) }
            XCTAssertEqual(url.path, "/api/glancebar/cmd")
            let body = try JSONDecoder().decode([String: String].self, from: Self.requestBodyData(req))
            let reply = try XCTUnwrap(body["cmd"].flatMap { replies[$0] })
            reply.fulfill()
            return (HTTPURLResponse(url: url, statusCode: 503, httpVersion: nil, headerFields: nil)!, Data())
        }
        let before = engine.currentWork
        engine.controlGlancebar = true
        engine.togglePlay()
        engine.skipNext()
        engine.skipPrevious()
        engine.toggleGlancebarLike()
        engine.dislikeGlancebarTrack()
        engine.seek(to: 23)
        await fulfillment(of: Array(replies.values), timeout: 5)
        XCTAssertTrue(engine.controlGlancebar)
        XCTAssertFalse(engine.isPlaying)
        XCTAssertNil(engine.player.currentItem)
        XCTAssertEqual(engine.currentWork?.workId, before?.workId)
        XCTAssertEqual(engine.elapsedSec, 0)
    }

    @MainActor
    func testFailedOfflineStationStopsAndClearRemovesPack() async throws {
        let suite = "otr.failed.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: dir)
        }
        let store = OfflineMediaStore(rootURL: dir, maxAudioBytes: 128)
        let tracks = (1...2).map { RadioWork(workId: "broken\($0)", title: "Broken \($0)", creator: "Fixture", year: 2026, kind: "audio", summary: "", streamUrl: "https://example.invalid/file") }
        let lens = try XCTUnwrap(ManifoldRadioClient.bundledLenses.first)
        let pack = SavedRadioStation(lens: lens, tracks: tracks, server: nil)
        try store.saveStations([pack])
        for track in tracks { XCTAssertNotNil(store.saveAudio(Data(repeating: 0x33, count: 48), for: track)) }
        var spare = tracks[0]
        spare.workId = "spare"
        XCTAssertNotNil(store.saveAudio(Data(repeating: 0, count: 16), for: spare))
        var incidental = tracks[0]
        incidental.workId = "another"
        XCTAssertNil(store.saveAudio(Data(repeating: 0x45, count: 80), for: incidental))
        XCTAssertTrue(store.isAudioCached(spare))
        let engine = RadioEngine(defaults: defaults, offlineStore: store)
        engine.playSavedStation(pack)
        for _ in 0..<100 {
            if !engine.isPlaying { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertFalse(engine.isPlaying)
        XCTAssertEqual(engine.currentWork?.workId, tracks.last?.workId)
        engine.clearOfflineCache()
        XCTAssertTrue(store.loadStations().isEmpty)
        XCTAssertNil(engine.savedStationID)
    }

    private func decodeToEnd(_ item: AVPlayerItem) async throws -> Int {
        let tracks = try await item.asset.loadTracks(withMediaType: .audio)
        let track = try XCTUnwrap(tracks.first)
        let reader = try AVAssetReader(asset: item.asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [AVFormatIDKey: kAudioFormatLinearPCM])
        reader.add(output)
        XCTAssertTrue(reader.startReading())
        var frames = 0
        while let sample = output.copyNextSampleBuffer() {
            frames += CMSampleBufferGetNumSamples(sample)
        }
        XCTAssertEqual(reader.status, .completed, reader.error?.localizedDescription ?? "Decoder did not reach EOF")
        return frames
    }

    private static func requestBodyData(_ req: URLRequest) -> Data {
        if let data = req.httpBody { return data }
        guard let stream = req.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var out = Data()
        var buf = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let count = stream.read(&buf, maxLength: buf.count)
            if count <= 0 { break }
            out.append(buf, count: count)
        }
        return out
    }
}

private final class MockGlancebarURLProtocol: URLProtocol {
    static var handler: ((URLRequest) throws -> (HTTPURLResponse, Data))?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let handler = Self.handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        do {
            let (resp, data) = try handler(request)
            client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}
