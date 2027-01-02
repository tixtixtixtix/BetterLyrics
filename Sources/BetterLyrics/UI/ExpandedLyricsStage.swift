import AppKit
import CoreImage
import CoreText
import Observation
import QuartzCore
import SwiftUI

/// Stable lyric ink that never flashes on glass appearance changes and adapts to both
/// Droppy's shelf foreground ink and light/dark pop-out window appearance.
struct LyricInk: ShapeStyle {
    let base: Color?
    let opacity: Double

    init(base: Color? = nil, opacity: Double) {
        self.base = base
        self.opacity = opacity
    }

    func resolve(in environment: EnvironmentValues) -> Color {
        let resolvedBase = base ?? (environment.colorScheme == .dark ? Color.white : Color.black)
        return resolvedBase.opacity(opacity)
    }
}

private let backingVocalAnimation = Animation.easeOut(duration: 0.30)

private struct LyricsCursor: Equatable {
    let focus: Int
    let interludeUpcoming: Int?
    let isOpen: Bool
    let width: CGFloat
    let height: CGFloat
    let lyricsRevision: Int
    let translationRevision: Int
    let fontWeightRaw: Int
    let fontSizeBucket: Int
    let bgScaleBucket: Int
    let translationScaleBucket: Int
    let translationWeightRaw: Int
    let dotsSlotHeightBucket: Int
    let seekRevision: Int
    let usesBackingReveal: Bool
    let targetOffset: CGFloat
}

struct StageClockTrigger: Equatable {
    let isOpen: Bool
    let isPlaying: Bool
    let playbackRate: Double
    let length: Double
    let lyricsRevision: Int
    let seekRevision: Int
    let clockRevision: Int
    let revealsBackingVocals: Bool

    @MainActor init(song: LyricsPlaybackModel, isOpen: Bool) {
        self.isOpen = isOpen
        isPlaying = isOpen && song.clockRunning
        playbackRate = isOpen ? song.playbackRate : 1
        length = isOpen ? song.length : 0
        lyricsRevision = song.lyricsRevision
        seekRevision = song.seekRevision
        clockRevision = isOpen ? song.clockRevision : 0
        revealsBackingVocals = song.revealsBackingVocals
    }

    func continuesPlayback(from old: Self) -> Bool {
        isOpen && old.isOpen && isPlaying && old.isPlaying && revealsBackingVocals && old.revealsBackingVocals
            && lyricsRevision == old.lyricsRevision && seekRevision == old.seekRevision
    }
}

/// Event-driven scheduler that wakes `ExpandedLyricsStage` ONLY on exact lyric line start/end
/// boundaries (typically once every 2–5 seconds) instead of polling SwiftUI at 10 Hz.
@MainActor
@Observable
final class LyricsStageClock {
    var activeSet: Set<Int> = []
    var focus: Int = 0
    var interlude: InstrumentalInterlude?
    var backingThrough: Double?
    var hasSynced = false
    @ObservationIgnored private var backingStarts: [Double] = []
    @ObservationIgnored private var backingRevision: Int?

    @ObservationIgnored private var wakeItem: DispatchWorkItem?
    @ObservationIgnored private var scheduledGeneration = 0
    @ObservationIgnored private var needsResyncOnAppear = false
    @ObservationIgnored private var activeDriverID: UUID?

    func sync(song: LyricsPlaybackModel, isOpen: Bool, animateBacking: Bool = false, driverID: UUID? = nil) {
        if let driverID { activeDriverID = driverID }
        cancel()
        needsResyncOnAppear = false
        if !hasSynced { hasSynced = true }
        guard case .loaded(let lines, true, _) = song.lyrics, !lines.isEmpty else {
            if !activeSet.isEmpty { activeSet = [] }
            if focus != 0 { focus = 0 }
            if interlude != nil { interlude = nil }
            if backingThrough != nil { backingThrough = nil }
            return
        }

        let pos = song.position(at: .now)
        let nextActive = song.lyrics.activeIndices(at: pos)
        let nextFocus = song.lyrics.focusIndex(at: pos) ?? 0
        let nextInterlude = song.lyrics.instrumentalInterlude(at: pos)
        if activeSet != nextActive { activeSet = nextActive }
        if focus != nextFocus { focus = nextFocus }
        if interlude != nextInterlude { interlude = nextInterlude }

        var nextBacking: Double?
        if song.revealsBackingVocals {
            if backingRevision != song.lyricsRevision {
                backingStarts = lines.compactMap(\.backingVocalStart).filter(\.isFinite).sorted()
                backingRevision = song.lyricsRevision
            }
            var lo = 0, hi = backingStarts.count
            while lo < hi {
                let mid = (lo + hi) / 2
                if backingStarts[mid] <= pos { lo = mid + 1 } else { hi = mid }
            }
            let through = lo > 0 ? backingStarts[lo - 1] : nil
            if backingThrough != through {
                let advancing = through.map { $0 > (backingThrough ?? -.infinity) } ?? false
                withAnimation(animateBacking && advancing && !LyricsMotion.isReduced ? backingVocalAnimation : nil) {
                    backingThrough = through
                }
            }
            if lo < backingStarts.count { nextBacking = backingStarts[lo] }
        } else if backingThrough != nil {
            backingThrough = nil
        }

        guard isOpen, song.clockRunning, song.length <= 0 || pos < song.length else { return }
        let nextLine = song.lyrics.nextTransitionTime(after: pos)
        let nextTime = min(nextLine ?? .infinity, nextBacking ?? .infinity)
        guard nextTime.isFinite, song.length <= 0 || nextTime <= song.length else { return }

        let rate = max(0.25, song.playbackRate)
        // Schedule slightly past the boundary (+12 ms) so the wake-up always lands on the new state.
        let delay = max(0.015, min(30.0, ((nextTime - pos) / rate) + 0.012))
        scheduledGeneration &+= 1
        let gen = scheduledGeneration
        let item = DispatchWorkItem { [weak self, weak song] in
            guard let self, let song, self.scheduledGeneration == gen else { return }
            self.sync(song: song, isOpen: isOpen, animateBacking: song.isPlaying, driverID: driverID)
        }
        wakeItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }

    func cancel() {
        scheduledGeneration &+= 1
        wakeItem?.cancel()
        wakeItem = nil
    }

    func suspend(driverID: UUID? = nil) {
        if let driverID, let activeDriverID, activeDriverID != driverID { return }
        cancel()
        needsResyncOnAppear = true
    }

    func resumeIfSuspended(song: LyricsPlaybackModel, isOpen: Bool, driverID: UUID) {
        guard needsResyncOnAppear || activeDriverID != driverID else { return }
        sync(song: song, isOpen: isOpen, driverID: driverID)
    }
}

/// A drift correction should reschedule the next boundary, not rebuild the
/// entire viewport. Active word masks observe their own playback anchor.
private struct StageClockDriver: View {
    let song: LyricsPlaybackModel
    let isOpen: Bool
    let clock: LyricsStageClock
    @State private var driverID = UUID()

    var body: some View {
        Color.clear
            .onAppear {
                clock.resumeIfSuspended(song: song, isOpen: isOpen, driverID: driverID)
            }
            .onChange(of: StageClockTrigger(song: song, isOpen: isOpen), initial: true) { old, next in
                clock.sync(song: song, isOpen: isOpen, animateBacking: next.continuesPlayback(from: old), driverID: driverID)
            }
            .onDisappear { clock.suspend(driverID: driverID) }
    }
}

/// Virtualized expanded multi-line lyrics viewport powered by precomputed AppKit metrics (`LyricsLayout`):
/// renders only the ~7–10 lines inside the viewport, snaps instantly without animation on open/song-change/resize,
/// springs cleanly only on focus transitions, and runs word-by-word sweeps 100% on the GPU via CoreAnimation.
struct ExpandedLyricsStage: View {
    let song: LyricsPlaybackModel
    let browseState: LyricsBrowseState
    let geometryState: LyricsStageGeometryState
    let interactionFeedback: LyricsInteractionFeedback
    let isOpen: Bool
    let viewportSize: CGSize
    let inkBase: Color?
    let fontScale: CGFloat
    let onRetry: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var stageClock = LyricsStageClock()
    @State private var displayOffset: CGFloat?
    @State private var previousOffset: CGFloat?
    @State private var isTrackingLive = false

    private var stageWidth: CGFloat { max(80, viewportSize.width) }
    private var stageHeight: CGFloat { max(40, viewportSize.height) }
    /// Preserves the ~0.42 focus anchor ratio normally, centering slightly more when resized into
    /// a compact Dock-side strip so the active lyric stays framed vertically.
    private var anchorY: CGFloat { stageHeight * (stageHeight < 100 ? 0.48 : 0.42) }
    private var edgeFadeHeight: CGFloat {
        if stageHeight < 70 { return min(5, stageHeight * 0.09) }
        if stageHeight < 95 { return min(8, stageHeight * 0.10) }
        if stageHeight < 140 { return min(14, stageHeight * 0.11) }
        return min(24, stageHeight * 0.16)
    }

    private func snapOffset(_ value: CGFloat, tracking: Bool) {
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            previousOffset = value
            displayOffset = value
            isTrackingLive = tracking
        }
    }

    var body: some View {
        // Use a real container (`ZStack`), not `Group`, so `.background { StageClockDriver(...) }`
        // mounts once instead of being distributed onto each `switch song.lyrics` branch (where
        // an animated `.loading` -> `.loaded` crossfade would run the dying branch's `.onDisappear`
        // 0.34 s later and cancel the shared `stageClock` wake timer).
        ZStack(alignment: .topLeading) {
            if !song.hasTrack {
                let _ = geometryState.clear()
                VStack(spacing: 6) {
                    Image(systemName: "quote.bubble")
                        .font(.system(size: 20, weight: .medium))
                        .foregroundStyle(LyricInk(base: inkBase, opacity: 0.34))
                    Text("Play a song to see lyrics")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(LyricInk(base: inkBase, opacity: 0.48))
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                switch song.lyrics {
                case .idle, .loading:
                    let _ = geometryState.clear()
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.small)
                        Text("Loading lyrics…")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(LyricInk(base: inkBase, opacity: 0.5))
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                case .unavailable:
                    let _ = geometryState.clear()
                    VStack(spacing: 6) {
                        Text("No lyrics available")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(LyricInk(base: inkBase, opacity: 0.45))
                        Button("Retry") { onRetry() }
                            .buttonStyle(.plain)
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(LyricInk(base: inkBase, opacity: 0.55))
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                case .loaded(let lines, let synced, let credit):
                    loadedStage(lines: lines, synced: synced, credit: credit, lyricsRevision: song.lyricsRevision)
                }
            }
        }
        .frame(width: stageWidth, height: stageHeight, alignment: .topLeading)
        .background {
            StageClockDriver(song: song, isOpen: isOpen, clock: stageClock)
                .onChange(of: song.lyricsRevision) { _, _ in browseState.resetLyricsBrowse(animated: false) }
        }
    }

    @ViewBuilder
    private func loadedStage(lines: [LyricLine], synced: Bool, credit: LyricsCredit?, lyricsRevision: Int) -> some View {
        let weight = song.lyricFontWeight
        let bgScale = song.bgLyricFontScale
        let trConfig = song.translationConfig
        let activeTranslations: [Int: String] = trConfig.enabled ? song.translations : [:]
        let activeTrRevision: Int = (trConfig.enabled && !activeTranslations.isEmpty) ? song.translationRevision : 0
        let dotsConfig = song.instrumentalDotsConfig
        let effectiveFontScale = fontScale
        let layout = LyricsLayout.cached(
            for: lines,
            revision: lyricsRevision,
            width: stageWidth,
            fontScale: effectiveFontScale,
            bgScale: bgScale,
            weight: weight,
            translations: activeTranslations,
            translationRevision: activeTrRevision,
            translationScale: trConfig.fontScale,
            translationWeight: trConfig.fontWeight
        )
        let usePlusLighterLyrics = (inkBase == .white) || (inkBase == nil && colorScheme == .dark)
        let currentAnchorY = anchorY
        let currentHeight = stageHeight
        let currentWidth = stageWidth
        let fadeHeight = edgeFadeHeight
        let creditFooterExtra: CGFloat = credit != nil ? 44 : 0
        let usesBackingReveal = synced && song.revealsBackingVocals
        // Always read `stageClock`'s observable properties unconditionally when synced so SwiftUI
        // registers observation on the very first render even before `StageClockDriver` runs its
        // initial `sync(...)` (short-circuiting on `hasSynced` would skip tracking).
        let clockHasSynced = synced ? stageClock.hasSynced : false
        let clockActiveSet = synced ? stageClock.activeSet : []
        let clockFocus = synced ? stageClock.focus : 0
        let clockInterlude = synced ? stageClock.interlude : nil
        let clockBackingThrough = usesBackingReveal ? stageClock.backingThrough : nil

        let backingThrough = clockHasSynced ? clockBackingThrough : song.position(at: .now)
        let backing = usesBackingReveal ? layout.backingVocalLayout(through: backingThrough) : BackingVocalLayout()
        let creditContentY = (layout.lines.last.map { $0.originY + $0.height } ?? LyricsLayout.topPadding)
            - backing.removedHeight + 22

        let activeSet: Set<Int> = synced
            ? (clockHasSynced ? clockActiveSet : song.lyrics.activeIndices(at: song.position(at: .now)))
            : []
        let rawFocus: Int = synced
            ? (clockHasSynced ? clockFocus : (song.lyrics.focusIndex(at: song.position(at: .now)) ?? 0))
            : 0
        let activeInterlude: InstrumentalInterlude? = synced
            ? (clockHasSynced ? clockInterlude : song.lyrics.instrumentalInterlude(at: song.position(at: .now)))
            : nil
        let focus = synced ? min(rawFocus, max(0, layout.lines.count - 1)) : 0
        let dotsRowH: CGFloat = max(10, (dotsConfig.maxDotSize * (1.0 + CGFloat(dotsConfig.pulseIntensity)) + dotsConfig.verticalPadding * 2).rounded())
        let interludeShiftStep: CGFloat = dotsRowH + LyricsLayout.lineGap
        let targetOffset: CGFloat = {
            guard synced, !layout.lines.isEmpty else { return LyricsLayout.topPadding }
            if let activeInterlude, activeInterlude.upcomingLineIndex < layout.lines.count {
                let idx = activeInterlude.upcomingLineIndex
                let dotsMidY = layout.lines[idx].originY - backing.shift(before: idx) + dotsRowH * 0.5
                return currentAnchorY - dotsMidY
            }
            let placed = layout.lines[focus]
            // Anchor the lead + always-visible translation, not the changing backing vocal slot below them.
            let anchorHeight: CGFloat = {
                guard usesBackingReveal else { return placed.height }
                if let main = placed.main {
                    return placed.translation.map { $0.originY + $0.height } ?? main.height
                }
                return max(0, placed.height - backing.hiddenHeight(at: focus))
            }()
            return currentAnchorY - (placed.originY - backing.shift(before: focus) + anchorHeight * 0.5)
        }()
        let baseOffset = (isOpen && isTrackingLive) ? (displayOffset ?? targetOffset) : targetOffset
        let effectiveOffset = baseOffset + browseState.lyricsBrowseOffset
        let prevEffective = (isOpen && isTrackingLive ? (previousOffset ?? baseOffset) : targetOffset) + browseState.lyricsBrowseOffset
        // Include both ends of a short scroll spring plus a few rows of
        // overscan. Large jumps snap below, so never mount the intervening song.
        let overscan = max(80, layout.fontSize * 4)
        let visible = layout.visibleRange(
            minY: -max(effectiveOffset, prevEffective) - overscan,
            maxY: -min(effectiveOffset, prevEffective) + currentHeight + overscan,
            backing: backing
        )
        let _ = geometryState.update(
            lines: lines,
            synced: synced,
            layout: layout,
            baseOffset: baseOffset,
            viewportSize: CGSize(width: currentWidth, height: currentHeight),
            extraFooterHeight: creditFooterExtra + (activeInterlude != nil ? interludeShiftStep : 0),
            interludeUpcomingIndex: activeInterlude?.upcomingLineIndex,
            interludeSlotHeight: activeInterlude != nil ? interludeShiftStep : 0,
            backing: backing
        )
        let firstActive = activeSet.min()
        let canSeek = synced && song.canSeek
        let browsing = browseState.isBrowsingLyrics
        let hoveredID = interactionFeedback.hoveredLineID
        let pressedID = interactionFeedback.pressedLineID
        let creditShift: CGFloat = activeInterlude != nil ? interludeShiftStep : 0
        let creditScreenY = creditContentY + creditShift + effectiveOffset
        let showCredit = credit != nil && creditScreenY >= -48 && creditScreenY <= currentHeight + 80
        let cursor = LyricsCursor(
            focus: focus,
            interludeUpcoming: activeInterlude?.upcomingLineIndex,
            isOpen: isOpen,
            width: currentWidth.rounded(),
            height: currentHeight.rounded(),
            lyricsRevision: lyricsRevision,
            translationRevision: activeTrRevision,
            fontWeightRaw: weight.rawValue,
            fontSizeBucket: Int((effectiveFontScale * 1000).rounded()),
            bgScaleBucket: Int((bgScale * 100).rounded()),
            translationScaleBucket: Int((trConfig.fontScale * 100).rounded()),
            translationWeightRaw: trConfig.fontWeight.rawValue,
            dotsSlotHeightBucket: Int(dotsRowH.rounded()),
            seekRevision: song.seekRevision,
            usesBackingReveal: usesBackingReveal,
            targetOffset: targetOffset
        )

        ZStack(alignment: .topLeading) {
            if let activeInterlude, activeInterlude.upcomingLineIndex < layout.lines.count {
                let idx = activeInterlude.upcomingLineIndex
                let dotsY = layout.lines[idx].originY - backing.shift(before: idx)
                InstrumentalProgressDotsView(
                    song: song,
                    interlude: activeInterlude,
                    config: dotsConfig,
                    inkBase: inkBase,
                    isOpen: isOpen
                )
                .padding(.leading, activeInterlude.alignment == .leading ? dotsConfig.leadingPadding : 0)
                .padding(.trailing, activeInterlude.alignment == .trailing ? dotsConfig.leadingPadding : 0)
                .frame(width: layout.contentWidth, height: dotsRowH, alignment: activeInterlude.alignment == .trailing ? .trailing : .leading)
                .offset(x: LyricsLayout.horizontalPadding, y: dotsY)
                .transition(.opacity)
            }

            ForEach(visible.clamped(to: lines.indices), id: \.self) { idx in
                let line = lines[idx]
                let placed = layout.lines[idx]
                let isCurrent = activeSet.contains(line.id)
                let isHovered = canSeek && hoveredID == line.id
                let isPressed = canSeek && pressedID == line.id
                let isPast: Bool = {
                    if let firstActive { return line.id < firstActive }
                    if let activeInterlude { return line.id < activeInterlude.upcomingLineIndex }
                    return false
                }()
                let distance: Int = {
                    if isCurrent { return 0 }
                    if let firstActive {
                        if activeSet.count == 1 { return abs(line.id - firstActive) }
                        return activeSet.reduce(Int.max) { min($0, abs(line.id - $1)) }
                    }
                    if let activeInterlude {
                        return line.id >= activeInterlude.upcomingLineIndex
                            ? (line.id - activeInterlude.upcomingLineIndex + 1)
                            : (activeInterlude.upcomingLineIndex - line.id)
                    }
                    return abs(line.id - focus)
                }()
                let interludeShiftY: CGFloat = (activeInterlude.map { idx >= $0.upcomingLineIndex } ?? false) ? interludeShiftStep : 0
                let hiddenHeight = backing.hiddenHeight(at: idx)
                let baseRowY = placed.originY - backing.shift(before: idx)
                let yPos = baseRowY + interludeShiftY + effectiveOffset
                let inViewport = yPos + max(0, placed.height - hiddenHeight) >= -20 && yPos <= currentHeight + 20
                let blurRadius: CGFloat = (!isOpen || !synced || isCurrent || isHovered || isPressed || browsing || !inViewport)
                    ? 0
                    : min(3.4, 0.85 + CGFloat(distance) * 0.85)
                let baseOpacity: Double = !synced
                    ? 0.86
                    : browsing
                        ? (isCurrent ? 0.96 : 0.62)
                        : isCurrent
                            ? 0.96
                            : isPast
                                ? max(0.16, 0.28 - Double(distance) * 0.04)
                                : max(0.24, 0.42 - Double(distance) * 0.06)
                let opacity: Double = isPressed
                    ? max(baseOpacity, 0.82) * 0.84
                    : isHovered
                        ? max(baseOpacity, 0.78)
                        : baseOpacity

                LyricRow(
                    song: song,
                    placed: placed,
                    lyricsRevision: lyricsRevision,
                    contentWidth: layout.contentWidth,
                    fontSize: layout.fontSize,
                    nsFont: layout.nsFont,
                    bgFontSize: layout.bgFontSize,
                    bgNSFont: layout.bgNSFont,
                    translationFontSize: layout.translationFontSize,
                    translationFontWeight: trConfig.fontWeight,
                    fontWeight: weight,
                    isCurrent: isCurrent,
                    isOpen: isOpen,
                    synced: synced,
                    backingVocalShown: usesBackingReveal ? hiddenHeight == 0 : nil,
                    opacity: opacity,
                    blurRadius: blurRadius,
                    inkBase: inkBase
                )
                .offset(x: LyricsLayout.horizontalPadding, y: baseRowY)
                .animation(LyricsMotion.isReduced ? .easeOut(duration: 0.14) : .spring(response: 0.44, dampingFraction: 0.88)) { content in
                    content.offset(y: interludeShiftY)
                }
            }

            if showCredit, let credit {
                Text(credit.displayLine)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(LyricInk(base: inkBase, opacity: browseState.isBrowsingLyrics ? 0.48 : 0.34))
                    .lineLimit(2)
                    .frame(width: layout.contentWidth, alignment: .leading)
                    .offset(x: LyricsLayout.horizontalPadding, y: creditContentY + creditShift)
            }
        }
        .animation(LyricsMotion.isReduced ? .easeOut(duration: 0.16) : .spring(response: 0.38, dampingFraction: 0.86), value: activeInterlude != nil)
        .frame(width: currentWidth, height: currentHeight, alignment: .topLeading)
        // One shared scroll transform, independent of each line's backing-vocal reveal.
        .offset(y: effectiveOffset)
        .clipped()
        .mask {
            VStack(spacing: 0) {
                LinearGradient(colors: [.clear, .black], startPoint: .top, endPoint: .bottom)
                    .frame(height: fadeHeight)
                Rectangle()
                LinearGradient(colors: [.black, .clear], startPoint: .top, endPoint: .bottom)
                    .frame(height: fadeHeight)
            }
        }
        .blendMode(usePlusLighterLyrics ? .plusLighter : .normal)
        .onAppear {
            snapOffset(targetOffset, tracking: isOpen)
        }
        .onChange(of: cursor) { old, next in
            let nextOffset = next.targetOffset
            if old.lyricsRevision != next.lyricsRevision {
                browseState.resetLyricsBrowse(animated: false)
                snapOffset(nextOffset, tracking: next.isOpen)
            } else if !next.isOpen {
                snapOffset(nextOffset, tracking: false)
            } else if !old.isOpen || old.width != next.width || old.height != next.height || old.fontWeightRaw != next.fontWeightRaw || old.fontSizeBucket != next.fontSizeBucket || old.bgScaleBucket != next.bgScaleBucket || old.translationScaleBucket != next.translationScaleBucket || old.translationWeightRaw != next.translationWeightRaw || old.dotsSlotHeightBucket != next.dotsSlotHeightBucket || old.usesBackingReveal != next.usesBackingReveal || !isTrackingLive || LyricsMotion.isReduced {
                snapOffset(nextOffset, tracking: true)
            } else if synced, abs((displayOffset ?? nextOffset) - nextOffset) > max(180, next.height) {
                snapOffset(nextOffset, tracking: true)
            } else if synced, abs((displayOffset ?? nextOffset) - nextOffset) > 0.5 {
                let focusChanged = old.focus != next.focus || old.interludeUpcoming != next.interludeUpcoming
                let translationsArrived = old.translationRevision != next.translationRevision
                previousOffset = displayOffset ?? nextOffset
                let animation: Animation? = focusChanged ? .spring(response: 0.44, dampingFraction: 0.88)
                    : translationsArrived ? .easeOut(duration: 0.24)
                    : old.seekRevision == next.seekRevision && song.isPlaying ? backingVocalAnimation : nil
                withAnimation(animation) {
                    displayOffset = nextOffset
                }
            }
        }
    }
}

struct LyricRow: View {
    let song: LyricsPlaybackModel
    let placed: PlacedLine
    let lyricsRevision: Int
    let contentWidth: CGFloat
    let fontSize: CGFloat
    let nsFont: NSFont
    let bgFontSize: CGFloat
    let bgNSFont: NSFont
    let translationFontSize: CGFloat
    let translationFontWeight: LyricFontWeightOption
    let fontWeight: LyricFontWeightOption
    let isCurrent: Bool
    let isOpen: Bool
    let synced: Bool
    /// nil preserves the normal, always-visible backing vocal layout.
    let backingVocalShown: Bool?
    let opacity: Double
    let blurRadius: CGFloat
    let inkBase: Color?

    private var frameAlignment: Alignment { placed.alignment == .trailing ? .trailing : .leading }
    private var textAlignment: TextAlignment { placed.alignment == .trailing ? .trailing : .leading }
    private var transitionAnim: Animation { LyricsMotion.isReduced ? .easeOut(duration: 0.14) : .easeOut(duration: 0.36) }

    var body: some View {
        if song.lowPowerOptions.contains(.sharpLyrics) {
            row
        } else {
            // Scope the blur transition strictly to `.blur(radius:)` so it never hijacks
            // the row's scroll spring or shifts child translations relative to `WordSyncedBlockView`.
            row.animation(transitionAnim) { content in
                content.blur(radius: blurRadius)
            }
        }
    }

    private var usesSentenceHighlight: Bool {
        !song.wordByWordEnabled || song.lowPowerOptions.contains(.sentenceLyrics)
    }

    private var row: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let main = placed.main {
                if synced, !usesSentenceHighlight, !main.spans.isEmpty {
                    WordSyncedBlockView(
                        song: song,
                        block: main,
                        lineID: placed.id,
                        isBackground: false,
                        lyricsRevision: lyricsRevision,
                        contentWidth: contentWidth,
                        isCurrent: isCurrent,
                        isOpen: isOpen,
                        fontSize: fontSize,
                        nsFont: nsFont,
                        tracking: LyricsLayout.tracking,
                        litOpacity: 0.98,
                        dimOpacity: 0.34,
                        inkBase: inkBase,
                        inactiveOpacity: opacity
                    )
                } else {
                    Text(main.wrappedText)
                        .font(.system(size: fontSize, weight: fontWeight.swiftUIWeight))
                        .tracking(LyricsLayout.tracking)
                        .lineSpacing(LyricsLayout.rowGap)
                        .foregroundStyle(LyricInk(base: inkBase, opacity: 1.0))
                        .multilineTextAlignment(textAlignment)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(width: contentWidth, alignment: frameAlignment)
                        .animation(transitionAnim) { content in
                            content.opacity(opacity)
                        }
                        .modifier(sentenceLift(main))
                }
            }

            // On lead lines (`placed.main != nil`), translation sits directly beneath the lead lyric and is
            // ALWAYS visible—never clipped or slid by the "Reveal backing vocals" setting.
            if placed.main != nil, let tr = placed.translation {
                translationRow(tr)
                    .padding(.top, LyricsLayout.translationTopGap)
            }

            if let bg = placed.background {
                let gap = placed.main == nil ? 0 : LyricsLayout.bgTopGap
                if let shown = backingVocalShown {
                    // For mixed lines, collapse ONLY the backing vocal below `main + translation`.
                    // For backing-only lines (`placed.main == nil`), hide/reveal the whole row together.
                    let bgOnlyTrExtra: CGFloat = (placed.main == nil)
                        ? (placed.translation.map { LyricsLayout.translationTopGap + $0.height } ?? 0)
                        : 0
                    let slotHeight = gap + bg.height + bgOnlyTrExtra
                    VStack(alignment: .leading, spacing: 0) {
                        backingVocal(bg)
                            .frame(height: bg.height, alignment: .top)
                        if placed.main == nil, let tr = placed.translation {
                            translationRow(tr)
                                .padding(.top, LyricsLayout.translationTopGap)
                        }
                    }
                    .padding(.top, gap)
                    .offset(y: shown ? 0 : -slotHeight)
                    .frame(height: shown ? slotHeight : 0, alignment: .top)
                    .clipped()
                    .accessibilityHidden(!shown)
                } else {
                    backingVocal(bg).padding(.top, gap)
                    if placed.main == nil, let tr = placed.translation {
                        translationRow(tr)
                            .padding(.top, LyricsLayout.translationTopGap)
                    }
                }
            }
        }
        .frame(width: contentWidth, alignment: frameAlignment)
    }

    @ViewBuilder
    private func translationRow(_ tr: PlacedBlock) -> some View {
        let trOpacity: Double = !synced ? 0.72 : (isCurrent ? 0.80 : (opacity * 0.74))
        Text(tr.wrappedText)
            .font(.system(size: translationFontSize, weight: translationFontWeight.swiftUIWeight))
            .tracking(LyricsLayout.translationTracking)
            .lineSpacing(LyricsLayout.translationRowGap)
            .foregroundStyle(LyricInk(base: inkBase, opacity: 1.0))
            .multilineTextAlignment(textAlignment)
            .fixedSize(horizontal: false, vertical: true)
            .frame(width: contentWidth, alignment: frameAlignment)
            .animation(transitionAnim) { content in
                content.opacity(trOpacity)
            }
    }

    @ViewBuilder
    private func backingVocal(_ bg: PlacedBlock) -> some View {
        let litAlpha = placed.isBackgroundOnly ? 0.84 : 0.78
        let bgInactive = opacity * (placed.isBackgroundOnly ? 0.86 : 0.76)
        if synced, !usesSentenceHighlight, !bg.spans.isEmpty {
            WordSyncedBlockView(
                song: song,
                block: bg,
                lineID: placed.id,
                isBackground: true,
                lyricsRevision: lyricsRevision,
                contentWidth: contentWidth,
                isCurrent: isCurrent,
                isOpen: isOpen,
                fontSize: bgFontSize,
                nsFont: bgNSFont,
                tracking: LyricsLayout.bgTracking,
                litOpacity: litAlpha,
                dimOpacity: 0.25,
                inkBase: inkBase,
                inactiveOpacity: bgInactive
            )
        } else {
            Text(bg.wrappedText)
                .font(.system(size: bgFontSize, weight: fontWeight.bgSwiftUIWeight))
                .tracking(LyricsLayout.bgTracking)
                .lineSpacing(LyricsLayout.bgRowGap)
                .foregroundStyle(LyricInk(base: inkBase, opacity: 1.0))
                .multilineTextAlignment(textAlignment)
                .fixedSize(horizontal: false, vertical: true)
                .frame(width: contentWidth, alignment: frameAlignment)
                .animation(transitionAnim) { content in
                    content.opacity(bgInactive)
                }
                .modifier(sentenceLift(bg))
        }
    }

    private func sentenceLift(_ block: PlacedBlock) -> SentenceLyricLift {
        let inactive = SentenceLyricLift(height: 0, glow: .clear, showsGlow: false, isActive: false)
        guard synced, usesSentenceHighlight, !LyricsMotion.isReduced else { return inactive }
        let wave = song.renderedWordWaveConfig
        guard wave.enabled, block.spans.contains(where: { $0.span.end - $0.span.start >= wave.minDuration }) else {
            return inactive
        }
        return SentenceLyricLift(
            height: wave.waveHeight,
            glow: (inkBase ?? .white).opacity(wave.glowIntensity / LyricWordWaveConfig.maxGlow),
            showsGlow: wave.glowIntensity > 0.005,
            isActive: isCurrent && isOpen && song.isPlaying
        )
    }
}

/// Keep a single lift on held lines without animating a layer for every letter.
private struct SentenceLyricLift: ViewModifier {
    let height: CGFloat
    let glow: Color
    let showsGlow: Bool
    let isActive: Bool

    func body(content: Content) -> some View {
        if height > 0 || showsGlow {
            content.keyframeAnimator(initialValue: CGFloat.zero, trigger: isActive) { view, pulse in
                if showsGlow {
                    view.offset(y: isActive ? -height * pulse : 0)
                        .shadow(color: glow.opacity(isActive ? pulse : 0), radius: 4)
                } else {
                    view.offset(y: isActive ? -height * pulse : 0)
                }
            } keyframes: { _ in
                CubicKeyframe(CGFloat(1), duration: 0.20)
                CubicKeyframe(CGFloat.zero, duration: 0.38)
            }
        } else {
            content
        }
    }
}

// MARK: - Pure-GPU CoreAnimation Word-Synced Block Renderer

/// Bounded LRU cache of pre-rasterized word-synced glyph bitmaps so CoreText runs ONCE per lyric block
/// (when the block first enters the viewport) instead of thousands of times per second inside a 120 Hz Canvas.
@MainActor
private enum LyricGlyphBitmapCache {
    static let imagePad: CGFloat = 3
    private static let maxEntries = 64

    struct Key: Hashable {
        let lyricsRevision: Int
        let lineID: Int
        let isBackground: Bool
        let widthBucket: Int
        let fontBucket: Int
        let fontDescriptorHash: Int
        let scaleBucket: Int
        let colorKey: UInt32
        let excludedMask: UInt64
    }

    struct Entry {
        let image: CGImage
        let logicalSize: CGSize
        let scale: CGFloat
    }

    private static var order: [Key] = []
    private static var storage: [Key: Entry] = [:]

    static func exclusionSignature(_ indices: Set<Int>) -> UInt64 {
        guard !indices.isEmpty else { return 0 }
        var hash: UInt64 = 1469598103934665603
        for idx in indices.sorted() {
            hash ^= UInt64(idx &+ 1)
            hash = hash &* 1099511628211
        }
        return hash == 0 ? 1 : hash
    }

    static func image(
        for block: PlacedBlock,
        lyricsRevision: Int,
        lineID: Int,
        isBackground: Bool,
        contentWidth: CGFloat,
        nsFont: NSFont,
        tracking: CGFloat,
        nsColor: NSColor,
        colorKey: UInt32,
        scale: CGFloat,
        excludedSpanIndices: Set<Int> = []
    ) -> Entry? {
        let clampedScale = max(1.0, min(3.0, scale))
        let excludedMask = exclusionSignature(excludedSpanIndices)
        let key = Key(
            lyricsRevision: lyricsRevision,
            lineID: lineID,
            isBackground: isBackground,
            widthBucket: Int(contentWidth.rounded()),
            fontBucket: Int((nsFont.pointSize * 10).rounded()),
            fontDescriptorHash: nsFont.fontDescriptor.hash,
            scaleBucket: Int((clampedScale * 100).rounded()),
            colorKey: colorKey,
            excludedMask: excludedMask
        )
        if let hit = storage[key] { return hit }

        let logicalW = ceil(contentWidth) + imagePad * 2
        let logicalH = ceil(block.height) + imagePad * 2
        let pxW = max(1, Int(ceil(logicalW * clampedScale)))
        let pxH = max(1, Int(ceil(logicalH * clampedScale)))

        let bitmapInfo = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        guard let ctx = CGContext(
            data: nil,
            width: pxW,
            height: pxH,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: bitmapInfo
        ) else {
            return nil
        }

        ctx.setShouldAntialias(true)
        ctx.setAllowsFontSmoothing(true)
        ctx.setShouldSmoothFonts(false)
        ctx.translateBy(x: 0, y: CGFloat(pxH))
        ctx.scaleBy(x: clampedScale, y: -clampedScale)

        let nsCtx = NSGraphicsContext(cgContext: ctx, flipped: true)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = nsCtx

        let attrs: [NSAttributedString.Key: Any] = [
            .font: nsFont,
            .kern: tracking,
            .foregroundColor: nsColor.withAlphaComponent(1.0)
        ]
        for (spanIdx, item) in block.spans.enumerated() where !excludedSpanIndices.contains(spanIdx) {
            (item.span.text as NSString).draw(
                at: NSPoint(x: item.x + imagePad, y: item.y + imagePad),
                withAttributes: attrs
            )
        }

        NSGraphicsContext.restoreGraphicsState()

        guard let cgImage = ctx.makeImage() else { return nil }
        let entry = Entry(image: cgImage, logicalSize: CGSize(width: logicalW, height: logicalH), scale: clampedScale)

        if order.count >= maxEntries, let oldest = order.first {
            order.removeFirst()
            storage.removeValue(forKey: oldest)
        }
        order.append(key)
        storage[key] = entry
        return entry
    }
}

/// Bounded LRU cache of pre-rasterized belted word glyph bitmaps (for exact-kerning per-character
/// wave slicing) and pure `CIGaussianBlur` per-character aura bitmaps. Normal lines allocate 0 entries
/// and belted playback runs 100% on the GPU via CoreAnimation keyframes (~0% CPU).
@MainActor
private enum LyricWordGlowBitmapCache {
    static let glyphPad: CGFloat = 4
    private static let maxWordEntries = 32
    private static let maxCharGlowEntries = 180
    private nonisolated static let glowQueue = DispatchQueue(label: "better-lyrics.glyph-glow", qos: .userInitiated)
    // These tiny buffers don't need a GPU dispatch and synchronous readback for every glyph.
    private nonisolated static let ciContext = CIContext(options: [.useSoftwareRenderer: true])

    struct WordKey: Hashable {
        let lyricsRevision: Int
        let lineID: Int
        let isBackground: Bool
        let wordIndex: Int
        let widthBucket: Int
        let fontBucket: Int
        let fontDescriptorHash: Int
        let scaleBucket: Int
        let colorKey: UInt32
    }

    struct CharGlowKey: Hashable {
        let wordKey: WordKey
        let charIndex: Int
    }

    struct Entry {
        let image: CGImage
        let logicalSize: CGSize
        let pad: CGFloat
        let scale: CGFloat
    }

    private static var wordOrder: [WordKey] = []
    private static var wordStorage: [WordKey: Entry] = [:]
    private static var charGlowOrder: [CharGlowKey] = []
    private static var charGlowStorage: [CharGlowKey: CGImage] = [:]

    static func wordGlyphImage(
        for spans: [PlacedSpan],
        boundingRect: CGRect,
        lyricsRevision: Int,
        lineID: Int,
        isBackground: Bool,
        wordIndex: Int,
        contentWidth: CGFloat,
        nsFont: NSFont,
        tracking: CGFloat,
        nsColor: NSColor,
        colorKey: UInt32,
        scale: CGFloat
    ) -> (key: WordKey, entry: Entry)? {
        let clampedScale = max(1.0, min(3.0, scale))
        let key = WordKey(
            lyricsRevision: lyricsRevision,
            lineID: lineID,
            isBackground: isBackground,
            wordIndex: wordIndex,
            widthBucket: Int(contentWidth.rounded()),
            fontBucket: Int((nsFont.pointSize * 10).rounded()),
            fontDescriptorHash: nsFont.fontDescriptor.hash,
            scaleBucket: Int((clampedScale * 100).rounded()),
            colorKey: colorKey
        )
        if let hit = wordStorage[key] { return (key, hit) }

        let pad = glyphPad
        let logicalW = ceil(boundingRect.width) + pad * 2
        let logicalH = ceil(boundingRect.height) + pad * 2
        let pxW = max(1, Int(ceil(logicalW * clampedScale)))
        let pxH = max(1, Int(ceil(logicalH * clampedScale)))

        let bitmapInfo = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        guard let ctx = CGContext(
            data: nil,
            width: pxW,
            height: pxH,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: bitmapInfo
        ) else {
            return nil
        }

        ctx.setShouldAntialias(true)
        ctx.setAllowsFontSmoothing(true)
        ctx.setShouldSmoothFonts(false)
        ctx.translateBy(x: 0, y: CGFloat(pxH))
        ctx.scaleBy(x: clampedScale, y: -clampedScale)

        let nsCtx = NSGraphicsContext(cgContext: ctx, flipped: true)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = nsCtx

        let attrs: [NSAttributedString.Key: Any] = [
            .font: nsFont,
            .kern: tracking,
            .foregroundColor: nsColor.withAlphaComponent(1.0)
        ]
        for item in spans {
            (item.span.text as NSString).draw(
                at: NSPoint(x: (item.x - boundingRect.minX) + pad, y: (item.y - boundingRect.minY) + pad),
                withAttributes: attrs
            )
        }
        NSGraphicsContext.restoreGraphicsState()

        guard let cgImage = ctx.makeImage() else { return nil }
        let entry = Entry(image: cgImage, logicalSize: CGSize(width: logicalW, height: logicalH), pad: pad, scale: clampedScale)

        if wordOrder.count >= maxWordEntries, let oldest = wordOrder.first {
            wordOrder.removeFirst()
            wordStorage.removeValue(forKey: oldest)
        }
        wordOrder.append(key)
        wordStorage[key] = entry
        return (key, entry)
    }

    struct GlowGeometry: Sendable {
        let crop: CGRect
        let bounds: CGRect
        let blurSigma: CGFloat
        let padPx: CGFloat
        let scale: CGFloat

        var pad: CGFloat { padPx / scale }
        var size: CGSize { CGSize(width: bounds.width / scale, height: bounds.height / scale) }
    }

    static func glowGeometry(for word: Entry, minX: CGFloat, width: CGFloat, fontSize: CGFloat) -> GlowGeometry {
        let scale = word.scale
        let cropX = max(0, min(word.image.width - 1, Int((minX * scale).rounded())))
        let cropMaxX = max(cropX + 1, min(word.image.width, Int(((minX + width) * scale).rounded())))
        let crop = CGRect(x: cropX, y: 0, width: cropMaxX - cropX, height: word.image.height)
        let sigma = min(7.8, max(4.4, fontSize * 0.28))
        let padPx = ceil((ceil(sigma * 3.4) + 4) * scale)
        let bounds = CGRect(x: 0, y: 0, width: crop.width + padPx * 2, height: crop.height + padPx * 2)
        return GlowGeometry(crop: crop, bounds: bounds, blurSigma: sigma * scale, padPx: padPx, scale: scale)
    }

    private static var pendingGlows: [CharGlowKey: [@MainActor (CGImage) -> Void]] = [:]

    /// Install cached glows immediately, but never wait for a cold blur in an AppKit view update.
    static func loadGlow(for key: CharGlowKey, image: CGImage, geometry: GlowGeometry, apply: @escaping @MainActor (CGImage) -> Void) {
        if let hit = charGlowStorage[key] {
            apply(hit)
            return
        }
        if pendingGlows[key] != nil {
            pendingGlows[key]?.append(apply)
            return
        }
        pendingGlows[key] = [apply]
        glowQueue.async {
            let result = autoreleasepool { renderGlow(image: image, geometry: geometry) }
            DispatchQueue.main.async {
                let callbacks = pendingGlows.removeValue(forKey: key) ?? []
                guard let result else { return }
                if charGlowOrder.count >= maxCharGlowEntries, let oldest = charGlowOrder.first {
                    charGlowOrder.removeFirst()
                    charGlowStorage.removeValue(forKey: oldest)
                }
                charGlowOrder.append(key)
                charGlowStorage[key] = result
                for apply in callbacks { apply(result) }
            }
        }
    }

    private nonisolated static func renderGlow(image: CGImage, geometry: GlowGeometry) -> CGImage? {
        guard let cropped = image.cropping(to: geometry.crop) else { return nil }
        let shifted = CIImage(cgImage: cropped)
            .transformed(by: CGAffineTransform(translationX: geometry.padPx, y: geometry.padPx))
        // Give the cached blur headroom for gain above 100%. CALayer opacity
        // alone clips at one, so animate a normalized fraction of this halo.
        let gain = CGFloat(LyricWordWaveConfig.maxGlow)
        let blurredCI = shifted
            .applyingGaussianBlur(sigma: Double(geometry.blurSigma))
            .applyingFilter("CIColorMatrix", parameters: [
                "inputAVector": CIVector(x: 0, y: 0, z: 0, w: gain)
            ])
            .cropped(to: geometry.bounds)
        return ciContext.createCGImage(blurredCI, from: geometry.bounds)
    }
}

/// Stable single-view word-synced block backed by GPU CoreAnimation layers (`CALayer` + per-phrase
/// `CAGradientLayer` mask + `CAKeyframeAnimation` on `position.x`):
/// - Inactive blocks render ONE pre-rasterized `CALayer` with 0% CPU and do not observe playback ticks.
/// - Active blocks commit piecewise-linear `PlacedPhrase` keyframes directly to WindowServer's GPU
///   compositor for 120 fps word sweeps at ~0% CPU in Droppy's process.
private struct WordSyncedBlockView: View {
    let song: LyricsPlaybackModel
    let block: PlacedBlock
    let lineID: Int
    let isBackground: Bool
    let lyricsRevision: Int
    let contentWidth: CGFloat
    let isCurrent: Bool
    let isOpen: Bool
    let fontSize: CGFloat
    let nsFont: NSFont
    let tracking: CGFloat
    let litOpacity: Double
    let dimOpacity: Double
    let inkBase: Color?
    let inactiveOpacity: Double

    @Environment(\.colorScheme) private var scheme
    @Environment(\.self) private var env

    var body: some View {
        let baseColor: Color = inkBase ?? (scheme == .dark ? .white : .black)
        let resolved = baseColor.resolve(in: env)
        let (nsColor, colorKey) = Self.resolveInk(resolved, fallbackDark: scheme == .dark)

        // Inactive rows intentionally skip reading `isPlaying`, `playbackRate`, `seekRevision`, and
        // `clockRevision` so playback ticks/seeks/pauses only update the active lyric block(s).
        let live = isCurrent && isOpen
        let isPlaying = live && song.clockRunning
        let playbackRate = live ? song.playbackRate : 1.0
        let syncToken = live ? (song.seekRevision &* 31 &+ song.clockRevision) : 0
        let wordWaveConfig = song.renderedWordWaveConfig

        WordSyncedBlockRepresentable(
            song: song,
            block: block,
            lineID: lineID,
            isBackground: isBackground,
            lyricsRevision: lyricsRevision,
            contentWidth: contentWidth,
            fontSize: fontSize,
            nsFont: nsFont,
            tracking: tracking,
            litOpacity: litOpacity,
            dimOpacity: dimOpacity,
            inactiveOpacity: inactiveOpacity,
            nsColor: nsColor,
            colorKey: colorKey,
            wordWaveConfig: wordWaveConfig,
            isCurrent: isCurrent,
            isOpen: isOpen,
            isPlaying: isPlaying,
            playbackRate: playbackRate,
            syncToken: syncToken
        )
        .frame(width: contentWidth, height: block.height, alignment: .topLeading)
    }

    private static func resolveInk(_ resolved: Color.Resolved, fallbackDark: Bool) -> (NSColor, UInt32) {
        let cg = resolved.cgColor
        let srgb = cg.converted(to: CGColorSpace(name: CGColorSpace.sRGB)!, intent: .defaultIntent, options: nil) ?? cg
        let comps = srgb.components ?? []
        let r: CGFloat
        let g: CGFloat
        let b: CGFloat
        if comps.count >= 3 {
            r = min(1, max(0, comps[0]))
            g = min(1, max(0, comps[1]))
            b = min(1, max(0, comps[2]))
        } else if comps.count >= 1 {
            let v = min(1, max(0, comps[0]))
            r = v; g = v; b = v
        } else {
            let v: CGFloat = fallbackDark ? 1 : 0
            r = v; g = v; b = v
        }
        let ri = UInt32((r * 255).rounded())
        let gi = UInt32((g * 255).rounded())
        let bi = UInt32((b * 255).rounded())
        let key = (ri << 16) | (gi << 8) | bi
        let ns = NSColor(srgbRed: r, green: g, blue: b, alpha: 1.0)
        return (ns, key)
    }
}

private struct WordSyncedBlockRepresentable: NSViewRepresentable {
    let song: LyricsPlaybackModel
    let block: PlacedBlock
    let lineID: Int
    let isBackground: Bool
    let lyricsRevision: Int
    let contentWidth: CGFloat
    let fontSize: CGFloat
    let nsFont: NSFont
    let tracking: CGFloat
    let litOpacity: Double
    let dimOpacity: Double
    let inactiveOpacity: Double
    let nsColor: NSColor
    let colorKey: UInt32
    let wordWaveConfig: LyricWordWaveConfig
    let isCurrent: Bool
    let isOpen: Bool
    let isPlaying: Bool
    let playbackRate: Double
    let syncToken: Int

    func makeNSView(context: Context) -> WordSyncedBlockNSView {
        let view = WordSyncedBlockNSView(frame: NSRect(origin: .zero, size: CGSize(width: contentWidth, height: block.height)))
        apply(to: view)
        return view
    }

    func updateNSView(_ nsView: WordSyncedBlockNSView, context: Context) {
        apply(to: nsView)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: WordSyncedBlockNSView, context: Context) -> CGSize? {
        CGSize(width: contentWidth, height: block.height)
    }

    private func apply(to view: WordSyncedBlockNSView) {
        view.configure(
            song: song,
            block: block,
            lineID: lineID,
            isBackground: isBackground,
            lyricsRevision: lyricsRevision,
            contentWidth: contentWidth,
            fontSize: fontSize,
            nsFont: nsFont,
            tracking: tracking,
            litOpacity: litOpacity,
            dimOpacity: dimOpacity,
            inactiveOpacity: inactiveOpacity,
            nsColor: nsColor,
            colorKey: colorKey,
            wordWaveConfig: wordWaveConfig,
            isCurrent: isCurrent,
            isOpen: isOpen,
            isPlaying: isPlaying,
            playbackRate: playbackRate,
            syncToken: syncToken
        )
    }
}

private final class WordSyncedBlockNSView: NSView {
    private struct PhraseLayer {
        let phrase: PlacedPhrase
        let clipRect: CGRect
        let clipLayer: CALayer
        let imageLayer: CALayer
        let maskLayer: CALayer
        let maskCenterOffset: CGFloat
        let halfFeather: CGFloat
    }

    private struct BeltedWordSpec {
        let wordIndex: Int
        let spanIndices: [Int]
        let spans: [PlacedSpan]
        let rect: CGRect
        let start: Double
        let end: Double
        let durationGrowth: Double
    }

    private struct BeltedCharSlice {
        let charIndex: Int
        let sliceMinXInBitmap: CGFloat
        let sliceWidth: CGFloat
        let globalMinX: CGFloat
        let charStart: Double
        let charEnd: Double
        let normCenter: Double
    }

    private struct BeltedCharLayer {
        let slice: BeltedCharSlice
        let charRoot: CALayer
        let dimCharLayer: CALayer
        let litCharLayer: CALayer
        let litMaskLayer: CALayer
        let litMaskCenterOffset: CGFloat
        let glowLayer: CALayer?
        let glowMaskLayer: CALayer?
        let glowMaskCenterOffset: CGFloat
        let glowPad: CGFloat
    }

    private struct BeltedWordLayer {
        let spec: BeltedWordSpec
        let halfFeather: CGFloat
        let chars: [BeltedCharLayer]
    }

    private struct BitmapIdentity: Equatable {
        let lyricsRevision: Int
        let lineID: Int
        let isBackground: Bool
        let widthBucket: Int
        let fontBucket: Int
        let fontDescriptorHash: Int
        let scaleBucket: Int
        let colorKey: UInt32
        let excludedMask: UInt64
    }

    private let dimLayer = CALayer()
    private let litContainer = CALayer()
    private let beltedContainer = CALayer()
    private var phraseLayers: [PhraseLayer] = []
    private var beltedWords: [BeltedWordSpec] = []
    private var beltedSpanIndices: Set<Int> = []
    private var beltedWordLayers: [BeltedWordLayer] = []
    private var hasBuiltPhraseLayers = false
    private var hasBuiltBeltedLayers = false

    private var currentBitmapID: BitmapIdentity?
    private var currentEntry: LyricGlyphBitmapCache.Entry?

    private weak var song: LyricsPlaybackModel?
    private var block: PlacedBlock?
    private var lineID = 0
    private var isBackground = false
    private var lyricsRevision = 0
    private var contentWidth: CGFloat = 0
    private var fontSize: CGFloat = LyricsLayout.fontSize
    private var nsFont: NSFont = LyricsLayout.nsFont
    private var tracking: CGFloat = LyricsLayout.tracking
    private var litOpacity: Double = 0.98
    private var dimOpacity: Double = 0.34
    private var inactiveOpacity: Double = 0.3
    private var nsColor: NSColor = .white
    private var colorKey: UInt32 = 0xFFFFFF
    private var wordWaveConfig = LyricWordWaveConfig()

    private var isCurrent = false
    private var isOpen = false
    private var isPlaying = false
    private var playbackRate: Double = 1.0
    private var syncToken = 0

    private var hasConfiguredOnce = false
    private var fadeGeneration = 0

    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layerContentsRedrawPolicy = .never
        ensureRootLayersAttached()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func ensureRootLayersAttached() {
        wantsLayer = true
        guard let root = layer else { return }
        root.isGeometryFlipped = true
        root.masksToBounds = false
        if dimLayer.superlayer !== root {
            dimLayer.masksToBounds = false
            root.addSublayer(dimLayer)
        }
        if litContainer.superlayer !== root {
            litContainer.masksToBounds = false
            litContainer.isHidden = !isCurrent
            litContainer.opacity = isCurrent ? litContainer.opacity : 0
            root.addSublayer(litContainer)
        }
        if beltedContainer.superlayer !== root {
            beltedContainer.masksToBounds = false
            root.addSublayer(beltedContainer)
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        ensureRootLayersAttached()
        guard let block else { return }
        if window == nil {
            removeAllSweepAnimations()
            return
        }
        let scale = resolvedScale()
        let updatedBitmap = ensureGlyphBitmap(for: block, scale: scale)
        if updatedBitmap {
            if hasBuiltPhraseLayers { applyGlyphImageToPhraseLayers() }
            if hasBuiltBeltedLayers { rebuildBeltedWordLayers(scale: scale) }
        }
        if !beltedWords.isEmpty && !hasBuiltBeltedLayers {
            rebuildBeltedWordLayers(scale: scale)
        }
        if isCurrent {
            ensurePhraseLayersBuilt(for: block)
            syncSweepAnimations(for: block)
        }
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        guard let block, window != nil else { return }
        let scale = resolvedScale()
        let updatedBitmap = ensureGlyphBitmap(for: block, scale: scale)
        if updatedBitmap {
            if hasBuiltPhraseLayers { applyGlyphImageToPhraseLayers() }
            if hasBuiltBeltedLayers {
                rebuildBeltedWordLayers(scale: scale)
                if isCurrent { syncSweepAnimations(for: block) }
            }
        }
    }

    func configure(
        song: LyricsPlaybackModel,
        block: PlacedBlock,
        lineID: Int,
        isBackground: Bool,
        lyricsRevision: Int,
        contentWidth: CGFloat,
        fontSize: CGFloat,
        nsFont: NSFont,
        tracking: CGFloat,
        litOpacity: Double,
        dimOpacity: Double,
        inactiveOpacity: Double,
        nsColor: NSColor,
        colorKey: UInt32,
        wordWaveConfig: LyricWordWaveConfig,
        isCurrent: Bool,
        isOpen: Bool,
        isPlaying: Bool,
        playbackRate: Double,
        syncToken: Int
    ) {
        ensureRootLayersAttached()
        // SwiftUI can update every NSView in a scrolling viewport. Do not
        // touch cached glyphs, masks or a running fade for unchanged rows.
        if hasConfiguredOnce, currentEntry != nil, self.song === song,
           self.lyricsRevision == lyricsRevision, self.lineID == lineID, self.isBackground == isBackground,
           self.contentWidth == contentWidth, self.fontSize == fontSize, self.nsFont === nsFont,
           self.tracking == tracking, self.litOpacity == litOpacity, self.dimOpacity == dimOpacity,
           self.inactiveOpacity == inactiveOpacity, self.colorKey == colorKey, self.wordWaveConfig == wordWaveConfig,
           self.isCurrent == isCurrent, self.isOpen == isOpen, self.isPlaying == isPlaying,
           self.playbackRate == playbackRate, self.syncToken == syncToken { return }
        let wasCurrent = self.isCurrent
        let wasOpen = self.isOpen
        let wasPlaying = self.isPlaying
        let oldRate = self.playbackRate
        let oldSyncToken = self.syncToken
        let oldInactiveOpacity = self.inactiveOpacity
        let oldWaveConfig = self.wordWaveConfig
        let oldColorKey = self.colorKey
        let geometryChanged = (self.lyricsRevision != lyricsRevision)
            || (self.lineID != lineID)
            || (self.isBackground != isBackground)
            || (Int(self.contentWidth.rounded()) != Int(contentWidth.rounded()))
            || (Int((self.fontSize * 10).rounded()) != Int((fontSize * 10).rounded()))
            || (self.nsFont !== nsFont && self.nsFont.fontDescriptor.hash != nsFont.fontDescriptor.hash)
        let beltedMembershipChanged = geometryChanged
            || !hasConfiguredOnce
            || (isCurrent && !wasCurrent && !hasBuiltBeltedLayers)
            || (oldWaveConfig.enabled != wordWaveConfig.enabled)
            || abs(oldWaveConfig.minDuration - wordWaveConfig.minDuration) > 0.001
        let glowEnabledChanged = (oldWaveConfig.glowIntensity > 0.005) != (wordWaveConfig.glowIntensity > 0.005)
        let waveParamsChanged = (oldWaveConfig != wordWaveConfig)
        let colorChanged = (oldColorKey != colorKey)

        self.song = song
        self.block = block
        self.lineID = lineID
        self.isBackground = isBackground
        self.lyricsRevision = lyricsRevision
        self.contentWidth = contentWidth
        self.fontSize = fontSize
        self.nsFont = nsFont
        self.tracking = tracking
        self.litOpacity = litOpacity
        self.dimOpacity = dimOpacity
        self.inactiveOpacity = inactiveOpacity
        self.nsColor = nsColor
        self.colorKey = colorKey
        self.wordWaveConfig = wordWaveConfig
        self.isCurrent = isCurrent
        self.isOpen = isOpen
        self.isPlaying = isPlaying
        self.playbackRate = playbackRate
        self.syncToken = syncToken

        if geometryChanged {
            tearDownPhraseLayers()
        }
        if beltedMembershipChanged {
            // Newly mounted inactive rows use the plain bitmap; prepare per-character layers
            // only on activation. Previously active rows keep their layers for the fade-out.
            beltedWords = isCurrent ? Self.extractBeltedWords(from: block, config: wordWaveConfig) : []
            beltedSpanIndices = Set(beltedWords.flatMap(\.spanIndices))
            tearDownBeltedLayers()
        }

        let scale = resolvedScale()
        let bitmapUpdated = ensureGlyphBitmap(for: block, scale: scale)
        if bitmapUpdated && hasBuiltPhraseLayers {
            applyGlyphImageToPhraseLayers()
        }
        if !beltedWords.isEmpty && (!hasBuiltBeltedLayers || bitmapUpdated || colorChanged || glowEnabledChanged) {
            rebuildBeltedWordLayers(scale: scale)
        }

        let animateOpacity = hasConfiguredOnce && !geometryChanged && (wasOpen == isOpen)
        let targetDimAlpha: Float = Float(isCurrent ? dimOpacity : inactiveOpacity)
        // Exact Porter-Duff SourceOver alpha so `lit` over `dim` produces `litOpacity` when active and 0 when inactive.
        let targetLitAlpha: Float = isCurrent
            ? Float(min(1.0, max(0.0, (litOpacity - dimOpacity) / max(0.0001, 1.0 - dimOpacity))))
            : 0.0

        if isCurrent {
            ensurePhraseLayersBuilt(for: block)
            fadeGeneration &+= 1
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            litContainer.isHidden = false
            for word in beltedWordLayers {
                for ch in word.chars {
                    ch.litCharLayer.isHidden = false
                }
            }
            CATransaction.commit()

            let needsSweepSync = !hasConfiguredOnce
                || geometryChanged
                || beltedMembershipChanged
                || waveParamsChanged
                || !wasCurrent
                || wasOpen != isOpen
                || wasPlaying != isPlaying
                || abs(oldRate - playbackRate) > 0.001
                || oldSyncToken != syncToken

            // viewDidMoveToWindow starts the initial sweep when mounted.
            if window != nil && (needsSweepSync || bitmapUpdated) {
                syncSweepAnimations(for: block)
            }
        } else if wasCurrent && animateOpacity && (hasBuiltPhraseLayers || hasBuiltBeltedLayers) {
            // Freeze each phrase/belted mask at its live on-screen presentation X and gently settle wave lift back to 0.
            freezeMasksAtPresentation()
        } else {
            removeAllSweepAnimations()
            if !animateOpacity {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                litContainer.isHidden = true
                litContainer.opacity = 0
                for word in beltedWordLayers {
                    for ch in word.chars {
                        ch.litCharLayer.isHidden = true
                        ch.litCharLayer.opacity = 0
                        ch.glowLayer?.isHidden = true
                        ch.glowLayer?.opacity = 0
                        ch.charRoot.transform = CATransform3DIdentity
                    }
                }
                CATransaction.commit()
            }
        }

        let opacityChanged = !hasConfiguredOnce
            || geometryChanged
            || beltedMembershipChanged
            || wasCurrent != isCurrent
            || abs(oldInactiveOpacity - inactiveOpacity) > 0.001

        if opacityChanged {
            applyOpacityTransition(
                dimTarget: targetDimAlpha,
                litTarget: targetLitAlpha,
                animated: animateOpacity,
                hideLitOnComplete: !isCurrent
            )
        }

        hasConfiguredOnce = true
    }

    // MARK: - Bitmap & Layer Management

    private func resolvedScale() -> CGFloat {
        window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
    }

    private var inkIsLight: Bool {
        let r = Double((colorKey >> 16) & 0xFF) / 255.0
        let g = Double((colorKey >> 8) & 0xFF) / 255.0
        let b = Double(colorKey & 0xFF) / 255.0
        return (0.2126 * r + 0.7152 * g + 0.0722 * b) > 0.5
    }

    @discardableResult
    private func ensureGlyphBitmap(for block: PlacedBlock, scale: CGFloat) -> Bool {
        let excludedMask = LyricGlyphBitmapCache.exclusionSignature(beltedSpanIndices)
        let id = BitmapIdentity(
            lyricsRevision: lyricsRevision,
            lineID: lineID,
            isBackground: isBackground,
            widthBucket: Int(contentWidth.rounded()),
            fontBucket: Int((nsFont.pointSize * 10).rounded()),
            fontDescriptorHash: nsFont.fontDescriptor.hash,
            scaleBucket: Int((max(1.0, min(3.0, scale)) * 100).rounded()),
            colorKey: colorKey,
            excludedMask: excludedMask
        )
        if id == currentBitmapID, currentEntry != nil {
            return false
        }

        guard let entry = LyricGlyphBitmapCache.image(
            for: block,
            lyricsRevision: lyricsRevision,
            lineID: lineID,
            isBackground: isBackground,
            contentWidth: contentWidth,
            nsFont: nsFont,
            tracking: tracking,
            nsColor: nsColor,
            colorKey: colorKey,
            scale: scale,
            excludedSpanIndices: beltedSpanIndices
        ) else {
            return false
        }

        currentBitmapID = id
        currentEntry = entry

        let pad = LyricGlyphBitmapCache.imagePad
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        dimLayer.contents = entry.image
        dimLayer.contentsScale = entry.scale
        dimLayer.frame = CGRect(x: -pad, y: -pad, width: entry.logicalSize.width, height: entry.logicalSize.height)
        litContainer.frame = CGRect(x: 0, y: 0, width: contentWidth, height: block.height)
        beltedContainer.frame = CGRect(x: 0, y: 0, width: contentWidth, height: block.height)
        CATransaction.commit()
        return true
    }

    private func tearDownPhraseLayers() {
        for item in phraseLayers {
            item.maskLayer.removeAnimation(forKey: "wordSweep")
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for item in phraseLayers {
            item.clipLayer.removeFromSuperlayer()
        }
        phraseLayers.removeAll(keepingCapacity: false)
        hasBuiltPhraseLayers = false
        litContainer.isHidden = true
        litContainer.opacity = 0
        CATransaction.commit()
    }

    private func tearDownBeltedLayers() {
        for word in beltedWordLayers {
            for ch in word.chars {
                ch.charRoot.removeAllAnimations()
                ch.dimCharLayer.removeAllAnimations()
                ch.litCharLayer.removeAllAnimations()
                ch.litMaskLayer.removeAllAnimations()
                ch.glowLayer?.removeAllAnimations()
                ch.glowMaskLayer?.removeAllAnimations()
            }
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for word in beltedWordLayers {
            for ch in word.chars {
                ch.charRoot.removeFromSuperlayer()
            }
        }
        beltedWordLayers.removeAll(keepingCapacity: false)
        hasBuiltBeltedLayers = false
        CATransaction.commit()
    }

    private func makeSweepMaskLayer(
        width: CGFloat,
        height: CGFloat,
        halfFeather: CGFloat
    ) -> (mask: CALayer, centerOffset: CGFloat) {
        let featherW = halfFeather * 2
        let solidW = width + featherW + 12
        let gradientColors: [CGColor] = [1.0, 0.86, 0.5, 0.14, 0.0].map { CGColor(gray: 0, alpha: $0) }
        let gradientLocations: [NSNumber] = [0.0, 0.25, 0.5, 0.75, 1.0]

        let mask = CALayer()
        mask.anchorPoint = .zero
        mask.bounds = CGRect(x: 0, y: 0, width: solidW + featherW, height: height)

        let solidSub = CALayer()
        solidSub.frame = CGRect(x: 0, y: 0, width: solidW, height: height)
        solidSub.backgroundColor = CGColor(gray: 0, alpha: 1.0)
        mask.addSublayer(solidSub)

        let featherSub = CAGradientLayer()
        featherSub.frame = CGRect(x: solidW, y: 0, width: featherW, height: height)
        featherSub.startPoint = CGPoint(x: 0, y: 0.5)
        featherSub.endPoint = CGPoint(x: 1, y: 0.5)
        featherSub.colors = gradientColors
        featherSub.locations = gradientLocations
        mask.addSublayer(featherSub)

        return (mask, solidW + halfFeather)
    }

    private func rebuildBeltedWordLayers(scale: CGFloat) {
        tearDownBeltedLayers()
        guard !beltedWords.isEmpty else { return }
        hasBuiltBeltedLayers = true

        let clampedScale = max(1.0, min(3.0, scale))
        let halfFeather = fontSize * 0.68
        let targetDimAlpha: Float = Float(isCurrent ? dimOpacity : inactiveOpacity)
        let targetLitAlpha: Float = isCurrent
            ? Float(min(1.0, max(0.0, (litOpacity - dimOpacity) / max(0.0001, 1.0 - dimOpacity))))
            : 0.0

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if let block {
            beltedContainer.frame = CGRect(x: 0, y: 0, width: contentWidth, height: block.height)
        }

        beltedWordLayers.reserveCapacity(beltedWords.count)
        for spec in beltedWords {
            guard let (wordKey, wordEntry) = LyricWordGlowBitmapCache.wordGlyphImage(
                for: spec.spans,
                boundingRect: spec.rect,
                lyricsRevision: lyricsRevision,
                lineID: lineID,
                isBackground: isBackground,
                wordIndex: spec.wordIndex,
                contentWidth: contentWidth,
                nsFont: nsFont,
                tracking: tracking,
                nsColor: nsColor,
                colorKey: colorKey,
                scale: clampedScale
            ) else { continue }

            let slices = Self.computeCharSlices(
                for: spec.spans,
                wordRect: spec.rect,
                wordLogicalWidth: wordEntry.logicalSize.width,
                glyphPad: wordEntry.pad,
                nsFont: nsFont,
                tracking: tracking,
                scale: wordEntry.scale
            )

            var builtChars: [BeltedCharLayer] = []
            builtChars.reserveCapacity(slices.count)
            let wordLogicalW = max(1, wordEntry.logicalSize.width)
            let wordLogicalH = max(1, wordEntry.logicalSize.height)

            for slice in slices {
                let contentsRect = CGRect(
                    x: slice.sliceMinXInBitmap / wordLogicalW,
                    y: 0,
                    width: slice.sliceWidth / wordLogicalW,
                    height: 1
                )

                // Anchor near the baseline center so wave scale swells upward cleanly off the baseline.
                let anchorY: CGFloat = 0.65
                let charRoot = CALayer()
                charRoot.isGeometryFlipped = true
                charRoot.masksToBounds = false
                charRoot.anchorPoint = CGPoint(x: 0.5, y: anchorY)
                charRoot.bounds = CGRect(x: 0, y: 0, width: slice.sliceWidth, height: wordLogicalH)
                let rootOriginX = slice.globalMinX
                let rootOriginY = spec.rect.minY - wordEntry.pad
                charRoot.position = CGPoint(
                    x: rootOriginX + slice.sliceWidth * 0.5,
                    y: rootOriginY + wordLogicalH * anchorY
                )

                var glowLayer: CALayer?
                var glowMask: CALayer?
                var glowMaskCenterOffset: CGFloat = 0
                var glowPad: CGFloat = 0

                if inkIsLight && wordWaveConfig.glowIntensity > 0.005 {
                    let glow = LyricWordGlowBitmapCache.glowGeometry(
                        for: wordEntry, minX: slice.sliceMinXInBitmap, width: slice.sliceWidth, fontSize: fontSize
                    )
                    let glowKey = LyricWordGlowBitmapCache.CharGlowKey(wordKey: wordKey, charIndex: slice.charIndex)
                    let gLayer = CALayer()
                    gLayer.contentsScale = glow.scale
                    gLayer.frame = CGRect(origin: CGPoint(x: -glow.pad, y: -glow.pad), size: glow.size)
                    LyricWordGlowBitmapCache.loadGlow(for: glowKey, image: wordEntry.image, geometry: glow) { [weak gLayer] image in
                        guard let gLayer else { return }
                        CATransaction.begin()
                        CATransaction.setDisableActions(true)
                        gLayer.contents = image
                        CATransaction.commit()
                    }
                    gLayer.opacity = 0
                    gLayer.isHidden = !isCurrent
                    gLayer.allowsEdgeAntialiasing = true

                    let gHalfFeather = max(halfFeather, glow.pad * 0.55)
                    let (gMask, gCenterOffset) = makeSweepMaskLayer(
                        width: max(glow.size.width, wordLogicalW + glow.pad * 2) + 64,
                        height: glow.size.height,
                        halfFeather: gHalfFeather
                    )
                    gMask.position = CGPoint(x: -gHalfFeather - 2 - gCenterOffset, y: 0)
                    gLayer.mask = gMask
                    charRoot.addSublayer(gLayer)

                    glowLayer = gLayer
                    glowMask = gMask
                    glowMaskCenterOffset = gCenterOffset
                    glowPad = glow.pad
                }

                let dimChar = CALayer()
                dimChar.contents = wordEntry.image
                dimChar.contentsScale = wordEntry.scale
                dimChar.contentsRect = contentsRect
                dimChar.frame = CGRect(x: 0, y: 0, width: slice.sliceWidth, height: wordLogicalH)
                dimChar.opacity = targetDimAlpha
                charRoot.addSublayer(dimChar)

                let litChar = CALayer()
                litChar.contents = wordEntry.image
                litChar.contentsScale = wordEntry.scale
                litChar.contentsRect = contentsRect
                litChar.frame = CGRect(x: 0, y: 0, width: slice.sliceWidth, height: wordLogicalH)
                litChar.opacity = targetLitAlpha
                litChar.isHidden = !isCurrent

                let (lMask, lCenterOffset) = makeSweepMaskLayer(
                    width: max(slice.sliceWidth, wordLogicalW) + 64,
                    height: wordLogicalH,
                    halfFeather: halfFeather
                )
                lMask.position = CGPoint(x: -halfFeather - 2 - lCenterOffset, y: 0)
                litChar.mask = lMask
                charRoot.addSublayer(litChar)

                beltedContainer.addSublayer(charRoot)
                builtChars.append(BeltedCharLayer(
                    slice: slice,
                    charRoot: charRoot,
                    dimCharLayer: dimChar,
                    litCharLayer: litChar,
                    litMaskLayer: lMask,
                    litMaskCenterOffset: lCenterOffset,
                    glowLayer: glowLayer,
                    glowMaskLayer: glowMask,
                    glowMaskCenterOffset: glowMaskCenterOffset,
                    glowPad: glowPad
                ))
            }

            beltedWordLayers.append(BeltedWordLayer(
                spec: spec,
                halfFeather: halfFeather,
                chars: builtChars
            ))
        }
        CATransaction.commit()
    }

    private func ensurePhraseLayersBuilt(for block: PlacedBlock) {
        guard !hasBuiltPhraseLayers, let entry = currentEntry else { return }
        hasBuiltPhraseLayers = true

        let pad = LyricGlyphBitmapCache.imagePad
        let halfFeather = fontSize * 0.68

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        litContainer.frame = CGRect(x: 0, y: 0, width: contentWidth, height: block.height)

        phraseLayers.reserveCapacity(block.phrases.count)
        for phrase in block.phrases {
            let clipRect = CGRect(
                x: phrase.minX - 2,
                y: phrase.y - 2,
                width: max(4, (phrase.maxX - phrase.minX) + 6),
                height: max(4, phrase.height + 4)
            )
            let clipLayer = CALayer()
            clipLayer.frame = clipRect
            clipLayer.masksToBounds = true

            let imgLayer = CALayer()
            imgLayer.contents = entry.image
            imgLayer.contentsScale = entry.scale
            imgLayer.frame = CGRect(
                x: -pad - clipRect.minX,
                y: -pad - clipRect.minY,
                width: entry.logicalSize.width,
                height: entry.logicalSize.height
            )
            clipLayer.addSublayer(imgLayer)

            let (maskLayer, maskCenterOffset) = makeSweepMaskLayer(
                width: clipRect.width,
                height: clipRect.height,
                halfFeather: halfFeather
            )
            maskLayer.position = CGPoint(
                x: ((phrase.minX - halfFeather - 2) - clipRect.minX) - maskCenterOffset,
                y: 0
            )
            clipLayer.mask = maskLayer
            litContainer.addSublayer(clipLayer)

            phraseLayers.append(PhraseLayer(
                phrase: phrase,
                clipRect: clipRect,
                clipLayer: clipLayer,
                imageLayer: imgLayer,
                maskLayer: maskLayer,
                maskCenterOffset: maskCenterOffset,
                halfFeather: halfFeather
            ))
        }
        CATransaction.commit()
    }

    private func applyGlyphImageToPhraseLayers() {
        guard let entry = currentEntry else { return }
        let pad = LyricGlyphBitmapCache.imagePad
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for item in phraseLayers {
            item.imageLayer.contents = entry.image
            item.imageLayer.contentsScale = entry.scale
            item.imageLayer.frame = CGRect(
                x: -pad - item.clipRect.minX,
                y: -pad - item.clipRect.minY,
                width: entry.logicalSize.width,
                height: entry.logicalSize.height
            )
        }
        CATransaction.commit()
    }

    private static func extractBeltedWords(
        from block: PlacedBlock,
        config: LyricWordWaveConfig
    ) -> [BeltedWordSpec] {
        guard config.enabled, !block.spans.isEmpty else { return [] }
        let minDur = max(0.35, config.minDuration)
        var out: [BeltedWordSpec] = []
        var group: [(index: Int, span: PlacedSpan)] = []

        func flush() {
            guard let first = group.first?.span, let last = group.last?.span else { return }
            let start = first.span.start
            let end = max(last.span.end, start)
            let dur = end - start
            if dur.isFinite, dur >= minDur, dur <= 120 {
                let letterCount = group.reduce(0) { acc, pair in
                    acc + pair.span.span.text.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }.count
                }
                if letterCount >= 2 {
                    var rect = CGRect(x: first.x, y: first.y, width: first.width, height: first.height)
                    for pair in group.dropFirst() {
                        let sp = pair.span
                        rect = rect.union(CGRect(x: sp.x, y: sp.y, width: sp.width, height: sp.height))
                    }
                    // Smooth progressive growth as words get longer (0.22 at minDur -> 1.00 at minDur + 2.0s).
                    let rawT = min(1.0, max(0.0, (dur - minDur) / 2.0))
                    let growth = 0.22 + 0.78 * pow(rawT, 0.78)
                    out.append(BeltedWordSpec(
                        wordIndex: group[0].index,
                        spanIndices: group.map(\.index),
                        spans: group.map(\.span),
                        rect: rect,
                        start: start,
                        end: end,
                        durationGrowth: growth
                    ))
                }
            }
            group.removeAll(keepingCapacity: true)
        }

        for (idx, sp) in block.spans.enumerated() {
            if let prev = group.last?.span {
                let sameRow = abs(sp.y - prev.y) < 0.5
                let joinsWord = !prev.span.trailingSpace && (sp.span.start - prev.span.end <= 0.22)
                if sameRow && joinsWord {
                    group.append((idx, sp))
                } else {
                    flush()
                    group.append((idx, sp))
                }
            } else {
                group.append((idx, sp))
            }
        }
        flush()
        return out
    }

    private static func computeCharSlices(
        for spans: [PlacedSpan],
        wordRect: CGRect,
        wordLogicalWidth: CGFloat,
        glyphPad: CGFloat,
        nsFont: NSFont,
        tracking: CGFloat,
        scale: CGFloat
    ) -> [BeltedCharSlice] {
        struct RawCluster {
            var x0: CGFloat   // in wordBitmap coords (including glyphPad)
            var x1: CGFloat
            var start: Double
            var end: Double
        }

        let attrs: [NSAttributedString.Key: Any] = [
            .font: nsFont,
            .kern: tracking
        ]
        var clusters: [RawCluster] = []

        func snapPx(_ v: CGFloat) -> CGFloat {
            (v * scale).rounded() / scale
        }

        for sp in spans {
            let text = sp.span.text
            let nsStr = text as NSString
            let len = nsStr.length
            guard len > 0 else { continue }
            let ctLine = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attrs))
            let totalAdvance = max(0.01, CGFloat(CTLineGetTypographicBounds(ctLine, nil, nil, nil)))
            let spOriginInBitmap = (sp.x - wordRect.minX) + glyphPad
            let spDur = max(0.001, sp.span.end - sp.span.start)

            var idx = 0
            while idx < len {
                let range = nsStr.rangeOfComposedCharacterSequence(at: idx)
                let nextIdx = range.location + range.length
                let r0 = CGFloat(CTLineGetOffsetForStringIndex(ctLine, range.location, nil))
                let r1 = CGFloat(CTLineGetOffsetForStringIndex(ctLine, nextIdx, nil))
                let bx0 = spOriginInBitmap + r0
                let bx1 = spOriginInBitmap + r1
                let u0 = Double(min(1, max(0, r0 / totalAdvance)))
                let u1 = Double(min(1, max(0, r1 / totalAdvance)))
                let cStart = sp.span.start + spDur * u0
                let cEnd = max(cStart, sp.span.start + spDur * u1)

                if bx1 - bx0 < 0.75, !clusters.isEmpty {
                    clusters[clusters.count - 1].x1 = max(clusters[clusters.count - 1].x1, bx1)
                    clusters[clusters.count - 1].end = max(clusters[clusters.count - 1].end, cEnd)
                } else {
                    clusters.append(RawCluster(x0: bx0, x1: max(bx0 + 1, bx1), start: cStart, end: cEnd))
                }
                idx = nextIdx
            }
        }

        guard !clusters.isEmpty else {
            let wStart = spans.first?.span.start ?? 0
            let wEnd = spans.last?.span.end ?? wStart
            return [BeltedCharSlice(
                charIndex: 0,
                sliceMinXInBitmap: 0,
                sliceWidth: wordLogicalWidth,
                globalMinX: wordRect.minX - glyphPad,
                charStart: wStart,
                charEnd: wEnd,
                normCenter: 0.5
            )]
        }

        // Snap shared boundaries cleanly onto the Retina pixel grid so resting slices have zero seams,
        // and include full left/right glyph overhang padding on the outer characters.
        var edges: [CGFloat] = [0]
        if clusters.count > 1 {
            for i in 0..<(clusters.count - 1) {
                let mid = (clusters[i].x1 + clusters[i + 1].x0) * 0.5
                let snapped = max(edges.last! + (1.0 / scale), min(wordLogicalWidth - (1.0 / scale), snapPx(mid)))
                edges.append(snapped)
            }
        }
        edges.append(wordLogicalWidth)

        let count = clusters.count
        var out: [BeltedCharSlice] = []
        out.reserveCapacity(count)
        for i in 0..<count {
            let left = edges[i]
            let right = max(left + (1.0 / scale), edges[i + 1])
            let width = right - left
            let normCenter = count > 1 ? (Double(i) / Double(count - 1)) : 0.5
            out.append(BeltedCharSlice(
                charIndex: i,
                sliceMinXInBitmap: left,
                sliceWidth: width,
                globalMinX: (wordRect.minX - glyphPad) + left,
                charStart: clusters[i].start,
                charEnd: clusters[i].end,
                normCenter: normCenter
            ))
        }
        return out
    }

    // MARK: - GPU Keyframe Sweep, Per-Letter Wave & Duration-Growing Glow

    /// C2-continuous quintic smootherstep (zero-jerk start and stop for 120 Hz ProMotion silkiness).
    private static func smootherstep(_ edge0: Double, _ edge1: Double, _ x: Double) -> Double {
        let denom = max(0.0001, edge1 - edge0)
        let t = min(1.0, max(0.0, (x - edge0) / denom))
        return t * t * t * (t * (t * 6.0 - 15.0) + 10.0)
    }

    private func evaluateCharWave(
        at t: Double,
        word: BeltedWordSpec,
        slice: BeltedCharSlice
    ) -> (dy: CGFloat, scale: CGFloat, glowAlpha: Float) {
        let dur = max(0.05, word.end - word.start)
        // Each glyph crests as its own sweep finishes. A smaller shared lift
        // holds the word together until the last syllable releases.
        let crest = min(word.end, max(word.start, slice.charEnd))
        let rise = min(0.52, max(0.22, dur * 0.23))
        let attack = max(word.start - 0.16, min(slice.charStart, crest - rise))
        let release = min(word.end + 0.58, crest + min(0.85, dur * 0.48 + 0.22))
        let pulse = Self.smootherstep(attack, crest, t)
            * (1 - Self.smootherstep(crest, release, t))
        let tail = word.end + 0.32 + 0.22 * slice.normCenter
        let hold = Self.smootherstep(word.start - 0.12, word.start + min(0.4, dur * 0.5), t)
            * (1 - Self.smootherstep(word.end - 0.08, tail, t))
        let growth = word.durationGrowth
        let dy = -wordWaveConfig.waveHeight * growth * (0.36 * hold + 0.64 * pulse)
        let sc = 1 + wordWaveConfig.waveScale * growth * (0.55 * hold + 0.45 * pulse)
        let bloom = Self.smootherstep(word.start, word.end, t)
        let gain = wordWaveConfig.glowIntensity / LyricWordWaveConfig.maxGlow
        let glow = Float(gain * growth * (hold * (0.34 + 0.46 * bloom) + 0.20 * pulse))
        return (dy, sc, glow)
    }

    private func wordGlobalWaveX(for spec: BeltedWordSpec, at now: Double, halfFeather: CGFloat) -> CGFloat {
        let lead = 0.05
        let tail = 0.09
        if now <= spec.start - lead { return spec.rect.minX - halfFeather - 2 }
        if now < spec.start {
            let u = (now - (spec.start - lead)) / lead
            return (spec.rect.minX - halfFeather) + halfFeather * CGFloat(u)
        }
        if now >= spec.end + tail { return spec.rect.maxX + 4 + halfFeather }
        if now > spec.end {
            let u = (now - spec.end) / tail
            return spec.rect.maxX + (4 + halfFeather) * CGFloat(u)
        }
        for i in 0..<spec.spans.count {
            let sp = spec.spans[i]
            if now <= sp.span.start {
                if i == 0 { return spec.rect.minX }
                let prev = spec.spans[i - 1]
                let prevEndX = prev.x + prev.width
                let gap = max(0.001, sp.span.start - prev.span.end)
                let u = min(1, max(0, (now - prev.span.end) / gap))
                return prevEndX + (sp.x - prevEndX) * CGFloat(u)
            }
            if now <= sp.span.end {
                let dur = max(0.001, sp.span.end - sp.span.start)
                let u = min(1, max(0, (now - sp.span.start) / dur))
                return sp.x + sp.width * CGFloat(u)
            }
        }
        return spec.rect.maxX
    }

    private func syncSweepAnimations(for block: PlacedBlock) {
        guard let song, hasBuiltPhraseLayers else { return }
        let nowDate = max(Date.now, song.moment)
        let songNow = song.position(at: nowDate) + 0.06
        let rate = max(0.25, playbackRate)
        let reduced = LyricsMotion.isReduced
        let shouldAnimate = isCurrent && isOpen && isPlaying && !reduced

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for item in phraseLayers {
            let mask = item.maskLayer
            mask.removeAnimation(forKey: "wordSweep")

            let phrase = item.phrase
            let halfFeather = item.halfFeather
            let t0 = phrase.start - 0.05
            let t1 = phrase.end + 0.09
            let phraseDuration = max(0.01, t1 - t0)
            let localT = songNow - t0

            if !shouldAnimate || localT >= phraseDuration {
                let centerX = phrase.waveX(at: songNow, halfFeather: halfFeather)
                let adjustedCenter = (songNow <= t0) ? (centerX - 2) : centerX
                mask.position = CGPoint(x: (adjustedCenter - item.clipRect.minX) - item.maskCenterOffset, y: 0)
                continue
            }

            let (keyTimes, posValues) = buildKeyframes(for: item, t0: t0, t1: t1, duration: phraseDuration)
            mask.position = CGPoint(x: posValues.last ?? 0, y: 0)

            let nowLayerTime = mask.convertTime(CACurrentMediaTime(), from: nil)
            let anim = CAKeyframeAnimation(keyPath: "position.x")
            anim.values = posValues
            anim.keyTimes = keyTimes
            anim.calculationMode = .linear
            anim.duration = phraseDuration / rate
            anim.beginTime = nowLayerTime - (localT / rate)
            anim.fillMode = .both
            anim.isRemovedOnCompletion = false
            mask.add(anim, forKey: "wordSweep")
        }

        // Sync GPU-only per-letter traveling wave + sweep-masked duration-growing glow (0% CPU).
        let showGlow = inkIsLight && wordWaveConfig.glowIntensity > 0.005
        let showLift = !reduced && wordWaveConfig.waveHeight > 0.05
        let showScale = !reduced && wordWaveConfig.waveScale > 0.001
        let showWaveMotion = showLift || showScale
        let nowMediaTime = CACurrentMediaTime()

        for word in beltedWordLayers {
            let spec = word.spec
            let halfFeather = word.halfFeather
            let sweepT0 = spec.start - 0.05
            let sweepT1 = spec.end + 0.09
            let sweepDur = max(0.01, sweepT1 - sweepT0)
            let sweepLocalT = songNow - sweepT0

            let waveT0 = spec.start - 0.18
            let waveT1 = spec.end + 0.68
            let waveDur = max(0.05, waveT1 - waveT0)
            let waveLocalT = songNow - waveT0

            // Lit and glow masks share one word timeline. Only their local
            // origins differ; normalize and box timestamps once, not per glyph.
            let sweeping = shouldAnimate && sweepLocalT < sweepDur
            let staticX = sweeping ? 0 : wordGlobalWaveX(for: spec, at: songNow, halfFeather: halfFeather)
            var sweepTimes: [NSNumber] = []
            var sweepValues: [CGFloat] = []
            if sweeping {
                var points = [(sweepT0, spec.rect.minX - halfFeather - 2), (spec.start, spec.rect.minX)]
                points.reserveCapacity(spec.spans.count * 2 + 4)
                for sp in spec.spans {
                    points.append((sp.span.start, sp.x))
                    points.append((sp.span.end, sp.x + sp.width))
                }
                points.append((spec.end, spec.rect.maxX))
                points.append((sweepT1, spec.rect.maxX + 4 + halfFeather))
                (sweepTimes, sweepValues) = Self.normalizedMaskKeyframes(
                    points: points, t0: sweepT0, duration: sweepDur, localOriginX: 0, centerOffset: 0
                )
            }

            for ch in word.chars {
                ch.litMaskLayer.removeAnimation(forKey: "charLitSweep")
                ch.glowMaskLayer?.removeAnimation(forKey: "charGlowSweep")
                ch.glowLayer?.removeAnimation(forKey: "charGlowOpacity")
                ch.charRoot.removeAnimation(forKey: "charWaveY")
                ch.charRoot.removeAnimation(forKey: "charWaveScale")
                ch.charRoot.removeAnimation(forKey: "charSettleY")
                ch.charRoot.removeAnimation(forKey: "charSettleScale")

                // 1. Character karaoke lit sweep (1:1 identical wave-front & exact speed to surrounding phraseLayers;
                //    `solidW` exceeds full word width + 64pt so earlier letters can NEVER fall off the back edge!)
                if !sweeping {
                    ch.litMaskLayer.position = CGPoint(x: (staticX - ch.slice.globalMinX) - ch.litMaskCenterOffset, y: 0)
                } else {
                    let kVals = sweepValues.map { $0 - ch.slice.globalMinX - ch.litMaskCenterOffset }
                    ch.litMaskLayer.position = CGPoint(x: kVals.last ?? 0, y: 0)
                    let layerNow = ch.litMaskLayer.convertTime(nowMediaTime, from: nil)
                    let sweepAnim = CAKeyframeAnimation(keyPath: "position.x")
                    sweepAnim.values = kVals
                    sweepAnim.keyTimes = sweepTimes
                    sweepAnim.calculationMode = .linear
                    sweepAnim.duration = sweepDur / rate
                    sweepAnim.beginTime = layerNow - (sweepLocalT / rate)
                    sweepAnim.fillMode = .both
                    sweepAnim.isRemovedOnCompletion = false
                    ch.litMaskLayer.add(sweepAnim, forKey: "charLitSweep")
                }

                // 2. Character glow sweep mask + duration-growing opacity + silky traveling wave lift & scale
                if let gLayer = ch.glowLayer, let gMask = ch.glowMaskLayer {
                    gLayer.isHidden = !showGlow
                    if showGlow {
                        if !sweeping {
                            gMask.position = CGPoint(x: ((staticX - ch.slice.globalMinX) + ch.glowPad) - ch.glowMaskCenterOffset, y: 0)
                        } else {
                            let origin = ch.slice.globalMinX - ch.glowPad
                            let gVals = sweepValues.map { $0 - origin - ch.glowMaskCenterOffset }
                            gMask.position = CGPoint(x: gVals.last ?? 0, y: 0)
                            let gMaskNow = gMask.convertTime(nowMediaTime, from: nil)
                            let gSweepAnim = CAKeyframeAnimation(keyPath: "position.x")
                            gSweepAnim.values = gVals
                            gSweepAnim.keyTimes = sweepTimes
                            gSweepAnim.calculationMode = .linear
                            gSweepAnim.duration = sweepDur / rate
                            gSweepAnim.beginTime = gMaskNow - (sweepLocalT / rate)
                            gSweepAnim.fillMode = .both
                            gSweepAnim.isRemovedOnCompletion = false
                            gMask.add(gSweepAnim, forKey: "charGlowSweep")
                        }
                    }
                }

                if !shouldAnimate || waveLocalT >= waveDur {
                    let staticSample = evaluateCharWave(at: songNow, word: spec, slice: ch.slice)
                    let dy = showWaveMotion ? staticSample.dy : 0
                    let sc = showWaveMotion ? staticSample.scale : 1.0
                    var xf = CATransform3DMakeTranslation(0, dy, 0)
                    xf = CATransform3DScale(xf, sc, sc, 1.0)
                    ch.charRoot.transform = xf
                    ch.glowLayer?.opacity = showGlow ? staticSample.glowAlpha : 0
                } else {
                    ch.charRoot.transform = CATransform3DIdentity
                    let animateGlow = showGlow && ch.glowLayer != nil
                    guard showWaveMotion || animateGlow else {
                        ch.glowLayer?.opacity = 0
                        continue
                    }
                    // Linear CA keyframes are evenly spaced by default. Keep
                    // the 40 Hz samples without boxing identical time arrays.
                    let sampleCount = min(240, max(36, Int((waveDur * 40).rounded())))
                    var dyVals: [CGFloat] = []
                    var scVals: [CGFloat] = []
                    var glVals: [Float] = []
                    if showLift { dyVals.reserveCapacity(sampleCount + 1) }
                    if showScale { scVals.reserveCapacity(sampleCount + 1) }
                    if animateGlow { glVals.reserveCapacity(sampleCount + 1) }

                    for step in 0...sampleCount {
                        let norm = Double(step) / Double(sampleCount)
                        let sampleT = waveT0 + waveDur * norm
                        let sample = evaluateCharWave(at: sampleT, word: spec, slice: ch.slice)
                        if showLift { dyVals.append(sample.dy) }
                        if showScale { scVals.append(sample.scale) }
                        if animateGlow { glVals.append(sample.glowAlpha) }
                    }

                    if showWaveMotion {
                        let rootNow = ch.charRoot.convertTime(nowMediaTime, from: nil)
                        if showLift {
                            let yAnim = CAKeyframeAnimation(keyPath: "transform.translation.y")
                            yAnim.values = dyVals
                            yAnim.calculationMode = .linear
                            yAnim.duration = waveDur / rate
                            yAnim.beginTime = rootNow - (waveLocalT / rate)
                            yAnim.fillMode = .both
                            yAnim.isRemovedOnCompletion = false
                            ch.charRoot.add(yAnim, forKey: "charWaveY")
                        }
                        if showScale {
                            let sAnim = CAKeyframeAnimation(keyPath: "transform.scale")
                            sAnim.values = scVals
                            sAnim.calculationMode = .linear
                            sAnim.duration = waveDur / rate
                            sAnim.beginTime = rootNow - (waveLocalT / rate)
                            sAnim.fillMode = .both
                            sAnim.isRemovedOnCompletion = false
                            ch.charRoot.add(sAnim, forKey: "charWaveScale")
                        }
                    }

                    if let gLayer = ch.glowLayer, showGlow {
                        gLayer.opacity = 0
                        let gNow = gLayer.convertTime(nowMediaTime, from: nil)
                        let opAnim = CAKeyframeAnimation(keyPath: "opacity")
                        opAnim.values = glVals
                        opAnim.calculationMode = .linear
                        opAnim.duration = waveDur / rate
                        opAnim.beginTime = gNow - (waveLocalT / rate)
                        opAnim.fillMode = .both
                        opAnim.isRemovedOnCompletion = false
                        gLayer.add(opAnim, forKey: "charGlowOpacity")
                    } else {
                        ch.glowLayer?.opacity = 0
                    }
                }
            }
        }
        CATransaction.commit()
    }

    private static func normalizedMaskKeyframes(
        points: [(Double, CGFloat)],
        t0: Double,
        duration: Double,
        localOriginX: CGFloat,
        centerOffset: CGFloat
    ) -> ([NSNumber], [CGFloat]) {
        var times: [NSNumber] = []
        var vals: [CGFloat] = []
        times.reserveCapacity(points.count)
        vals.reserveCapacity(points.count)
        var lastNorm: Double = -1

        for (rawT, gx) in points {
            let norm = min(1.0, max(0.0, (rawT - t0) / duration))
            let px = (gx - localOriginX) - centerOffset
            if norm < lastNorm { continue }
            if !times.isEmpty && abs(norm - lastNorm) < 1e-5 {
                vals[vals.count - 1] = px
            } else {
                times.append(NSNumber(value: norm))
                vals.append(px)
                lastNorm = norm
            }
        }
        if times.first?.doubleValue != 0.0, let firstVal = vals.first {
            times.insert(0.0, at: 0)
            vals.insert(firstVal, at: 0)
        }
        if times.last?.doubleValue != 1.0, let lastVal = vals.last {
            times.append(1.0)
            vals.append(lastVal)
        }
        return (times, vals)
    }

    private func buildKeyframes(
        for item: PhraseLayer,
        t0: Double,
        t1: Double,
        duration: Double
    ) -> ([NSNumber], [CGFloat]) {
        let phrase = item.phrase
        let halfFeather = item.halfFeather
        var rawPoints: [(Double, CGFloat)] = []
        rawPoints.reserveCapacity(phrase.spans.count * 2 + 4)

        rawPoints.append((t0, phrase.minX - halfFeather - 2))
        rawPoints.append((phrase.start, phrase.minX))
        for sp in phrase.spans {
            rawPoints.append((sp.span.start, sp.x))
            rawPoints.append((sp.span.end, sp.x + sp.width))
        }
        rawPoints.append((phrase.end, phrase.maxX))
        rawPoints.append((t1, phrase.maxX + 4 + halfFeather))

        return Self.normalizedMaskKeyframes(
            points: rawPoints,
            t0: t0,
            duration: duration,
            localOriginX: item.clipRect.minX,
            centerOffset: item.maskCenterOffset
        )
    }

    private func freezeMasksAtPresentation() {
        let settleDur: CFTimeInterval = LyricsMotion.isReduced ? 0.12 : 0.30
        let settleTiming = CAMediaTimingFunction(name: .easeOut)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for item in phraseLayers {
            let liveX = item.maskLayer.presentation()?.position.x ?? item.maskLayer.position.x
            item.maskLayer.removeAnimation(forKey: "wordSweep")
            item.maskLayer.position = CGPoint(x: liveX, y: 0)
        }
        for word in beltedWordLayers {
            for ch in word.chars {
                let liveLitX = ch.litMaskLayer.presentation()?.position.x ?? ch.litMaskLayer.position.x
                ch.litMaskLayer.removeAnimation(forKey: "charLitSweep")
                ch.litMaskLayer.position = CGPoint(x: liveLitX, y: 0)

                if let gLayer = ch.glowLayer, let gMask = ch.glowMaskLayer {
                    let liveAlpha = gLayer.presentation()?.opacity ?? gLayer.opacity
                    let liveGX = gMask.presentation()?.position.x ?? gMask.position.x
                    gLayer.removeAnimation(forKey: "charGlowOpacity")
                    gMask.removeAnimation(forKey: "charGlowSweep")
                    gMask.position = CGPoint(x: liveGX, y: 0)
                    gLayer.opacity = 0
                    if liveAlpha > 0.005 {
                        let fade = CABasicAnimation(keyPath: "opacity")
                        fade.fromValue = liveAlpha
                        fade.toValue = Float(0)
                        fade.duration = settleDur
                        fade.timingFunction = settleTiming
                        gLayer.add(fade, forKey: "charGlowOpacity")
                    }
                }

                let liveY = (ch.charRoot.presentation()?.value(forKeyPath: "transform.translation.y") as? CGFloat) ?? 0
                let liveSc = (ch.charRoot.presentation()?.value(forKeyPath: "transform.scale") as? CGFloat) ?? 1.0
                ch.charRoot.removeAnimation(forKey: "charWaveY")
                ch.charRoot.removeAnimation(forKey: "charWaveScale")
                ch.charRoot.transform = CATransform3DIdentity
                if abs(liveY) > 0.05 {
                    let settleY = CABasicAnimation(keyPath: "transform.translation.y")
                    settleY.fromValue = liveY
                    settleY.toValue = CGFloat(0)
                    settleY.duration = settleDur
                    settleY.timingFunction = settleTiming
                    ch.charRoot.add(settleY, forKey: "charSettleY")
                }
                if abs(liveSc - 1.0) > 0.002 {
                    let settleS = CABasicAnimation(keyPath: "transform.scale")
                    settleS.fromValue = liveSc
                    settleS.toValue = CGFloat(1.0)
                    settleS.duration = settleDur
                    settleS.timingFunction = settleTiming
                    ch.charRoot.add(settleS, forKey: "charSettleScale")
                }
            }
        }
        CATransaction.commit()
    }

    private func removeAllSweepAnimations() {
        for item in phraseLayers {
            item.maskLayer.removeAnimation(forKey: "wordSweep")
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for word in beltedWordLayers {
            for ch in word.chars {
                ch.litMaskLayer.removeAnimation(forKey: "charLitSweep")
                ch.glowMaskLayer?.removeAnimation(forKey: "charGlowSweep")
                ch.glowLayer?.removeAnimation(forKey: "charGlowOpacity")
                ch.glowLayer?.opacity = 0
                ch.charRoot.removeAnimation(forKey: "charWaveY")
                ch.charRoot.removeAnimation(forKey: "charWaveScale")
                ch.charRoot.removeAnimation(forKey: "charSettleY")
                ch.charRoot.removeAnimation(forKey: "charSettleScale")
                ch.charRoot.transform = CATransform3DIdentity
            }
        }
        CATransaction.commit()
    }

    private func applyOpacityTransition(
        dimTarget: Float,
        litTarget: Float,
        animated: Bool,
        hideLitOnComplete: Bool
    ) {
        let duration: CFTimeInterval = LyricsMotion.isReduced ? 0.14 : 0.36
        fadeGeneration &+= 1
        let gen = fadeGeneration

        if !animated {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            dimLayer.removeAnimation(forKey: "opacityFade")
            litContainer.removeAnimation(forKey: "opacityFade")
            dimLayer.opacity = dimTarget
            litContainer.opacity = litTarget
            if hideLitOnComplete {
                litContainer.isHidden = true
            }
            for word in beltedWordLayers {
                for ch in word.chars {
                    ch.dimCharLayer.removeAnimation(forKey: "opacityFade")
                    ch.litCharLayer.removeAnimation(forKey: "opacityFade")
                    ch.dimCharLayer.opacity = dimTarget
                    ch.litCharLayer.opacity = litTarget
                    if hideLitOnComplete {
                        ch.litCharLayer.isHidden = true
                        ch.glowLayer?.isHidden = true
                    }
                }
            }
            CATransaction.commit()
            return
        }

        let currentDim = dimLayer.presentation()?.opacity ?? dimLayer.opacity
        let currentLit = litContainer.presentation()?.opacity ?? litContainer.opacity

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        dimLayer.removeAnimation(forKey: "opacityFade")
        litContainer.removeAnimation(forKey: "opacityFade")
        dimLayer.opacity = dimTarget
        litContainer.opacity = litTarget
        for word in beltedWordLayers {
            for ch in word.chars {
                ch.dimCharLayer.removeAnimation(forKey: "opacityFade")
                ch.litCharLayer.removeAnimation(forKey: "opacityFade")
                ch.dimCharLayer.opacity = dimTarget
                ch.litCharLayer.opacity = litTarget
            }
        }
        CATransaction.commit()

        let timing = CAMediaTimingFunction(name: .easeOut)
        if abs(currentDim - dimTarget) > 0.002 {
            let anim = CABasicAnimation(keyPath: "opacity")
            anim.fromValue = currentDim
            anim.toValue = dimTarget
            anim.duration = duration
            anim.timingFunction = timing
            dimLayer.add(anim, forKey: "opacityFade")
            for word in beltedWordLayers {
                for ch in word.chars {
                    ch.dimCharLayer.add(anim, forKey: "opacityFade")
                }
            }
        }

        if abs(currentLit - litTarget) > 0.002 {
            CATransaction.begin()
            if hideLitOnComplete {
                CATransaction.setCompletionBlock { [weak self] in
                    guard let self, self.fadeGeneration == gen, !self.isCurrent else { return }
                    CATransaction.begin()
                    CATransaction.setDisableActions(true)
                    self.litContainer.isHidden = true
                    for word in self.beltedWordLayers {
                        for ch in word.chars {
                            ch.litCharLayer.isHidden = true
                            ch.glowLayer?.isHidden = true
                        }
                    }
                    CATransaction.commit()
                }
            }
            let anim = CABasicAnimation(keyPath: "opacity")
            anim.fromValue = currentLit
            anim.toValue = litTarget
            anim.duration = duration
            anim.timingFunction = timing
            litContainer.add(anim, forKey: "opacityFade")
            for word in beltedWordLayers {
                for ch in word.chars {
                    ch.litCharLayer.add(anim, forKey: "opacityFade")
                }
            }
            CATransaction.commit()
        } else if hideLitOnComplete {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            litContainer.isHidden = true
            for word in beltedWordLayers {
                for ch in word.chars {
                    ch.litCharLayer.isHidden = true
                    ch.glowLayer?.isHidden = true
                }
            }
            CATransaction.commit()
        }
    }
}

// MARK: - Pure-GPU Apple Music 3-Dot Instrumental Progress Indicator

/// Apple Music-style 3-dot instrumental interlude indicator (`• • •`) driven 100% on the GPU
/// via CoreAnimation (`CAKeyframeAnimation` sequential color fill + synchronized 3-dot breathing pulse).
struct InstrumentalProgressDotsView: View {
    let song: LyricsPlaybackModel
    let interlude: InstrumentalInterlude
    let config: InstrumentalDotsConfig
    let inkBase: Color?
    let isOpen: Bool

    @Environment(\.colorScheme) private var scheme
    @Environment(\.self) private var env

    var body: some View {
        let baseColor: Color = inkBase ?? (scheme == .dark ? .white : .black)
        let resolved = baseColor.resolve(in: env)
        let cgColor = resolved.cgColor
        let shouldAnimate = !song.lowPowerOptions.contains(.stillInstrumentalDots)
        let syncToken = shouldAnimate ? song.seekRevision &* 31 &+ song.clockRevision : 0
        let maxScale = 1.0 + CGFloat(config.pulseIntensity)
        let totalW = (config.dot1Size + config.dot2Size + config.dot3Size) + config.spacing * 2 + config.maxDotSize * CGFloat(config.pulseIntensity)
        let totalH = max(8, config.maxDotSize * maxScale)

        InstrumentalProgressDotsRepresentable(
            song: song,
            interlude: interlude,
            config: config,
            cgColor: cgColor,
            isOpen: isOpen,
            isPlaying: shouldAnimate && song.clockRunning,
            playbackRate: shouldAnimate ? song.playbackRate : 1,
            syncToken: syncToken
        )
        .frame(width: totalW, height: totalH)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Instrumental break")
    }
}

private struct InstrumentalProgressDotsRepresentable: NSViewRepresentable {
    let song: LyricsPlaybackModel
    let interlude: InstrumentalInterlude
    let config: InstrumentalDotsConfig
    let cgColor: CGColor
    let isOpen: Bool
    let isPlaying: Bool
    let playbackRate: Double
    let syncToken: Int

    func makeNSView(context: Context) -> InstrumentalProgressDotsNSView {
        let view = InstrumentalProgressDotsNSView(frame: .zero)
        apply(to: view)
        return view
    }

    func updateNSView(_ nsView: InstrumentalProgressDotsNSView, context: Context) {
        apply(to: nsView)
    }

    static func dismantleNSView(_ nsView: InstrumentalProgressDotsNSView, coordinator: ()) {
        nsView.removeAnimations()
    }

    private func apply(to view: InstrumentalProgressDotsNSView) {
        view.configure(
            song: song,
            interlude: interlude,
            config: config,
            cgColor: cgColor,
            isOpen: isOpen,
            isPlaying: isPlaying,
            playbackRate: playbackRate,
            syncToken: syncToken
        )
    }
}

private final class InstrumentalProgressDotsNSView: NSView {
    private let groupLayer = CALayer()
    private let dotLayers: [CALayer] = (0..<3).map { _ in CALayer() }
    private weak var song: LyricsPlaybackModel?
    private var interlude: InstrumentalInterlude?
    private var config = InstrumentalDotsConfig()
    private var isOpen = false
    private var isPlaying = false
    private var playbackRate: Double = 1.0
    private var syncToken = 0
    private var hasConfigured = false

    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layerContentsRedrawPolicy = .never
        ensureLayers()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func ensureLayers() {
        wantsLayer = true
        guard let root = layer else { return }
        root.isGeometryFlipped = true
        root.masksToBounds = false
        if groupLayer.superlayer !== root {
            groupLayer.anchorPoint = CGPoint(x: 0.5, y: 0.5)
            groupLayer.isGeometryFlipped = true
            groupLayer.masksToBounds = false
            root.addSublayer(groupLayer)
        }
        for dot in dotLayers where dot.superlayer !== groupLayer {
            dot.anchorPoint = CGPoint(x: 0.5, y: 0.5)
            dot.allowsEdgeAntialiasing = true
            groupLayer.addSublayer(dot)
        }
    }

    override func layout() {
        super.layout()
        layoutDots()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        ensureLayers()
        if window == nil {
            removeAnimations()
        } else {
            layoutDots()
            syncAnimations()
        }
    }

    func configure(
        song: LyricsPlaybackModel,
        interlude: InstrumentalInterlude,
        config: InstrumentalDotsConfig,
        cgColor: CGColor,
        isOpen: Bool,
        isPlaying: Bool,
        playbackRate: Double,
        syncToken: Int
    ) {
        ensureLayers()
        let pulseChanged = abs(self.config.pulseSpeed - config.pulseSpeed) > 0.001
            || abs(self.config.pulseIntensity - config.pulseIntensity) > 0.001
        let geomChanged = abs(self.config.dot1Size - config.dot1Size) > 0.05
            || abs(self.config.dot2Size - config.dot2Size) > 0.05
            || abs(self.config.dot3Size - config.dot3Size) > 0.05
            || abs(self.config.spacing - config.spacing) > 0.05
        let needsSync = !hasConfigured
            || self.interlude != interlude
            || self.isOpen != isOpen
            || self.isPlaying != isPlaying
            || abs(self.playbackRate - playbackRate) > 0.001
            || self.syncToken != syncToken
            || pulseChanged

        self.song = song
        self.interlude = interlude
        self.config = config
        self.isOpen = isOpen
        self.isPlaying = isPlaying
        self.playbackRate = playbackRate
        self.syncToken = syncToken

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for dot in dotLayers {
            dot.backgroundColor = cgColor
        }
        CATransaction.commit()

        if geomChanged || !hasConfigured {
            layoutDots()
        }
        if needsSync {
            syncAnimations()
        }
        hasConfigured = true
    }

    func removeAnimations() {
        groupLayer.removeAnimation(forKey: "groupPulseScale")
        for dot in dotLayers {
            dot.removeAnimation(forKey: "dotOpacity")
        }
    }

    private func layoutDots() {
        let sizes = [config.dot1Size, config.dot2Size, config.dot3Size]
        let totalW = sizes[0] + sizes[1] + sizes[2] + config.spacing * 2
        let groupH = max(4, config.maxDotSize)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        groupLayer.bounds = CGRect(x: 0, y: 0, width: totalW, height: groupH)
        groupLayer.position = CGPoint(x: bounds.width * 0.5, y: bounds.height * 0.5)
        var cursorX: CGFloat = 0
        let midY = groupH * 0.5
        for (idx, dot) in dotLayers.enumerated() {
            let sz = sizes[idx]
            dot.bounds = CGRect(x: 0, y: 0, width: sz, height: sz)
            dot.position = CGPoint(x: cursorX + sz * 0.5, y: midY)
            dot.cornerRadius = sz * 0.5
            cursorX += sz + config.spacing
        }
        CATransaction.commit()
    }

    private func syncAnimations() {
        guard let song, let interlude else { return }
        let nowDate = max(Date.now, song.moment)
        let songNow = song.position(at: nowDate) + 0.06
        let rate = max(0.25, playbackRate)
        let totalDur = max(0.3, interlude.end - interlude.start)
        let localT = songNow - interlude.start
        let shouldAnimate = isOpen && isPlaying && !LyricsMotion.isReduced

        let dimAlpha: Float = 0.28
        let litAlpha: Float = 0.96
        let intensity = CGFloat(max(0.0, min(0.50, config.pulseIntensity)))
        let halfPeriod = 0.5 / max(0.2, config.pulseSpeed)
        let sharedBeginTime = CACurrentMediaTime()

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        groupLayer.removeAnimation(forKey: "groupPulseScale")
        groupLayer.transform = CATransform3DIdentity

        // Scale all 3 dots together as ONE unified group (not individual dots).
        if shouldAnimate && localT < totalDur && intensity > 0.001 {
            let groupNow = groupLayer.convertTime(sharedBeginTime, from: nil)
            let pulse = CABasicAnimation(keyPath: "transform.scale")
            pulse.fromValue = 1.0 - intensity
            pulse.toValue = 1.0 + intensity
            pulse.duration = halfPeriod
            pulse.autoreverses = true
            pulse.repeatCount = .infinity
            pulse.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            pulse.beginTime = groupNow
            groupLayer.add(pulse, forKey: "groupPulseScale")
        }

        for (idx, dot) in dotLayers.enumerated() {
            dot.removeAnimation(forKey: "dotOpacity")
            dot.transform = CATransform3DIdentity

            let segStart = Double(idx) / 3.0
            let segEnd = Double(idx + 1) / 3.0

            if !shouldAnimate || localT >= totalDur {
                let norm = min(1.0, max(0.0, localT / totalDur))
                let u = min(1.0, max(0.0, (norm - segStart) / (segEnd - segStart)))
                dot.opacity = dimAlpha + (litAlpha - dimAlpha) * Float(u)
                continue
            }

            let nowLayerTime = dot.convertTime(sharedBeginTime, from: nil)
            var times: [NSNumber] = [0.0]
            var opVals: [Float] = [dimAlpha]
            if segStart > 0.001 {
                times.append(NSNumber(value: segStart))
                opVals.append(dimAlpha)
            }
            times.append(NSNumber(value: segEnd))
            opVals.append(litAlpha)
            if segEnd < 0.999 {
                times.append(1.0)
                opVals.append(litAlpha)
            }

            // Pure color/opacity fill per dot (all sizing happens on the parent groupLayer)
            dot.opacity = litAlpha
            let opAnim = CAKeyframeAnimation(keyPath: "opacity")
            opAnim.values = opVals
            opAnim.keyTimes = times
            opAnim.duration = totalDur / rate
            opAnim.beginTime = nowLayerTime - (localT / rate)
            opAnim.fillMode = .both
            opAnim.isRemovedOnCompletion = false
            dot.add(opAnim, forKey: "dotOpacity")
        }
        CATransaction.commit()
    }
}
