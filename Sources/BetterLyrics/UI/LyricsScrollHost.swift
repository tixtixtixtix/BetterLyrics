import AppKit
import Observation
import SwiftUI

/// Non-observable layout snapshot published synchronously by `ExpandedLyricsStage` so the
/// native AppKit interaction overlay can hit-test lyric lines against exact live offsets
/// without triggering SwiftUI invalidation cycles.
@MainActor
final class LyricsStageGeometryState {
    var lines: [LyricLine] = []
    var synced = false
    var layout: LyricsLayout?
    var baseOffset: CGFloat = 0
    var viewportSize: CGSize = .zero
    var extraFooterHeight: CGFloat = 0
    var interludeUpcomingIndex: Int?
    var interludeSlotHeight: CGFloat = 0
    var backing = BackingVocalLayout()

    var hasLoadedLines: Bool { !lines.isEmpty && layout != nil }

    func update(
        lines: [LyricLine],
        synced: Bool,
        layout: LyricsLayout,
        baseOffset: CGFloat,
        viewportSize: CGSize,
        extraFooterHeight: CGFloat,
        interludeUpcomingIndex: Int? = nil,
        interludeSlotHeight: CGFloat = 0,
        backing: BackingVocalLayout = BackingVocalLayout()
    ) {
        self.lines = lines
        self.synced = synced
        self.layout = layout
        self.baseOffset = baseOffset
        self.viewportSize = viewportSize
        self.extraFooterHeight = extraFooterHeight
        self.interludeUpcomingIndex = interludeUpcomingIndex
        self.interludeSlotHeight = interludeSlotHeight
        self.backing = backing
    }

    func clear() {
        lines = []
        synced = false
        layout = nil
        baseOffset = 0
        extraFooterHeight = 0
        interludeUpcomingIndex = nil
        interludeSlotHeight = 0
        backing = BackingVocalLayout()
    }
}

/// Lightweight hover/press feedback for clickable synced lyric lines.
@MainActor
@Observable
final class LyricsInteractionFeedback {
    var hoveredLineID: Int?
    var pressedLineID: Int?
}

/// Hosts `ExpandedLyricsStage` directly in SwiftUI (no nested `NSHostingView`) with a single
/// transparent flipped AppKit overlay that handles:
/// - Two-finger trackpad scrolling (with inertia and 2.5 s auto-return)
/// - First-click line hit-testing for click-to-seek (even in non-activating shelf panels or floating panels)
/// - Hover cursor (`pointingHand`) and subtle line highlight when seeking is available
struct LyricsViewportHost: View {
    let song: LyricsPlaybackModel
    let browseState: LyricsBrowseState
    let isOpen: Bool
    let inkBase: Color?
    let fontScale: CGFloat
    let dragController: PopOutDragController?
    let onRetry: () -> Void
    let onSeek: (Double) -> Void

    @State private var geometryState = LyricsStageGeometryState()
    @State private var ownedFeedback = LyricsInteractionFeedback()
    private let externalFeedback: LyricsInteractionFeedback?

    private var feedback: LyricsInteractionFeedback { externalFeedback ?? ownedFeedback }

    init(
        song: LyricsPlaybackModel,
        browseState: LyricsBrowseState,
        interactionFeedback: LyricsInteractionFeedback? = nil,
        isOpen: Bool,
        inkBase: Color?,
        fontScale: CGFloat = 1.0,
        dragController: PopOutDragController? = nil,
        onRetry: @escaping () -> Void,
        onSeek: @escaping (Double) -> Void
    ) {
        self.song = song
        self.browseState = browseState
        self.externalFeedback = interactionFeedback
        self.isOpen = isOpen
        self.inkBase = inkBase
        self.fontScale = fontScale
        self.dragController = dragController
        self.onRetry = onRetry
        self.onSeek = onSeek
    }

    var body: some View {
        let activeFeedback = feedback
        GeometryReader { proxy in
            let size = CGSize(
                width: max(80, proxy.size.width),
                height: max(40, proxy.size.height)
            )
            ZStack(alignment: .topLeading) {
                ExpandedLyricsStage(
                    song: song,
                    browseState: browseState,
                    geometryState: geometryState,
                    interactionFeedback: activeFeedback,
                    isOpen: isOpen,
                    viewportSize: size,
                    inkBase: inkBase,
                    fontScale: fontScale,
                    onRetry: onRetry
                )

                LyricsInteractionOverlay(
                    song: song,
                    browseState: browseState,
                    geometryState: geometryState,
                    interactionFeedback: activeFeedback,
                    isOpen: isOpen,
                    viewportSize: size,
                    fontScale: fontScale,
                    dragController: dragController,
                    onSeek: { timestamp in
                        browseState.resetLyricsBrowse(animated: !LyricsMotion.isReduced)
                        onSeek(timestamp)
                    }
                )
            }
            .frame(width: size.width, height: size.height, alignment: .topLeading)
        }
        .onDisappear {
            geometryState.clear()
            activeFeedback.hoveredLineID = nil
            activeFeedback.pressedLineID = nil
        }
    }
}

// MARK: - Native Interaction Overlay

private struct LyricsInteractionOverlay: NSViewRepresentable {
    let song: LyricsPlaybackModel
    let browseState: LyricsBrowseState
    let geometryState: LyricsStageGeometryState
    let interactionFeedback: LyricsInteractionFeedback
    let isOpen: Bool
    let viewportSize: CGSize
    let fontScale: CGFloat
    let dragController: PopOutDragController?
    let onSeek: (Double) -> Void

    func makeNSView(context: Context) -> LyricsInteractionNSView {
        let view = LyricsInteractionNSView(frame: .zero)
        configure(view)
        return view
    }

    func updateNSView(_ nsView: LyricsInteractionNSView, context: Context) {
        configure(nsView)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: LyricsInteractionNSView, context: Context) -> CGSize? {
        proposal.replacingUnspecifiedDimensions(by: viewportSize)
    }

    private func configure(_ view: LyricsInteractionNSView) {
        view.song = song
        view.browseState = browseState
        view.geometryState = geometryState
        view.interactionFeedback = interactionFeedback
        view.isOpen = isOpen
        view.viewportSize = viewportSize
        view.fontScale = fontScale
        view.dragController = dragController
        view.onSeek = onSeek
    }
}

private final class LyricsInteractionNSView: NSView {
    private static let dragStartThreshold: CGFloat = 4.0
    private static let clickCancelDistance: CGFloat = 10

    var song: LyricsPlaybackModel?
    var browseState: LyricsBrowseState?
    var geometryState: LyricsStageGeometryState?
    var interactionFeedback: LyricsInteractionFeedback?
    var isOpen = false
    var viewportSize: CGSize = .zero
    var fontScale: CGFloat = 1.0
    var dragController: PopOutDragController?
    var onSeek: ((Double) -> Void)?

    private var hoverTrackingArea: NSTrackingArea?
    private var isShowingPointingCursor = false
    private var pressStartScreen: NSPoint?
    private var pressDownEvent: NSEvent?
    private var pressStartHit: LyricLine?
    private var pressCanceled = false
    private var isDelegatingWindowDrag = false

    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverTrackingArea {
            removeTrackingArea(hoverTrackingArea)
        }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        hoverTrackingArea = area
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isHidden, isOpen, let superview else { return nil }
        let local = convert(point, from: superview)
        guard bounds.contains(local) else { return nil }

        // When lyrics are not loaded (idle, loading, or unavailable with its Retry button),
        // let SwiftUI buttons receive clicks natively unless dragging an idle/loading pop-out window.
        let hasLoaded = geometryState?.hasLoadedLines == true
        if !hasLoaded {
            if dragController != nil, song?.lyrics != .unavailable {
                // Allow dragging idle/loading pop-out windows from anywhere inside the viewport.
            } else {
                return nil
            }
        }

        // Pass Control-clicks and right-clicks through to Droppy's context menu / responder chain.
        if let event = NSApp.currentEvent {
            switch event.type {
            case .rightMouseDown, .rightMouseUp:
                return nil
            case .leftMouseDown, .leftMouseUp:
                if event.modifierFlags.contains(.control) { return nil }
            default:
                break
            }
        }

        return self
    }

    override func scrollWheel(with event: NSEvent) {
        guard isOpen,
              let song,
              let browseState,
              event.scrollingDeltaY != 0,
              abs(event.scrollingDeltaY) >= abs(event.scrollingDeltaX),
              !song.lyrics.lines.isEmpty else {
            super.scrollWheel(with: event)
            return
        }

        let lines = song.lyrics.lines
        let synced = song.lyrics.isSynced
        let width = max(80, viewportSize.width)
        let height = max(60, viewportSize.height)
        let anchorY = height * (height < 100 ? 0.48 : 0.42)
        let trConfig = song.translationConfig
        let activeTr: [Int: String] = trConfig.enabled ? song.translations : [:]
        let layout = geometryState?.layout ?? LyricsLayout.cached(
            for: lines,
            revision: song.lyricsRevision,
            width: width,
            fontScale: fontScale,
            bgScale: song.bgLyricFontScale,
            weight: song.lyricFontWeight,
            translations: activeTr,
            translationRevision: (trConfig.enabled && !activeTr.isEmpty) ? song.translationRevision : 0,
            translationScale: trConfig.fontScale,
            translationWeight: trConfig.fontWeight
        )
        let focus = synced ? (song.lyrics.focusIndex(at: song.position(at: .now)) ?? 0) : 0
        let baseOffset = geometryState?.layout != nil ? (geometryState?.baseOffset ?? LyricsLayout.topPadding)
            : synced && focus < layout.lines.count ? anchorY - layout.lines[focus].midY : LyricsLayout.topPadding
        let delta = event.hasPreciseScrollingDeltas ? event.scrollingDeltaY : event.scrollingDeltaY * 14
        let footerExtra = geometryState?.extraFooterHeight ?? 0
        browseState.scrollLyrics(
            by: delta,
            synced: synced,
            viewportHeight: height,
            anchorY: anchorY,
            contentHeight: max(LyricsLayout.topPadding, layout.totalHeight - (geometryState?.backing.removedHeight ?? 0)) + footerExtra,
            baseOffset: baseOffset
        )
    }

    override func mouseMoved(with event: NSEvent) {
        guard !isDelegatingWindowDrag else { return }
        updateHover(for: event)
    }

    override func mouseEntered(with event: NSEvent) {
        guard !isDelegatingWindowDrag else { return }
        updateHover(for: event)
    }

    override func mouseExited(with event: NSEvent) {
        guard !isDelegatingWindowDrag else { return }
        clearHoverAndCursor()
    }

    override func mouseDown(with event: NSEvent) {
        guard isOpen else {
            super.mouseDown(with: event)
            return
        }
        if event.modifierFlags.contains(.control) {
            super.mouseDown(with: event)
            return
        }
        let local = convert(event.locationInWindow, from: nil)
        let hit = seekableLine(at: local)

        // In the pop-out window, holding Command or clicking outside a seekable lyric line
        // starts PiP dragging immediately with 0 pt delay.
        if let dragController, hit == nil || event.modifierFlags.contains(.command) {
            clearHoverAndCursor()
            isDelegatingWindowDrag = true
            dragController.beginDrag(with: event)
            return
        }

        pressStartScreen = NSEvent.mouseLocation
        pressDownEvent = event
        pressStartHit = hit
        pressCanceled = false
        isDelegatingWindowDrag = false
        interactionFeedback?.pressedLineID = hit?.id
    }

    override func mouseDragged(with event: NSEvent) {
        if isDelegatingWindowDrag {
            dragController?.updateDrag(with: event)
            return
        }
        guard let start = pressStartScreen else { return }
        let current = NSEvent.mouseLocation
        let dist = hypot(current.x - start.x, current.y - start.y)

        // Dragging past 4 pt on a pop-out lyric line switches smoothly into PiP window dragging!
        if let dragController, dist >= Self.dragStartThreshold {
            clearHoverAndCursor()
            pressCanceled = true
            isDelegatingWindowDrag = true
            dragController.beginDrag(with: pressDownEvent ?? event)
            dragController.updateDrag(with: event)
            return
        }

        if dist >= Self.clickCancelDistance {
            pressCanceled = true
            interactionFeedback?.pressedLineID = nil
        }
    }

    override func mouseUp(with event: NSEvent) {
        if isDelegatingWindowDrag {
            isDelegatingWindowDrag = false
            pressStartScreen = nil
            pressDownEvent = nil
            pressStartHit = nil
            pressCanceled = false
            dragController?.endDrag(with: event)
            return
        }

        let canceled = pressCanceled
        let startHit = pressStartHit
        let startScreen = pressStartScreen

        pressStartScreen = nil
        pressDownEvent = nil
        pressStartHit = nil
        pressCanceled = false
        interactionFeedback?.pressedLineID = nil

        guard !canceled, isOpen else { return }
        if let startScreen {
            let current = NSEvent.mouseLocation
            if hypot(current.x - startScreen.x, current.y - startScreen.y) >= Self.clickCancelDistance {
                return
            }
        }
        let local = convert(event.locationInWindow, from: nil)
        if let targetLine = seekableLine(at: local) ?? startHit {
            onSeek?(targetLine.start)
        }
    }

    // MARK: - Line Hit-Testing & Hover Cursor

    private func seekableLine(at localPoint: NSPoint) -> LyricLine? {
        guard isOpen,
              let song, song.canSeek,
              let geometryState, geometryState.synced,
              let layout = geometryState.layout,
              !geometryState.lines.isEmpty,
              let browseState else {
            return nil
        }

        guard localPoint.x >= 4, localPoint.x <= bounds.width - 4,
              localPoint.y >= 0, localPoint.y <= bounds.height else {
            return nil
        }

        let effectiveOffset = geometryState.baseOffset + browseState.lyricsBrowseOffset
        let contentY = localPoint.y - effectiveOffset
        let pad = LyricsLayout.lineGap * 0.45
        let count = min(layout.lines.count, geometryState.lines.count)
        guard count > 0 else { return nil }

        let interludeIdx = geometryState.interludeUpcomingIndex
        let interludeShift = geometryState.interludeSlotHeight
        func shiftedOriginY(_ idx: Int) -> CGFloat {
            let base = layout.lines[idx].originY - geometryState.backing.shift(before: idx)
            if let interludeIdx, idx >= interludeIdx { return base + interludeShift }
            return base
        }

        func visibleHeight(_ idx: Int) -> CGFloat {
            max(0, layout.lines[idx].height - geometryState.backing.hiddenHeight(at: idx))
        }

        // Binary search for the first line whose bottom reaches `contentY`.
        var lo = 0
        var hi = count - 1
        var firstCandidate = count
        while lo <= hi {
            let mid = (lo + hi) / 2
            if shiftedOriginY(mid) + visibleHeight(mid) + pad >= contentY {
                firstCandidate = mid
                hi = mid - 1
            } else {
                lo = mid + 1
            }
        }

        var bestIndex: Int?
        var bestDistance = CGFloat.greatestFiniteMagnitude
        var idx = firstCandidate
        while idx < count {
            let y0 = shiftedOriginY(idx)
            let height = visibleHeight(idx)
            if y0 - pad > contentY { break }
            if height > 0 && contentY >= y0 - pad && contentY <= y0 + height + pad {
                let midY = y0 + height * 0.5
                let dist = abs(contentY - midY)
                if dist < bestDistance {
                    bestDistance = dist
                    bestIndex = idx
                }
            }
            idx += 1
        }

        return bestIndex.map { geometryState.lines[$0] }
    }

    private func updateHover(for event: NSEvent) {
        let local = convert(event.locationInWindow, from: nil)
        guard isOpen, bounds.contains(local) else {
            clearHoverAndCursor()
            return
        }

        let hovered = seekableLine(at: local)
        if interactionFeedback?.hoveredLineID != hovered?.id {
            interactionFeedback?.hoveredLineID = hovered?.id
        }
        if hovered != nil {
            if !isShowingPointingCursor {
                NSCursor.pointingHand.set()
                isShowingPointingCursor = true
            }
        } else {
            resetCursorIfNeeded()
        }
    }

    private func clearHoverAndCursor() {
        if interactionFeedback?.hoveredLineID != nil {
            interactionFeedback?.hoveredLineID = nil
        }
        if interactionFeedback?.pressedLineID != nil {
            interactionFeedback?.pressedLineID = nil
        }
        resetCursorIfNeeded()
    }

    private func resetCursorIfNeeded() {
        if isShowingPointingCursor {
            NSCursor.arrow.set()
            isShowingPointingCursor = false
        }
    }
}
