import AppKit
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

private struct LyricsCursor: Equatable {
    let focus: Int
    let isOpen: Bool
    let width: CGFloat
    let height: CGFloat
    let lyricsRevision: Int
    let fontWeightRaw: Int
}

private struct StageClockTrigger: Equatable {
    let isOpen: Bool
    let isPlaying: Bool
    let playbackRate: Double
    let lyricsRevision: Int
    let seekRevision: Int
    let clockRevision: Int
}

/// Event-driven scheduler that wakes `ExpandedLyricsStage` ONLY on exact lyric line start/end
/// boundaries (typically once every 2–5 seconds) instead of polling SwiftUI at 10 Hz.
@MainActor
@Observable
final class LyricsStageClock {
    var activeSet: Set<Int> = []
    var focus: Int = 0
    @ObservationIgnored var hasSynced = false

    @ObservationIgnored private var wakeItem: DispatchWorkItem?
    @ObservationIgnored private var scheduledGeneration = 0

    func sync(song: LyricsPlaybackModel, isOpen: Bool) {
        cancel()
        hasSynced = true
        guard case .loaded(let lines, let synced, _) = song.lyrics, !lines.isEmpty else {
            if !activeSet.isEmpty { activeSet = [] }
            if focus != 0 { focus = 0 }
            return
        }

        guard synced else {
            if !activeSet.isEmpty { activeSet = [] }
            if focus != 0 { focus = 0 }
            return
        }

        let pos = song.position(at: .now)
        let nextActive = song.lyrics.activeIndices(at: pos)
        let nextFocus = song.lyrics.focusIndex(at: pos) ?? 0
        if activeSet != nextActive { activeSet = nextActive }
        if focus != nextFocus { focus = nextFocus }

        guard isOpen, song.isPlaying else { return }
        guard let nextTime = song.lyrics.nextTransitionTime(after: pos) else { return }

        let rate = max(0.25, song.playbackRate)
        // Schedule slightly past the boundary (+12 ms) so the wake-up always lands on the new state.
        let delay = max(0.015, min(30.0, ((nextTime - pos) / rate) + 0.012))
        scheduledGeneration &+= 1
        let gen = scheduledGeneration
        let item = DispatchWorkItem { [weak self, weak song] in
            guard let self, let song, self.scheduledGeneration == gen else { return }
            self.sync(song: song, isOpen: isOpen)
        }
        wakeItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }

    func cancel() {
        scheduledGeneration &+= 1
        wakeItem?.cancel()
        wakeItem = nil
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
        let clockTrigger = StageClockTrigger(
            isOpen: isOpen,
            isPlaying: song.isPlaying,
            playbackRate: song.playbackRate,
            lyricsRevision: song.lyricsRevision,
            seekRevision: song.seekRevision,
            clockRevision: song.clockRevision
        )

        Group {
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
        .onAppear {
            stageClock.sync(song: song, isOpen: isOpen)
        }
        .onChange(of: clockTrigger) { _, _ in
            stageClock.sync(song: song, isOpen: isOpen)
        }
        .onDisappear {
            stageClock.cancel()
        }
    }

    @ViewBuilder
    private func loadedStage(lines: [LyricLine], synced: Bool, credit: LyricsCredit?, lyricsRevision: Int) -> some View {
        let weight = song.lyricFontWeight
        let layout = LyricsLayout.cached(for: lines, revision: lyricsRevision, width: stageWidth, fontScale: fontScale, weight: weight)
        let currentAnchorY = anchorY
        let currentHeight = stageHeight
        let currentWidth = stageWidth
        let fadeHeight = edgeFadeHeight
        let creditFooterExtra: CGFloat = credit != nil ? 44 : 0
        let creditContentY: CGFloat = (layout.lines.last.map { $0.originY + $0.height } ?? LyricsLayout.topPadding) + 22

        let activeSet: Set<Int> = synced
            ? (stageClock.hasSynced ? stageClock.activeSet : song.lyrics.activeIndices(at: song.position(at: .now)))
            : []
        let rawFocus: Int = synced
            ? (stageClock.hasSynced ? stageClock.focus : (song.lyrics.focusIndex(at: song.position(at: .now)) ?? 0))
            : 0
        let focus = synced ? min(rawFocus, max(0, layout.lines.count - 1)) : 0
        let targetOffset: CGFloat = synced && focus < layout.lines.count
            ? currentAnchorY - layout.lines[focus].midY
            : LyricsLayout.topPadding
        let baseOffset = (isOpen && isTrackingLive) ? (displayOffset ?? targetOffset) : targetOffset
        let effectiveOffset = baseOffset + browseState.lyricsBrowseOffset
        let prevEffective = (isOpen && isTrackingLive ? (previousOffset ?? baseOffset) : targetOffset) + browseState.lyricsBrowseOffset
        let visible = layout.visibleRange(
            minY: -max(effectiveOffset, prevEffective) - 180,
            maxY: -min(effectiveOffset, prevEffective) + currentHeight + 180
        )
        let _ = geometryState.update(
            lines: lines,
            synced: synced,
            layout: layout,
            baseOffset: baseOffset,
            viewportSize: CGSize(width: currentWidth, height: currentHeight),
            extraFooterHeight: creditFooterExtra
        )
        let hoveredID = interactionFeedback.hoveredLineID
        let pressedID = interactionFeedback.pressedLineID
        let creditScreenY = creditContentY + effectiveOffset
        let showCredit = credit != nil && creditScreenY >= -48 && creditScreenY <= currentHeight + 80
        let cursor = LyricsCursor(
            focus: focus,
            isOpen: isOpen,
            width: currentWidth.rounded(),
            height: currentHeight.rounded(),
            lyricsRevision: lyricsRevision,
            fontWeightRaw: weight.rawValue
        )

        ZStack(alignment: .topLeading) {
            ForEach(visible, id: \.self) { idx in
                let line = lines[idx]
                let placed = layout.lines[idx]
                let isCurrent = activeSet.contains(line.id)
                let isHovered = synced && song.canSeek && hoveredID == line.id
                let isPressed = synced && song.canSeek && pressedID == line.id
                let isPast = activeSet.min().map { line.id < $0 } ?? false
                let distance = isCurrent
                    ? 0
                    : (activeSet.map { abs(line.id - $0) }.min() ?? abs(line.id - focus))
                let yPos = placed.originY + effectiveOffset
                let inViewport = yPos + placed.height >= -20 && yPos <= currentHeight + 20
                let blurRadius: CGFloat = (!isOpen || !synced || isCurrent || isHovered || isPressed || browseState.isBrowsingLyrics || !inViewport)
                    ? 0
                    : min(3.4, 0.85 + CGFloat(distance) * 0.85)
                let baseOpacity: Double = !synced
                    ? 0.86
                    : browseState.isBrowsingLyrics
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
                    fontWeight: weight,
                    isCurrent: isCurrent,
                    isOpen: isOpen,
                    synced: synced,
                    opacity: opacity,
                    blurRadius: blurRadius,
                    inkBase: inkBase
                )
                .offset(x: LyricsLayout.horizontalPadding, y: yPos)
            }

            if showCredit, let credit {
                Text(credit.displayLine)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(LyricInk(base: inkBase, opacity: browseState.isBrowsingLyrics ? 0.48 : 0.34))
                    .lineLimit(2)
                    .frame(width: layout.contentWidth, alignment: .leading)
                    .offset(x: LyricsLayout.horizontalPadding, y: creditScreenY)
            }
        }
        .frame(width: currentWidth, height: currentHeight, alignment: .topLeading)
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
        .onAppear {
            stageClock.sync(song: song, isOpen: isOpen)
            let initialFocus = synced ? min(stageClock.focus, max(0, layout.lines.count - 1)) : 0
            let initialOffset: CGFloat = synced && initialFocus < layout.lines.count
                ? currentAnchorY - layout.lines[initialFocus].midY
                : LyricsLayout.topPadding
            snapOffset(initialOffset, tracking: isOpen)
        }
        .onChange(of: cursor) { old, next in
            let nextWeight = LyricFontWeightOption(rawValue: next.fontWeightRaw) ?? .semibold
            let freshLayout = LyricsLayout.cached(for: lines, revision: next.lyricsRevision, width: next.width, fontScale: fontScale, weight: nextWeight)
            let nextAnchor = next.height * (next.height < 100 ? 0.48 : 0.42)
            let nextOffset: CGFloat = synced && next.focus < freshLayout.lines.count
                ? nextAnchor - freshLayout.lines[next.focus].midY
                : LyricsLayout.topPadding
            if old.lyricsRevision != next.lyricsRevision {
                browseState.resetLyricsBrowse(animated: false)
                snapOffset(nextOffset, tracking: next.isOpen)
            } else if !next.isOpen {
                snapOffset(nextOffset, tracking: false)
            } else if !old.isOpen || old.width != next.width || old.height != next.height || old.fontWeightRaw != next.fontWeightRaw || !isTrackingLive || LyricsMotion.isReduced {
                snapOffset(nextOffset, tracking: true)
            } else if synced, old.focus != next.focus, abs((displayOffset ?? nextOffset) - nextOffset) > 0.5 {
                previousOffset = displayOffset ?? nextOffset
                withAnimation(.spring(response: 0.44, dampingFraction: 0.88)) {
                    displayOffset = nextOffset
                }
            }
        }
    }
}

private struct LyricRow: View {
    let song: LyricsPlaybackModel
    let placed: PlacedLine
    let lyricsRevision: Int
    let contentWidth: CGFloat
    let fontSize: CGFloat
    let nsFont: NSFont
    let bgFontSize: CGFloat
    let bgNSFont: NSFont
    let fontWeight: LyricFontWeightOption
    let isCurrent: Bool
    let isOpen: Bool
    let synced: Bool
    let opacity: Double
    let blurRadius: CGFloat
    let inkBase: Color?

    private var frameAlignment: Alignment { placed.alignment == .trailing ? .trailing : .leading }
    private var textAlignment: TextAlignment { placed.alignment == .trailing ? .trailing : .leading }
    private var transitionAnim: Animation { LyricsMotion.isReduced ? .easeOut(duration: 0.14) : .easeOut(duration: 0.36) }

    var body: some View {
        VStack(alignment: .leading, spacing: LyricsLayout.bgTopGap) {
            if let main = placed.main {
                if synced, !main.spans.isEmpty {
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
                        .foregroundStyle(LyricInk(base: inkBase, opacity: opacity))
                        .multilineTextAlignment(textAlignment)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(width: contentWidth, alignment: frameAlignment)
                        .animation(transitionAnim, value: opacity)
                }
            }

            if let bg = placed.background {
                let litAlpha = placed.isBackgroundOnly ? 0.84 : 0.78
                let bgInactive = opacity * (placed.isBackgroundOnly ? 0.86 : 0.76)
                if synced, !bg.spans.isEmpty {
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
                        .foregroundStyle(LyricInk(base: inkBase, opacity: bgInactive))
                        .multilineTextAlignment(textAlignment)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(width: contentWidth, alignment: frameAlignment)
                        .animation(transitionAnim, value: opacity)
                }
            }
        }
        .frame(width: contentWidth, alignment: frameAlignment)
        .blur(radius: blurRadius)
        .animation(transitionAnim, value: blurRadius)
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
    }

    struct Entry {
        let image: CGImage
        let logicalSize: CGSize
        let scale: CGFloat
    }

    private static var order: [Key] = []
    private static var storage: [Key: Entry] = [:]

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
        scale: CGFloat
    ) -> Entry? {
        let clampedScale = max(1.0, min(3.0, scale))
        let key = Key(
            lyricsRevision: lyricsRevision,
            lineID: lineID,
            isBackground: isBackground,
            widthBucket: Int(contentWidth.rounded()),
            fontBucket: Int((nsFont.pointSize * 10).rounded()),
            fontDescriptorHash: nsFont.fontDescriptor.hash,
            scaleBucket: Int((clampedScale * 100).rounded()),
            colorKey: colorKey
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
        for item in block.spans {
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
        let isPlaying = isCurrent ? song.isPlaying : false
        let playbackRate = isCurrent ? song.playbackRate : 1.0
        let syncToken = isCurrent ? (song.seekRevision &* 31 &+ song.clockRevision) : 0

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

    private struct BitmapIdentity: Equatable {
        let lyricsRevision: Int
        let lineID: Int
        let isBackground: Bool
        let widthBucket: Int
        let scaleBucket: Int
        let colorKey: UInt32
    }

    private let dimLayer = CALayer()
    private let litContainer = CALayer()
    private var phraseLayers: [PhraseLayer] = []
    private var hasBuiltPhraseLayers = false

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
        if updatedBitmap && hasBuiltPhraseLayers {
            applyGlyphImageToPhraseLayers()
        }
        if isCurrent {
            ensurePhraseLayersBuilt(for: block)
            syncSweepAnimations(for: block)
        }
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        guard let block, window != nil else { return }
        let updatedBitmap = ensureGlyphBitmap(for: block, scale: resolvedScale())
        if updatedBitmap && hasBuiltPhraseLayers {
            applyGlyphImageToPhraseLayers()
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
        isCurrent: Bool,
        isOpen: Bool,
        isPlaying: Bool,
        playbackRate: Double,
        syncToken: Int
    ) {
        ensureRootLayersAttached()
        let wasCurrent = self.isCurrent
        let wasOpen = self.isOpen
        let wasPlaying = self.isPlaying
        let oldRate = self.playbackRate
        let oldSyncToken = self.syncToken
        let oldInactiveOpacity = self.inactiveOpacity
        let geometryChanged = (self.lyricsRevision != lyricsRevision)
            || (self.lineID != lineID)
            || (self.isBackground != isBackground)
            || (Int(self.contentWidth.rounded()) != Int(contentWidth.rounded()))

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
        self.isCurrent = isCurrent
        self.isOpen = isOpen
        self.isPlaying = isPlaying
        self.playbackRate = playbackRate
        self.syncToken = syncToken

        if geometryChanged {
            tearDownPhraseLayers()
        }

        let bitmapUpdated = ensureGlyphBitmap(for: block, scale: resolvedScale())
        if bitmapUpdated && hasBuiltPhraseLayers {
            applyGlyphImageToPhraseLayers()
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
            CATransaction.commit()

            let needsSweepSync = !hasConfiguredOnce
                || geometryChanged
                || !wasCurrent
                || wasOpen != isOpen
                || wasPlaying != isPlaying
                || abs(oldRate - playbackRate) > 0.001
                || oldSyncToken != syncToken

            if needsSweepSync {
                syncSweepAnimations(for: block)
            }
        } else if wasCurrent && animateOpacity && hasBuiltPhraseLayers {
            // Freeze each phrase mask at its live on-screen presentation X while fading smoothly back to inactive.
            freezeMasksAtPresentation()
        } else {
            removeAllSweepAnimations()
            if !animateOpacity {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                litContainer.isHidden = true
                litContainer.opacity = 0
                CATransaction.commit()
            }
        }

        let opacityChanged = !hasConfiguredOnce
            || geometryChanged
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

    @discardableResult
    private func ensureGlyphBitmap(for block: PlacedBlock, scale: CGFloat) -> Bool {
        let id = BitmapIdentity(
            lyricsRevision: lyricsRevision,
            lineID: lineID,
            isBackground: isBackground,
            widthBucket: Int(contentWidth.rounded()),
            scaleBucket: Int((max(1.0, min(3.0, scale)) * 100).rounded()),
            colorKey: colorKey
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
            scale: scale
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
        CATransaction.commit()
        return true
    }

    private func tearDownPhraseLayers() {
        removeAllSweepAnimations()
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

    private func ensurePhraseLayersBuilt(for block: PlacedBlock) {
        guard !hasBuiltPhraseLayers, let entry = currentEntry else { return }
        hasBuiltPhraseLayers = true

        let pad = LyricGlyphBitmapCache.imagePad
        let halfFeather = fontSize * 0.68
        let featherW = halfFeather * 2
        let gradientColors: [CGColor] = [1.0, 0.86, 0.5, 0.14, 0.0].map { CGColor(gray: 0, alpha: $0) }
        let gradientLocations: [NSNumber] = [0.0, 0.25, 0.5, 0.75, 1.0]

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

            let solidW = clipRect.width + featherW + 12
            let maskLayer = CALayer()
            maskLayer.anchorPoint = .zero
            maskLayer.bounds = CGRect(x: 0, y: 0, width: solidW + featherW, height: clipRect.height)

            let solidSub = CALayer()
            solidSub.frame = CGRect(x: 0, y: 0, width: solidW, height: clipRect.height)
            solidSub.backgroundColor = CGColor(gray: 0, alpha: 1.0)
            maskLayer.addSublayer(solidSub)

            let featherSub = CAGradientLayer()
            featherSub.frame = CGRect(x: solidW, y: 0, width: featherW, height: clipRect.height)
            featherSub.startPoint = CGPoint(x: 0, y: 0.5)
            featherSub.endPoint = CGPoint(x: 1, y: 0.5)
            featherSub.colors = gradientColors
            featherSub.locations = gradientLocations
            maskLayer.addSublayer(featherSub)

            let maskCenterOffset = solidW + halfFeather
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

    // MARK: - GPU Keyframe Sweep & Opacity Animations

    private func syncSweepAnimations(for block: PlacedBlock) {
        guard let song, hasBuiltPhraseLayers else { return }
        let nowDate = max(Date.now, song.moment)
        let songNow = song.position(at: nowDate) + 0.06
        let rate = max(0.25, playbackRate)
        let shouldAnimate = isCurrent && isOpen && isPlaying && !LyricsMotion.isReduced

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
        CATransaction.commit()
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

        var times: [NSNumber] = []
        var values: [CGFloat] = []
        times.reserveCapacity(rawPoints.count)
        values.reserveCapacity(rawPoints.count)

        var lastNorm: Double = -1
        for (rawT, centerX) in rawPoints {
            let norm = min(1.0, max(0.0, (rawT - t0) / duration))
            let posX = (centerX - item.clipRect.minX) - item.maskCenterOffset
            if norm < lastNorm { continue }
            if !times.isEmpty && abs(norm - lastNorm) < 1e-5 {
                // Keep the latest X at identical timestamps so keyTimes remain strictly ascending.
                values[values.count - 1] = posX
            } else {
                times.append(NSNumber(value: norm))
                values.append(posX)
                lastNorm = norm
            }
        }

        if times.first?.doubleValue != 0.0, let firstVal = values.first {
            times.insert(0.0, at: 0)
            values.insert(firstVal, at: 0)
        }
        if times.last?.doubleValue != 1.0, let lastVal = values.last {
            times.append(1.0)
            values.append(lastVal)
        }
        return (times, values)
    }

    private func freezeMasksAtPresentation() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for item in phraseLayers {
            let liveX = item.maskLayer.presentation()?.position.x ?? item.maskLayer.position.x
            item.maskLayer.removeAnimation(forKey: "wordSweep")
            item.maskLayer.position = CGPoint(x: liveX, y: 0)
        }
        CATransaction.commit()
    }

    private func removeAllSweepAnimations() {
        for item in phraseLayers {
            item.maskLayer.removeAnimation(forKey: "wordSweep")
        }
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
        CATransaction.commit()

        let timing = CAMediaTimingFunction(name: .easeOut)
        if abs(currentDim - dimTarget) > 0.002 {
            let anim = CABasicAnimation(keyPath: "opacity")
            anim.fromValue = currentDim
            anim.toValue = dimTarget
            anim.duration = duration
            anim.timingFunction = timing
            dimLayer.add(anim, forKey: "opacityFade")
        }

        if abs(currentLit - litTarget) > 0.002 {
            CATransaction.begin()
            if hideLitOnComplete {
                CATransaction.setCompletionBlock { [weak self] in
                    guard let self, self.fadeGeneration == gen, !self.isCurrent else { return }
                    CATransaction.begin()
                    CATransaction.setDisableActions(true)
                    self.litContainer.isHidden = true
                    CATransaction.commit()
                }
            }
            let anim = CABasicAnimation(keyPath: "opacity")
            anim.fromValue = currentLit
            anim.toValue = litTarget
            anim.duration = duration
            anim.timingFunction = timing
            litContainer.add(anim, forKey: "opacityFade")
            CATransaction.commit()
        } else if hideLitOnComplete {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            litContainer.isHidden = true
            CATransaction.commit()
        }
    }
}
