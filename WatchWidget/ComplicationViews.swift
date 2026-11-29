import SwiftUI
import UIKit
import WidgetKit

struct RadioEntry: TimelineEntry {
    let date: Date
    let snap: ComplicationSnapshot
    let art: UIImage?
    var relevance: TimelineEntryRelevance? {
        TimelineEntryRelevance(score: snap.isLive(at: date) ? 100 : 1)
    }

    var live: Bool { snap.isLive(at: date) }
}

private let rust = Color(red: 0.761, green: 0.306, blue: 0.133)

struct RadioComplicationView: View {
    @Environment(\.widgetFamily) private var envFamily
    @Environment(\.widgetRenderingMode) private var envRenderingMode
    let entry: RadioEntry
    /// Set only by the in-app render gallery; the widget reads the real values from the environment.
    var familyOverride: WidgetFamily? = nil
    var fullColorOverride: Bool? = nil
    private var family: WidgetFamily { familyOverride ?? envFamily }
    private var renderingMode: WidgetRenderingMode {
        fullColorOverride.map { $0 ? .fullColor : .accented } ?? envRenderingMode
    }

    private var snap: ComplicationSnapshot { entry.snap }
    private var idleDetail: String {
        snap.offlineTracks > 0 ? "\(snap.offlineTracks) on watch · tap to play" : "Tap to play"
    }

    var body: some View {
        switch family {
        case .accessoryRectangular: rectangular
        case .accessoryCorner: corner
        case .accessoryInline: inline
        default: circular
        }
    }

    // MARK: rectangular — art, title, artist, live progress bar

    private var rectangular: some View {
        HStack(spacing: 7) {
            artTile(size: 40)
            VStack(alignment: .leading, spacing: 1) {
                if let title = snap.title {
                    Text(snap.isPlaying ? (snap.station ?? "Onto the Radio") : "Paused")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(rust)
                        .widgetAccentable()
                        .lineLimit(1)
                    Text(title).font(.system(size: 15, weight: .semibold)).lineLimit(1)
                    Text(snap.artist ?? "").font(.system(size: 13)).foregroundStyle(.secondary).lineLimit(1)
                    if entry.live, let s = snap.trackStart, let e = snap.trackEnd {
                        ProgressView(timerInterval: s...e, countsDown: false) { EmptyView() } currentValueLabel: { EmptyView() }
                            .progressViewStyle(.linear)
                            .tint(rust)
                            .widgetAccentable()
                    }
                } else {
                    Text("Onto the Radio").font(.system(size: 15, weight: .semibold)).widgetAccentable()
                    Text(idleDetail).font(.system(size: 13)).foregroundStyle(.secondary).lineLimit(2)
                }
            }
            Spacer(minLength: 0)
        }
    }

    @ViewBuilder
    private func artTile(size: CGFloat) -> some View {
        if let art = entry.art, renderingMode == .fullColor {
            Image(uiImage: art).resizable().scaledToFill()
                .frame(width: size, height: size)
                .clipShape(RoundedRectangle(cornerRadius: 6))
        } else if let art = entry.art {
            Image(uiImage: art).resizable().widgetAccentedRenderingMode(.desaturated).scaledToFill()
                .frame(width: size, height: size)
                .clipShape(RoundedRectangle(cornerRadius: 6))
        } else {
            ZStack {
                RoundedRectangle(cornerRadius: 6).fill(rust.opacity(0.25))
                Image(systemName: snap.isPlaying ? "waveform" : "radio.fill")
                    .font(.system(size: size * 0.45, weight: .semibold))
                    .foregroundStyle(rust)
                    .widgetAccentable()
            }
            .frame(width: size, height: size)
        }
    }

    // MARK: circular — progress ring around a play-state glyph

    private var circular: some View {
        ZStack {
            AccessoryWidgetBackground()
            if entry.live, let s = snap.trackStart, let e = snap.trackEnd {
                ProgressView(timerInterval: s...e, countsDown: false) { EmptyView() } currentValueLabel: {
                    glyph(size: 17)
                }
                .progressViewStyle(.circular)
                .tint(rust)
                .widgetAccentable()
            } else {
                glyph(size: 19)
            }
        }
    }

    private func glyph(size: CGFloat) -> some View {
        Image(systemName: entry.live ? "waveform" : (snap.title != nil ? "pause.fill" : "radio.fill"))
            .font(.system(size: size, weight: .semibold))
            .foregroundStyle(rust)
            .widgetAccentable()
    }

    // MARK: corner — glyph with the progress gauge or title curved along the bezel

    @ViewBuilder
    private var corner: some View {
        if entry.live, let s = snap.trackStart, let e = snap.trackEnd {
            glyph(size: 20)
                .widgetLabel {
                    ProgressView(timerInterval: s...e, countsDown: false) { EmptyView() } currentValueLabel: { EmptyView() }
                        .tint(rust)
                }
        } else {
            glyph(size: 20)
                .widgetLabel(snap.offlineTracks > 0 ? "\(snap.offlineTracks) tracks" : "Radio")
        }
    }

    // MARK: inline — one line of text

    private var inline: some View {
        Group {
            if entry.live, let t = snap.title {
                Label(t, systemImage: "waveform")
            } else if snap.offlineTracks > 0 {
                Label("Radio · \(snap.offlineTracks) on watch", systemImage: "radio.fill")
            } else {
                Label("Onto the Radio", systemImage: "radio.fill")
            }
        }
    }
}

