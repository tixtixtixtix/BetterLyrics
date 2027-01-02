import DroppyKit
import SwiftUI

/// A short, silent sample. Its clock is independent of the player's playback and seeking.
struct SettingsLyricsPreview: View {
    @ObservedObject var droplet: BetterLyricsDroplet
    let tab: BetterLyricsSettingsTab
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var sample = LyricsPlaybackModel()
    @State private var stageClock = LyricsStageClock()
    @State private var replay = false

    private static let duration = 3.6
    private static let stillTime = 2.65
    @State private var watch = UUID()
    @State private var excerpt = fallback
    @State private var revision = -1

    // Text from John Newton's public-domain hymn. All preview timings are
    // illustrative, including for plain lyrics without word timestamps.
    private static let fallback = makeLine("Amazing grace", backing: "How sweet the sound")
    private static let fallbackTranslation = "Gracia sublime (Qué dulce el sonido)"
    @State private var excerptTranslation: String? = fallbackTranslation

    private static func makeLine(_ text: String, backing: String?) -> LyricLine {
        let words = text.split(whereSeparator: \.isWhitespace)
        let step = 1.1 / Double(max(1, words.count - 1))
        let spans = words.enumerated().map { index, word in
            let last = index == words.count - 1
            return LyricSpan(start: Double(index) * step, end: last ? duration : Double(index + 1) * step,
                             text: String(word), trailingSpace: !last)
        }
        return LyricLine(id: -1, start: 0, end: duration, text: text, spans: spans,
                         background: backing.map { BackgroundVocal(start: 1.4, end: duration, text: $0, spans: []) })
    }

    private func updateExcerpt(_ lyrics: LyricsState) {
        // Prefer a short line with backing vocals so both text controls are visible.
        let lines = lyrics.lines.prefix(80).filter { !$0.text.isEmpty && $0.text.count <= 32 && !$0.isBackgroundOnly }
        let chosen = lines.first { $0.background != nil } ?? lines.first ?? lyrics.lines.first
        var next = Self.fallback
        var nextTr: String? = Self.fallbackTranslation
        if let chosen {
            let text = chosen.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty {
                let backing = chosen.background?.text
                next = Self.makeLine(String(text.prefix(36)), backing: backing.map { String($0.prefix(36)) })
                if let liveTr = droplet.controller.song.translations[chosen.id], !liveTr.isEmpty {
                    nextTr = String(liveTr.prefix(48))
                } else {
                    nextTr = Self.fallbackTranslation
                }
            }
        }
        guard next != excerpt || nextTr != excerptTranslation else { return }
        replay = false
        excerpt = next
        excerptTranslation = nextTr
        // The layout and glyph caches survive closing the pane. Use the track's
        // revision, not a counter that starts over every time Settings opens.
        revision = -2 - droplet.controller.song.lyricsRevision - droplet.controller.song.translationRevision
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
            // Reserve room for lead + optional translation + largest backing text so dragging sliders never jumps.
            .frame(height: ceil(fontSize * (droplet.translationConfig.enabled ? 3.5 : 2.5)) + LyricsLayout.bgTopGap + (droplet.translationConfig.enabled ? LyricsLayout.translationTopGap : 0))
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
        .onChange(of: droplet.controller.song.translations) { _, _ in
            updateExcerpt(droplet.controller.song.lyrics)
        }
        .onChange(of: excerpt, initial: true) { _, line in
            sample.lyrics = .loaded([line], synced: true)
        }
        .onChange(of: StageClockTrigger(song: sample, isOpen: true), initial: true) { old, next in
            stageClock.sync(song: sample, isOpen: true, animateBacking: !reduceMotion && next.continuesPlayback(from: old))
        }
        .onChange(of: droplet.wordWaveConfig, initial: true) { _, config in
            sample.wordWaveConfig = config
        }
        .onChange(of: droplet.translationConfig, initial: true) { _, config in
            sample.translationConfig = config
        }
        .onChange(of: droplet.revealsBackingVocals, initial: true) { _, enabled in
            sample.revealsBackingVocals = enabled
        }
        .onChange(of: droplet.wordByWordLyrics, initial: true) { _, enabled in
            sample.wordByWordEnabled = enabled
        }
        .onChange(of: reduceMotion) { _, reduced in
            if reduced { replay = false }
        }
        .task(id: replay) {
            sample.move(to: replay ? 0 : Self.stillTime, notify: true)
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
            stageClock.cancel()
        }
    }

    @ViewBuilder
    private func sampleLine(width: CGFloat) -> some View {
        let weight = droplet.lyricFontWeight
        let trConfig = droplet.translationConfig
        let previewTrText = trConfig.enabled ? (excerptTranslation ?? Self.fallbackTranslation) : nil
        let previewTranslations: [Int: String] = previewTrText.map { [excerpt.id: $0] } ?? [:]
        let longest = [
            (excerpt.text, fontSize, weight.nsFontWeight),
            (excerpt.background?.text ?? "", max(9, fontSize * droplet.bgLyricFontScale), weight.bgNSFontWeight),
            (previewTrText ?? "", max(9, fontSize * trConfig.fontScale), trConfig.fontWeight.nsFontWeight),
        ].map { text, size, fontWeight in
            (text as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: size, weight: fontWeight)]).width
        }.max() ?? 0
        let fit = min(1, max(1, width - 4) / max(1, longest))
        let layout = LyricsLayout.cached(
            for: [excerpt], revision: revision, width: width + 2 * LyricsLayout.horizontalPadding,
            fontScale: max(9, floor(fontSize * fit)) / LyricsLayout.fontSize,
            bgScale: droplet.bgLyricFontScale, weight: weight,
            translations: previewTranslations,
            translationRevision: trConfig.enabled ? revision : 0,
            translationScale: trConfig.fontScale,
            translationWeight: trConfig.fontWeight
        )
        if let line = layout.lines.first {
            let shown = sample.revealsBackingVocals ? excerpt.backingVocalStart.map { $0 <= (stageClock.backingThrough ?? -.infinity) } : nil
            LyricRow(
                song: sample, placed: line, lyricsRevision: revision, contentWidth: layout.contentWidth,
                fontSize: layout.fontSize, nsFont: layout.nsFont, bgFontSize: layout.bgFontSize,
                bgNSFont: layout.bgNSFont, translationFontSize: layout.translationFontSize,
                translationFontWeight: trConfig.fontWeight, fontWeight: weight, isCurrent: true, isOpen: true,
                synced: true, backingVocalShown: shown, opacity: 1, blurRadius: 0, inkBase: .white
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
