import DroppyKit
import SwiftUI

/// A short, silent sample. Its clock is independent of the player's playback and seeking.
struct SettingsLyricsPreview: View {
    @ObservedObject var droplet: BetterLyricsDroplet
    let tab: BetterLyricsSettingsTab
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var sample = LyricsPlaybackModel()
    @State private var replay = false

    private static let duration = 3.6
    private static let stillTime = 2.65
    @State private var watch = UUID()
    @State private var excerpt = fallback
    @State private var revision = -1

    // Text from John Newton's public-domain hymn. All preview timings are
    // illustrative, including for plain lyrics without word timestamps.
    private static let fallback = makeLine("Amazing grace", backing: "How sweet the sound")

    private static func makeLine(_ text: String, backing: String?) -> LyricLine {
        let words = text.split(whereSeparator: \.isWhitespace)
        let step = 1.1 / Double(max(1, words.count - 1))
        let spans = words.enumerated().map { index, word in
            let last = index == words.count - 1
            return LyricSpan(start: Double(index) * step, end: last ? duration : Double(index + 1) * step,
                             text: String(word), trailingSpace: !last)
        }
        return LyricLine(id: -1, start: 0, end: duration, text: text, spans: spans,
                         background: backing.map { BackgroundVocal(start: 0, end: duration, text: $0, spans: []) })
    }

    private func updateExcerpt(_ lyrics: LyricsState) {
        // Prefer a short line with backing vocals so both text controls are visible.
        let lines = lyrics.lines.prefix(80).filter { !$0.text.isEmpty && $0.text.count <= 32 && !$0.isBackgroundOnly }
        let chosen = lines.first { $0.background != nil } ?? lines.first ?? lyrics.lines.first
        var next = Self.fallback
        if let chosen {
            let text = chosen.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty {
                let backing = chosen.background?.text
                next = Self.makeLine(String(text.prefix(36)), backing: backing.map { String($0.prefix(36)) })
            }
        }
        guard next != excerpt else { return }
        replay = false
        excerpt = next
        // The layout and glyph caches survive closing the pane. Use the track's
        // revision, not a counter that starts over every time Settings opens.
        revision = -2 - droplet.controller.song.lyricsRevision
    }

    private var fontSize: CGFloat {
        switch tab {
        case .popOut: droplet.popOutLyricFontSize
        case .miniPlayer: droplet.miniPlayerLyricFontSize
        default: LyricsLayout.fontSize
        }
    }

    var body: some View {
        let dots = droplet.instrumentalDotsConfig
        VStack(alignment: .leading, spacing: DroppySpacing.sm) {
            HStack(spacing: DroppySpacing.md) {
                InstrumentalProgressDotsView(
                    song: sample,
                    interlude: InstrumentalInterlude(upcomingLineIndex: 0, start: 0, end: Self.duration, alignment: .leading),
                    config: dots, inkBase: .white, isOpen: true
                )
                .padding(.leading, dots.leadingPadding)
                .padding(.vertical, dots.verticalPadding)
                .accessibilityHidden(true)
                Spacer(minLength: 0)
                if !reduceMotion {
                    Button {
                        replay.toggle()
                    } label: {
                        Label(replay ? "Stop" : "Preview", systemImage: replay ? "stop.fill" : "play.fill")
                    }
                    .dropletSettingsButton(compact: true)
                    .accessibilityLabel(replay ? "Stop lyric preview" : "Preview lyric effects")
                    .help("Preview the effects without changing playback.")
                }
            }
            .frame(minHeight: DroppySpacing.xxl)
            GeometryReader { proxy in
                sampleLine(width: proxy.size.width)
            }
            // Reserve room for the largest backing text so dragging its slider never moves the control.
            .frame(height: ceil(fontSize * 2.5) + LyricsLayout.bgTopGap)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(verbatim: excerpt.text))
        }
        .padding(.horizontal, DroppySpacing.xl)
        .padding(.vertical, DroppySpacing.lg)
        .background { backdrop }
        .clipShape(RoundedRectangle(cornerRadius: DroppyRadius.large, style: .continuous))
        .environment(\.colorScheme, .dark)
        .onAppear {
            droplet.controller.registerVisibleSurface(watch, isShelfWidget: false, needsArtwork: true)
        }
        .onChange(of: droplet.controller.song.lyrics, initial: true) { _, lyrics in
            updateExcerpt(lyrics)
        }
        .onChange(of: droplet.wordWaveConfig, initial: true) { _, config in
            sample.wordWaveConfig = config
        }
        .onChange(of: reduceMotion) { _, reduced in
            if reduced { replay = false }
        }
        .task(id: replay) {
            sample.move(to: replay ? 0 : Self.stillTime)
            sample.isPlaying = replay
            guard replay else { return }
            do {
                try await Task.sleep(for: .seconds(Self.duration))
                replay = false
            } catch { /* Switching tabs or stopping cancels this replay. */ }
        }
        .onDisappear {
            droplet.controller.unregisterVisibleSurface(watch, isShelfWidget: false)
            replay = false
            sample.isPlaying = false
        }
    }

    @ViewBuilder
    private func sampleLine(width: CGFloat) -> some View {
        let weight = droplet.lyricFontWeight
        let longest = [excerpt.text, excerpt.background?.text ?? ""].map {
            ($0 as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: fontSize, weight: weight.nsFontWeight)]).width
        }.max() ?? 0
        let fit = min(1, max(1, width - 4) / max(1, longest))
        let layout = LyricsLayout.cached(
            for: [excerpt], revision: revision, width: width + 2 * LyricsLayout.horizontalPadding,
            fontScale: max(9, floor(fontSize * fit)) / LyricsLayout.fontSize, bgScale: droplet.bgLyricFontScale, weight: weight
        )
        if let line = layout.lines.first {
            LyricRow(
                song: sample, placed: line, lyricsRevision: revision, contentWidth: layout.contentWidth,
                fontSize: layout.fontSize, nsFont: layout.nsFont, bgFontSize: layout.bgFontSize,
                bgNSFont: layout.bgNSFont, fontWeight: weight, isCurrent: true, isOpen: true,
                synced: true, opacity: 1, blurRadius: 0, inkBase: .white
            )
        }
    }

    private var backdrop: some View {
        let mini = tab == .miniPlayer
        let song = droplet.controller.song
        return WaveformColorBackdropView(
            primaryColor: song.artworkAccentColor, secondaryColor: song.artworkSecondaryColor,
            saturation: mini ? droplet.miniPlayerBgSaturation : 1.0,
            darkness: mini ? droplet.miniPlayerBgDarkness : 0.35
        )
        .overlay(Color.black.opacity(0.28))
        .overlay {
            if mini {
                AppleWidgetGlassRimOverlay(
                    cornerRadius: DroppyRadius.large, isLightBackdrop: false,
                    intensity: droplet.miniPlayerRimIntensity
                )
            }
        }
    }
}
