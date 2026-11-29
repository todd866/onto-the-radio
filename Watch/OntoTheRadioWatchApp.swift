import SwiftUI
import WatchKit

@main
struct OntoTheRadioWatchApp: App {
    @State private var engine = RadioEngine.shared
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage("otr.watch.playOnOpen") private var playOnOpen = true
    @State private var openedOnce = false

    init() {
        // Activated here, not in a view, so a background launch still receives files.
        WatchMirror.shared.start(engine: RadioEngine.shared)
        ComplicationPublisher.shared.start(engine: RadioEngine.shared)
    }

    var body: some Scene {
        WindowGroup {
            #if DEBUG
            if ProcessInfo.processInfo.arguments.contains("-complicationGallery") {
                ComplicationGallery()
            } else if ProcessInfo.processInfo.arguments.contains("-playPreview") {
                // Silent screenshot state: a track loaded, nothing playing.
                WatchPlayView(engine: engine).onAppear {
                    engine.currentWork = engine.works.first { $0.title.count > 20 } ?? engine.works.first
                    engine.durationSec = 185; engine.elapsedSec = 92
                }
            } else {
                WatchRootView(engine: engine)
                    .onOpenURL { engine.handleDeepLink($0) }
            }
            #else
            WatchRootView(engine: engine)
                .onOpenURL { engine.handleDeepLink($0) }
            #endif
        }
        .onChange(of: scenePhase) { _, phase in
            // Opening the app is the request: start music at once, routed to AirPods.
            if phase == .active { WatchMirror.shared.requestSync() }
            guard phase == .active,
                  !ProcessInfo.processInfo.arguments.contains("-complicationGallery") else { return }
            // Opened during a Pace workout with nothing playing: the workout mix, every time.
            if WorkoutSignal.isActive && !engine.isPlaying {
                openedOnce = true
                engine.playWorkoutMix(intensity: WorkoutSignal.intensity)
                return
            }
            guard !openedOnce else { return }
            openedOnce = true
            if playOnOpen && !engine.isPlaying {
                Task { _ = await engine.startDrivePlayback(stationKey: nil) }
            }
        }
    }
}

struct WatchRootView: View {
    @Bindable var engine: RadioEngine

    var body: some View {
        TabView {
            WatchPlayView(engine: engine)
            NowPlayingView()
                .navigationTitle("Volume")
            WatchStationsView(engine: engine)
            WatchStorageView(engine: engine)
        }
        .tabViewStyle(.verticalPage)
    }
}

/// The first page, laid out like the system Now Playing: cover and names, a progress line with
/// times, then like / play / next. Nothing sits behind the text.
struct WatchPlayView: View {
    @Bindable var engine: RadioEngine
    private let rust = Color(red: 0.761, green: 0.306, blue: 0.133)

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            // During a Pace workout, playing something else: one tap to the workout mix.
            if WorkoutSignal.isActive && engine.mixName == nil {
                Button {
                    engine.playWorkoutMix(intensity: WorkoutSignal.intensity)
                } label: {
                    Label("Workout mix", systemImage: "figure.strengthtraining.traditional")
                        .font(.system(size: 15, weight: .semibold))
                        .frame(maxWidth: .infinity)
                }
                .tint(rust)
                .accessibilityHint("Plays energetic songs from this watch")
            }
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 8) {
                    cover
                    VStack(alignment: .leading, spacing: 0) {
                        Text(engine.currentWork == nil ? "Onto the Radio" : (engine.mixName ?? engine.activeLens?.name ?? "Onto the Radio"))
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(rust)
                            .lineLimit(1)
                        Text(engine.currentWork?.creator ?? copyLine)
                            .font(.system(size: 14))
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                            .minimumScaleFactor(0.8)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                if let work = engine.currentWork {
                    Text(work.title)
                        .font(.system(size: 17, weight: .semibold))
                        .lineLimit(2)
                        .minimumScaleFactor(0.75)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .accessibilityElement(children: .combine)

            if engine.currentWork != nil {
                VStack(spacing: 1) {
                    GeometryReader { geo in
                        let f = min(1, max(0, engine.elapsedSec / max(engine.durationSec, 1)))
                        ZStack(alignment: .leading) {
                            Capsule().fill(Color.white.opacity(0.2))
                            Capsule().fill(rust).frame(width: geo.size.width * f)
                        }
                    }
                    .frame(height: 4)
                    .accessibilityLabel("Track position")
                    HStack {
                        Text(clock(engine.elapsedSec))
                        Spacer()
                        Text("-" + clock(max(0, engine.durationSec - engine.elapsedSec)))
                    }
                    .font(.system(size: 11).monospacedDigit())
                    .foregroundStyle(.secondary)
                }
            }

            if let notice = engine.playbackNotice {
                Text(notice).font(.system(size: 12)).foregroundStyle(.orange).lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 0)

            HStack {
                Button {
                    if let w = engine.currentWork { engine.toggleLike(w) }
                } label: {
                    Image(systemName: isLiked ? "heart.fill" : "heart")
                        .font(.system(size: 20))
                        .foregroundStyle(isLiked ? rust : .primary)
                        .frame(width: 44, height: 44)
                }
                .buttonStyle(.plain)
                .disabled(engine.currentWork == nil)
                .accessibilityLabel(isLiked ? "Unlike" : "Like")

                Spacer()

                Button {
                    if engine.isPlaying || engine.currentWork != nil && engine.elapsedSec > 0 {
                        engine.togglePlay()
                    } else {
                        Task { _ = await engine.startDrivePlayback(stationKey: nil) }
                    }
                } label: {
                    Image(systemName: engine.isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 26))
                        .foregroundStyle(.white)
                        .frame(width: 60, height: 60)
                        .background(Circle().fill(rust))
                }
                .buttonStyle(.plain)
                .accessibilityLabel(engine.isPlaying ? "Pause" : "Play")

                Spacer()

                Button { engine.skipNext() } label: {
                    Image(systemName: "forward.fill")
                        .font(.system(size: 20))
                        .frame(width: 44, height: 44)
                }
                .buttonStyle(.plain)
                .disabled(engine.currentWork == nil)
                .accessibilityLabel("Next track")
            }
        }
        .padding(.horizontal, 2)
    }

    @ViewBuilder
    private var cover: some View {
        if let work = engine.currentWork {
            // Home art lives on the tailnet; the watch shows the copy the phone sent.
            let local = engine.offlineStore.localArtURL(for: work)
            RadioCoverArt(
                seed: work.workId,
                colorOverride: work.colorHex,
                artURL: local ?? (work.workId.hasPrefix("home:") ? nil : work.artUrl.flatMap(URL.init(string:))),
                localArtData: work.localArtData,
                energy: work.energy ?? 0.35,
                size: 40,
                cornerRadius: 6
            )
            .frame(width: 40, height: 40)
        } else {
            RoundedRectangle(cornerRadius: 8).fill(rust.opacity(0.25))
                .overlay(Image(systemName: "radio.fill").font(.system(size: 18)).foregroundStyle(rust))
                .frame(width: 40, height: 40)
        }
    }

    /// While the phone is still copying: "12 of 165 copied from iPhone".
    private var copyLine: String {
        let held = engine.offlineTrackCount
        let expected = WatchMirror.shared.expectedTrackCount
        if expected > held { return "\(held) of \(expected) songs copied from iPhone" }
        return held == 0 ? "Open Onto on your iPhone to copy music" : "\(held) songs on watch"
    }

    private var isLiked: Bool {
        engine.currentWork.map { engine.likedIDs.contains($0.workId) } ?? false
    }

    private func clock(_ s: Double) -> String {
        let t = Int(s.rounded())
        return String(format: "%d:%02d", t / 60, t % 60)
    }
}

/// Stations the watch can play by itself: saved stations it holds, all its music, open radio.
struct WatchStationsView: View {
    @Bindable var engine: RadioEngine

    var body: some View {
        List {
            let onWatch = engine.availableSavedStations.filter { $0.tracks.contains(where: engine.isOfflinePlayable) }
            if !engine.offlineWorks.isEmpty {
                Section("On this watch") {
                    Button {
                        if let w = engine.offlineWorks.randomElement() { engine.playFromOfflineLibrary(w) }
                    } label: {
                        row("Shuffle all", detail: "\(engine.offlineWorks.count) tracks")
                    }
                    ForEach(onWatch) { station in
                        Button {
                            engine.playSavedStation(station, startAt: station.tracks.filter(engine.isOfflinePlayable).randomElement())
                        } label: {
                            row(station.lens.name, detail: "\(station.tracks.filter(engine.isOfflinePlayable).count) tracks")
                        }
                    }
                }
            }
            Section("Open radio") {
                ForEach(engine.allLenses.filter { $0.source != .home }) { lens in
                    Button { engine.selectLens(lens) } label: {
                        row(lens.name, detail: engine.isOffline ? "Needs a connection" : "Streams")
                    }
                }
            }
        }
        .navigationTitle("Stations")
    }

    private func row(_ title: String, detail: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(title).font(.body)
            Text(detail).font(.caption2).foregroundStyle(.secondary)
        }
    }
}

/// What the watch holds, how it got there, and the one setting.
struct WatchStorageView: View {
    @Bindable var engine: RadioEngine
    @AppStorage("otr.watch.playOnOpen") private var playOnOpen = true

    var body: some View {
        List {
            Section("On this watch") {
                LabeledContent("Songs", value: WatchMirror.shared.expectedTrackCount > engine.offlineTrackCount ? "\(engine.offlineTrackCount) of \(WatchMirror.shared.expectedTrackCount)" : "\(engine.offlineTrackCount)")
                LabeledContent("Space", value: ByteCountFormatter.string(fromByteCount: engine.offlineBytes, countStyle: .file))
                if !WatchMirror.shared.status.isEmpty {
                    Text(WatchMirror.shared.status).font(.caption2).foregroundStyle(.secondary)
                }
                Text("Your iPhone copies its offline music here when the two are near each other.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            Section {
                Toggle("Play when opened", isOn: $playOnOpen)
            }
        }
        .navigationTitle("Storage")
    }
}
