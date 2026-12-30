import AppKit
import DroppyKit
import Observation
import QuartzCore
import SwiftUI

// MARK: - Mini Player State Model (Canonical 300 pt Design Grid Scaled by Settings Slider)

enum MiniPlayerSizeTier: String, Codable, Equatable, Sendable {
    case mini
    case compact
    case expanded

    static let baseWidth: CGFloat = 300
    static let baseMiniHeight: CGFloat = 72
    static let baseCompactHeight: CGFloat = 154
    static let baseCompactLyricsHeight: CGFloat = 356
    static let baseExpandedHeight: CGFloat = 396
    static let baseCompactLyricsStageHeight: CGFloat = baseCompactLyricsHeight - baseCompactHeight // 202

    var morphTarget: CGFloat {
        switch self {
        case .mini: return 0.0
        case .compact: return 1.0
        case .expanded: return 2.0
        }
    }

    func size(scale: CGFloat) -> CGSize {
        let h: CGFloat
        switch self {
        case .mini: h = Self.baseMiniHeight
        case .compact: h = Self.baseCompactHeight
        case .expanded: h = Self.baseExpandedHeight
        }
        return CGSize(width: (Self.baseWidth * scale).rounded(), height: (h * scale).rounded())
    }

    func cornerRadius(scale: CGFloat) -> CGFloat {
        let base: CGFloat
        switch self {
        case .mini: base = 21
        case .compact: base = 24
        case .expanded: base = 26
        }
        return base * scale
    }

    var hasStashEar: Bool {
        self != .mini
    }

    func stashVisibleCardPeek(scale: CGFloat) -> CGFloat {
        let base: CGFloat
        switch self {
        case .mini: base = 48
        case .compact: base = 26
        case .expanded: base = 30
        }
        return (base * scale).rounded()
    }

    func stashTabHeight(scale: CGFloat) -> CGFloat {
        let base: CGFloat
        switch self {
        case .mini: base = 0
        case .compact: base = 52
        case .expanded: base = 66
        }
        return (base * scale).rounded()
    }

    static func fromMorph(_ level: CGFloat) -> MiniPlayerSizeTier {
        if level < 0.5 { return .mini }
        if level < 1.5 { return .compact }
        return .expanded
    }
}

enum MiniPlayerExpandedSubmode: String, Codable, Equatable, Sendable {
    case artwork
    case lyrics
    case upNext
}

@MainActor
@Observable
final class MiniPlayerPresentationState {
    var sizeTier: MiniPlayerSizeTier = .expanded
    var expandedSubmode: MiniPlayerExpandedSubmode = .artwork
    var isCompactLyricsEnabled = false
    /// `true` when below the screen midpoint (lyrics grow above compact controls);
    /// `false` when above the screen midpoint (lyrics grow below compact controls).
    var compactLyricsAbove = true
    var stashedEdge: PopOutStashEdge?
    var lastStashEdge: PopOutStashEdge = .left
    var isHoveringStashTab = false
    var isOptionHeld = false

    /// Overall proportional scale controlled by the Settings Size slider (`0.75 ... 1.35`, default `1.05`).
    var scale: CGFloat = 1.05

    /// Continuous interactive morph value driven 1:1 by trackpad scroll/pinch gestures AND springs:
    /// `0.0` = Mini, `1.0` = Compact, `2.0` = Expanded. Values `< 0` or `> 2` drive rubber-band overshoot.
    var morphLevel: CGFloat = 2.0
    /// Continuous `0...1` reveal progress for Compact + Lyrics drawer.
    var compactLyricsProgress: CGFloat = 0.0
    /// Continuous `0...1` transition from Expanded Artwork Hero (`0`) to Lyric/Up Next (`1`).
    var expandedOverlayProgress: CGFloat = 0.0

    /// Fixed-canvas size (excluding transparent shadow padding) used during transitions & gestures
    /// so `NSWindow.setFrame` NEVER runs mid-motion — zero WindowServer backing-store stutter.
    var canvasSize: CGSize = MiniPlayerSizeTier.expanded.size(scale: 1.05)
    /// Anchors the morphing card to either the bottom (`true`) or top (`false`) of `canvasSize`.
    var cardAnchorBottom: Bool = true

    var lockedTargetSize: CGSize {
        if sizeTier == .compact && isCompactLyricsEnabled {
            return CGSize(
                width: (MiniPlayerSizeTier.baseWidth * scale).rounded(),
                height: (MiniPlayerSizeTier.baseCompactLyricsHeight * scale).rounded()
            )
        }
        return sizeTier.size(scale: scale)
    }
}

// MARK: - Floating Mini Player Window Controller (Continuous 120 FPS Gesture Engine)

@MainActor
final class MiniPlayerWindowController: NSObject, NSWindowDelegate {
    private static let framePrefKey = BetterLyricsDroplet.miniPlayerFramePrefKey
    private static let wasOpenPrefKey = BetterLyricsDroplet.miniPlayerWasOpenPrefKey
    private static let modePrefKey = BetterLyricsDroplet.miniPlayerModePrefKey

    static let shadowPad: CGFloat = 28
    static let stashTabWidth: CGFloat = 17
    private static let pipEdgeMargin: CGFloat = 16
    private static let dockEdgeMargin: CGFloat = 10

    private struct SavedFrame: Codable {
        let x: Double
        let y: Double
        let width: Double
        let height: Double
    }

    private struct SavedMode: Codable {
        let tier: MiniPlayerSizeTier
        let compactLyrics: Bool
        let submode: MiniPlayerExpandedSubmode
    }

    private final class MiniPlayerPanel: NSPanel {
        var isGestureAllowed: (() -> Bool)?
        var isScrollRegionAtPoint: ((NSPoint) -> Bool)?
        var onScrollGestureDelta: ((CGFloat, NSEvent.Phase, Bool, TimeInterval) -> Void)?
        var onMagnifyGesture: ((CGFloat, NSEvent.Phase, TimeInterval) -> Void)?
        var onOptionModifierChanged: ((Bool) -> Void)?

        override var canBecomeKey: Bool { true }
        override var canBecomeMain: Bool { false }
        override func performDrag(with event: NSEvent) {}
        override func performZoom(_ sender: Any?) {}

        override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
            guard let targetScreen = screen ?? self.screen ?? NSScreen.main else { return frameRect }
            let pad = MiniPlayerWindowController.shadowPad
            var rect = frameRect
            let visible = targetScreen.visibleFrame
            let full = targetScreen.frame
            let cardMaxY = rect.maxY - pad
            let cardMinY = rect.minY + pad
            if cardMaxY > visible.maxY {
                rect.origin.y -= (cardMaxY - visible.maxY)
            }
            if cardMinY < full.minY {
                rect.origin.y += (full.minY - cardMinY)
            }
            return rect
        }

        override func flagsChanged(with event: NSEvent) {
            onOptionModifierChanged?(event.modifierFlags.contains(.option))
            super.flagsChanged(with: event)
        }

        override func sendEvent(_ event: NSEvent) {
            switch event.type {
            case .flagsChanged, .leftMouseDown, .mouseMoved:
                onOptionModifierChanged?(event.modifierFlags.contains(.option))
            case .scrollWheel:
                if isGestureAllowed?() ?? true {
                    let pt = event.locationInWindow
                    if !(isScrollRegionAtPoint?(pt) ?? false) {
                        if event.momentumPhase == [] {
                            let physicalUp = event.isDirectionInvertedFromDevice
                                ? -event.scrollingDeltaY
                                : event.scrollingDeltaY
                            let raw = event.hasPreciseScrollingDeltas ? physicalUp : (physicalUp * 18.0)
                            onScrollGestureDelta?(raw, event.phase, event.hasPreciseScrollingDeltas, event.timestamp)
                            return
                        } else {
                            return
                        }
                    }
                }
            case .magnify:
                if isGestureAllowed?() ?? true {
                    onMagnifyGesture?(event.magnification, event.phase, event.timestamp)
                    return
                }
            default:
                break
            }
            super.sendEvent(event)
        }
    }

    private weak var droplet: BetterLyricsDroplet?
    private var window: MiniPlayerPanel?
    let presentationState = MiniPlayerPresentationState()
    private let browseState = LyricsBrowseState()
    private let interactionFeedback = LyricsInteractionFeedback()
    private let springAnimator = PopOutSpringAnimator()

    private let surfaceToken = UUID()
    private var isRegisteredVisible = false
    private var saveWorkItem: DispatchWorkItem?
    private var trimCanvasWorkItem: DispatchWorkItem?
    private var gestureIdleFinishItem: DispatchWorkItem?
    private var pendingTargetCardRect: NSRect?
    private var isAppTerminating = false
    private var terminateObserver: NSObjectProtocol?
    private var hoverOptionTimer: Timer?

    // Drag & stash state
    private var dragInitialOrigin: NSPoint?
    private var dragInitialScreen: NSPoint?
    private var dragLastScreen: NSPoint?
    private var dragLastTime: TimeInterval = 0
    private var dragVelocity: CGPoint = .zero
    private(set) var isDragging = false

    private var stashInitialOrigin: NSPoint?
    private var stashInitialScreen: NSPoint?
    private var stashDidDrag = false
    private var unstashedCardRect: NSRect?

    // Continuous interactive gesture scrubbing state
    private var isInteractiveGestureActive = false
    private var gestureAnchorBottom = true
    private var gestureCanvasRect: NSRect = .zero
    private var gestureVelocity: CGFloat = 0
    private var gestureLastTimestamp: TimeInterval = 0
    private var gestureStartedWithLyrics = false

    var isOpen: Bool { window?.isVisible == true }

    init(droplet: BetterLyricsDroplet) {
        self.droplet = droplet
        super.init()
        terminateObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.isAppTerminating = true
            }
        }
    }

    func teardownForDeactivate() {
        if let terminateObserver {
            NotificationCenter.default.removeObserver(terminateObserver)
            self.terminateObserver = nil
        }
        close(persistClosed: false)
    }

    func toggle() {
        if isOpen {
            if presentationState.stashedEdge != nil {
                unstash()
            } else {
                close()
            }
        } else {
            open()
        }
    }

    func open(makeKey: Bool = true) {
        guard let droplet else { return }
        droplet.host?.preferences.setValue(true, forKey: Self.wasOpenPrefKey)
        if let existing = window {
            applyFloatingBehavior(to: existing, alwaysOnTop: droplet.miniPlayerAlwaysOnTop)
            presentWindow(existing, alwaysOnTop: droplet.miniPlayerAlwaysOnTop, makeKey: makeKey)
            if presentationState.stashedEdge != nil {
                unstash()
            }
            syncVisibility(true)
            droplet.miniPlayerVisibilityDidChange()
            return
        }

        restoreSavedMode()
        presentationState.scale = droplet.miniPlayerScale
        presentationState.stashedEdge = nil
        presentationState.isHoveringStashTab = false
        presentationState.isOptionHeld = NSEvent.modifierFlags.contains(.option)

        let cardRect = restoredOrDefaultCardFrame()
        presentationState.canvasSize = cardRect.size
        presentationState.cardAnchorBottom = true
        let winRect = windowRect(forCardRect: cardRect)

        let win = MiniPlayerPanel(
            contentRect: winRect,
            styleMask: [.titled, .closable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        win.title = "Better Lyrics Mini Player"
        win.titlebarAppearsTransparent = true
        win.titleVisibility = .hidden
        win.titlebarSeparatorStyle = .none
        win.standardWindowButton(.closeButton)?.isHidden = true
        if let minBtn = win.standardWindowButton(.miniaturizeButton) {
            minBtn.isHidden = true
            minBtn.isEnabled = false
        }
        if let zoomBtn = win.standardWindowButton(.zoomButton) {
            zoomBtn.isHidden = true
            zoomBtn.isEnabled = false
        }

        win.isOpaque = false
        win.backgroundColor = .clear
        win.hasShadow = false
        win.isMovable = false
        win.isMovableByWindowBackground = false
        win.tabbingMode = .disallowed
        win.becomesKeyOnlyIfNeeded = false
        win.hidesOnDeactivate = false
        win.isReleasedWhenClosed = false
        win.acceptsMouseMovedEvents = true
        win.delegate = self

        win.isGestureAllowed = { [weak self] in
            guard let self else { return false }
            return self.presentationState.stashedEdge == nil && !self.isDragging
        }
        win.isScrollRegionAtPoint = { [weak self] point in
            self?.isPointInScrollableSubregion(point) ?? false
        }
        win.onScrollGestureDelta = { [weak self] deltaY, phase, isPrecise, ts in
            self?.handleScrollGesture(deltaY: deltaY, phase: phase, isPrecise: isPrecise, timestamp: ts)
        }
        win.onMagnifyGesture = { [weak self] magnification, phase, ts in
            self?.handleMagnifyGesture(magnification: magnification, phase: phase, timestamp: ts)
        }
        win.onOptionModifierChanged = { [weak self] held in
            self?.setOptionHeld(held)
        }

        applyFloatingBehavior(to: win, alwaysOnTop: droplet.miniPlayerAlwaysOnTop)
        updateCompactLyricsDirection(forCardRect: cardRect, on: win)

        let rootView = MiniPlayerRootView(
            droplet: droplet,
            presentation: presentationState,
            browseState: browseState,
            interactionFeedback: interactionFeedback,
            controller: self
        )
        let hosting = PopOutLyricsWindowController.FixedFirstMouseHostingView(rootView: rootView)
        hosting.wantsLayer = true
        hosting.layer?.backgroundColor = NSColor.clear.cgColor

        let container = NSView(frame: NSRect(origin: .zero, size: winRect.size))
        container.autoresizingMask = [.width, .height]
        hosting.frame = container.bounds
        container.addSubview(hosting)
        win.contentView = container

        window = win
        presentWindow(win, alwaysOnTop: droplet.miniPlayerAlwaysOnTop, makeKey: makeKey)
        syncVisibility(true)
        droplet.miniPlayerVisibilityDidChange()
    }

    func close(persistClosed: Bool = true) {
        if persistClosed {
            droplet?.host?.preferences.setValue(false, forKey: Self.wasOpenPrefKey)
        }
        saveWorkItem?.cancel()
        saveWorkItem = nil
        trimCanvasWorkItem?.cancel()
        trimCanvasWorkItem = nil
        gestureIdleFinishItem?.cancel()
        gestureIdleFinishItem = nil
        pendingTargetCardRect = nil
        isInteractiveGestureActive = false
        springAnimator.stop()
        setWindowHovered(false)

        if let win = window {
            let cardToSave = unstashedCardRect ?? currentVisualCardRect(on: win)
            persistCardFrame(cardToSave)
            persistMode()
            unstashedCardRect = nil
            presentationState.stashedEdge = nil
            presentationState.isHoveringStashTab = false
            win.delegate = nil
            win.orderOut(nil)
            win.contentView = nil
            window = nil
        }

        browseState.cancelTimers()
        browseState.resetLyricsBrowse(animated: false)
        interactionFeedback.hoveredLineID = nil
        interactionFeedback.pressedLineID = nil
        syncVisibility(false)
        droplet?.miniPlayerVisibilityDidChange()
    }

    func updateFloatingPreference(_ alwaysOnTop: Bool) {
        guard let window else { return }
        applyFloatingBehavior(to: window, alwaysOnTop: alwaysOnTop)
    }

    /// Updates the Mini Player's live size cleanly while anchoring to its nearest screen corner
    /// whenever the user drags the Size slider in Settings.
    func updateScalePreference(_ newScale: CGFloat) {
        let clamped = min(1.35, max(0.75, newScale))
        guard abs(presentationState.scale - clamped) > 0.001 else { return }
        finishPendingCanvasTrim()
        springAnimator.stop()

        guard let win = window, presentationState.stashedEdge == nil else {
            presentationState.scale = clamped
            presentationState.canvasSize = presentationState.lockedTargetSize
            return
        }

        let oldCard = currentVisualCardRect(on: win)
        let screen = screenFor(rect: oldCard, fallbackWindow: win)
        let anchorBottom = isBelowScreenMidpoint(cardRect: oldCard, on: win)
        let anchorRight = screen.map { oldCard.midX > $0.frame.midX } ?? false

        presentationState.scale = clamped
        let newSize = presentationState.lockedTargetSize
        let newX = anchorRight ? (oldCard.maxX - newSize.width) : oldCard.minX
        let newY = anchorBottom ? oldCard.minY : (oldCard.maxY - newSize.height)
        let newCard = clampedCardRectToScreen(
            NSRect(x: newX, y: newY, width: newSize.width, height: newSize.height),
            on: win
        )

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        var noAnim = Transaction()
        noAnim.disablesAnimations = true
        withTransaction(noAnim) {
            presentationState.canvasSize = newCard.size
            presentationState.cardAnchorBottom = true
        }
        win.setFrame(windowRect(forCardRect: newCard), display: true)
        win.contentView?.layoutSubtreeIfNeeded()
        CATransaction.commit()
        schedulePersistCardFrame(newCard)
    }

    // MARK: - Side Action Dispatch & Mode Transitions

    func performSideAction(_ action: MiniPlayerSideAction) {
        switch action {
        case .favorite:
            droplet?.controller.toggleLike()
        case .upNext:
            toggleUpNext()
        case .lyrics:
            toggleLyrics()
        case .popOutLyrics:
            droplet?.togglePopOutWindow()
        case .seekBackward:
            droplet?.controller.seekRelative(by: -15)
        case .seekForward:
            droplet?.controller.seekRelative(by: 15)
        case .openPlayer:
            droplet?.controller.openActivePlayerApp()
        case .none:
            break
        }
    }

    func toggleLyrics() {
        guard let win = window else { return }
        let song = droplet?.controller.song
        let lyricsLoaded: Bool = {
            guard let song, song.hasTrack else { return false }
            if case .loaded(let lines, _, _) = song.lyrics, !lines.isEmpty { return true }
            return false
        }()
        let currentlyShowingLyrics = (presentationState.sizeTier == .compact && presentationState.isCompactLyricsEnabled)
            || (presentationState.sizeTier == .expanded && presentationState.expandedSubmode == .lyrics)
        guard lyricsLoaded || currentlyShowingLyrics else { return }

        switch presentationState.sizeTier {
        case .mini:
            let cardNow = currentVisualCardRect(on: win)
            let anchorBottom = isBelowScreenMidpoint(cardRect: cardNow, on: win)
            performMorphTransition(
                nextTier: .compact,
                compactLyrics: true,
                compactLyricsAbove: anchorBottom,
                expandedSubmode: .artwork,
                anchorBottom: anchorBottom,
                animation: MiniPlayerMotion.morph
            )
        case .compact:
            let turningOn = !presentationState.isCompactLyricsEnabled
            let cardNow = currentVisualCardRect(on: win)
            let anchorBottom = turningOn
                ? isBelowScreenMidpoint(cardRect: cardNow, on: win)
                : presentationState.compactLyricsAbove
            performMorphTransition(
                nextTier: .compact,
                compactLyrics: turningOn,
                compactLyricsAbove: anchorBottom,
                expandedSubmode: .artwork,
                anchorBottom: anchorBottom,
                animation: MiniPlayerMotion.morph
            )
        case .expanded:
            let entering = presentationState.expandedSubmode != .lyrics
            withAnimation(MiniPlayerMotion.morph) {
                presentationState.expandedSubmode = entering ? .lyrics : .artwork
                presentationState.expandedOverlayProgress = entering ? 1.0 : 0.0
            }
            persistMode()
        }
    }

    func toggleUpNext() {
        guard let win = window else { return }
        switch presentationState.sizeTier {
        case .expanded:
            let entering = presentationState.expandedSubmode != .upNext
            withAnimation(MiniPlayerMotion.morph) {
                presentationState.expandedSubmode = entering ? .upNext : .artwork
                presentationState.expandedOverlayProgress = entering ? 1.0 : 0.0
            }
            if entering {
                droplet?.controller.refreshQueue()
            }
            persistMode()
        case .mini, .compact:
            let cardNow = currentVisualCardRect(on: win)
            let anchorBottom = isBelowScreenMidpoint(cardRect: cardNow, on: win)
            performMorphTransition(
                nextTier: .expanded,
                compactLyrics: false,
                compactLyricsAbove: anchorBottom,
                expandedSubmode: .upNext,
                anchorBottom: anchorBottom,
                animation: MiniPlayerMotion.morph
            )
            droplet?.controller.refreshQueue()
        }
    }

    func setTier(_ tier: MiniPlayerSizeTier) {
        guard let win = window, presentationState.stashedEdge == nil else { return }
        let cardNow = currentVisualCardRect(on: win)
        let anchorBottom = isBelowScreenMidpoint(cardRect: cardNow, on: win)
        performMorphTransition(
            nextTier: tier,
            compactLyrics: false,
            compactLyricsAbove: anchorBottom,
            expandedSubmode: .artwork,
            anchorBottom: anchorBottom,
            animation: MiniPlayerMotion.morph
        )
    }

    private func performMorphTransition(
        nextTier: MiniPlayerSizeTier,
        compactLyrics: Bool,
        compactLyricsAbove: Bool,
        expandedSubmode: MiniPlayerExpandedSubmode,
        anchorBottom: Bool,
        animation: Animation
    ) {
        guard let win = window else { return }
        springAnimator.stop()
        trimCanvasWorkItem?.cancel()
        trimCanvasWorkItem = nil
        gestureIdleFinishItem?.cancel()
        gestureIdleFinishItem = nil
        isInteractiveGestureActive = false

        let s = presentationState.scale
        let oldCardRect = currentVisualCardRect(on: win)
        let targetSize: CGSize = (nextTier == .compact && compactLyrics)
            ? CGSize(
                width: (MiniPlayerSizeTier.baseWidth * s).rounded(),
                height: (MiniPlayerSizeTier.baseCompactLyricsHeight * s).rounded()
            )
            : nextTier.size(scale: s)

        let rawTargetY = anchorBottom ? oldCardRect.minY : (oldCardRect.maxY - targetSize.height)
        let newCardRect = clampedCardRectToScreen(
            NSRect(x: oldCardRect.minX, y: rawTargetY, width: targetSize.width, height: targetSize.height),
            on: win
        )

        let unionCardRect = oldCardRect.union(newCardRect)
        let oldPinnedBottom = abs(oldCardRect.minY - unionCardRect.minY) <= abs(oldCardRect.maxY - unionCardRect.maxY)
        let newPinnedBottom = abs(newCardRect.minY - unionCardRect.minY) <= abs(newCardRect.maxY - unionCardRect.maxY)

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        var noAnim = Transaction()
        noAnim.disablesAnimations = true
        withTransaction(noAnim) {
            presentationState.canvasSize = unionCardRect.size
            presentationState.cardAnchorBottom = oldPinnedBottom
        }
        let unionWinRect = windowRect(forCardRect: unionCardRect)
        if win.frame != unionWinRect {
            win.setFrame(unionWinRect, display: false)
        }
        win.contentView?.layoutSubtreeIfNeeded()
        CATransaction.commit()
        pendingTargetCardRect = newCardRect

        withAnimation(animation) {
            presentationState.sizeTier = nextTier
            presentationState.morphLevel = nextTier.morphTarget
            presentationState.isCompactLyricsEnabled = compactLyrics
            presentationState.compactLyricsProgress = compactLyrics ? 1.0 : 0.0
            presentationState.compactLyricsAbove = compactLyricsAbove
            presentationState.expandedSubmode = expandedSubmode
            presentationState.expandedOverlayProgress = (nextTier == .expanded && expandedSubmode != .artwork) ? 1.0 : 0.0
            presentationState.cardAnchorBottom = newPinnedBottom
        }
        persistMode()
        schedulePersistCardFrame(newCardRect)

        let trim = DispatchWorkItem { [weak self] in
            self?.finishPendingCanvasTrim()
        }
        trimCanvasWorkItem = trim
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.56, execute: trim)
    }

    private func finishPendingCanvasTrim() {
        trimCanvasWorkItem?.cancel()
        trimCanvasWorkItem = nil
        guard let win = window, let targetCard = pendingTargetCardRect else { return }
        pendingTargetCardRect = nil

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        var noAnim = Transaction()
        noAnim.disablesAnimations = true
        withTransaction(noAnim) {
            presentationState.canvasSize = targetCard.size
            presentationState.cardAnchorBottom = true
        }
        let finalWinRect = windowRect(forCardRect: targetCard)
        if win.frame != finalWinRect {
            win.setFrame(finalWinRect, display: true)
        }
        win.contentView?.layoutSubtreeIfNeeded()
        CATransaction.commit()
    }

    // MARK: - 1:1 Continuous Speed-Matched Trackpad Scroll & Pinch Morphing

    private func handleScrollGesture(deltaY: CGFloat, phase: NSEvent.Phase, isPrecise: Bool, timestamp: TimeInterval) {
        if !isPrecise {
            if deltaY > 6 {
                stepDiscrete(grow: true)
            } else if deltaY < -6 {
                stepDiscrete(grow: false)
            }
            return
        }

        if phase == .began || (!isInteractiveGestureActive && (phase == .changed || phase == [])) {
            beginInteractiveMorphGesture(timestamp: timestamp)
        }
        if phase == .ended || phase == .cancelled {
            finishInteractiveMorphGesture()
            return
        }

        let morphDelta = deltaY / (115.0 * presentationState.scale)
        applyInteractiveMorphDelta(morphDelta, timestamp: timestamp)
        scheduleGestureIdleFinish()
    }

    private func handleMagnifyGesture(magnification: CGFloat, phase: NSEvent.Phase, timestamp: TimeInterval) {
        if phase == .began || (!isInteractiveGestureActive && phase == .changed) {
            beginInteractiveMorphGesture(timestamp: timestamp)
        }
        if phase == .ended || phase == .cancelled {
            finishInteractiveMorphGesture()
            return
        }
        applyInteractiveMorphDelta(magnification * 3.8, timestamp: timestamp)
        scheduleGestureIdleFinish()
    }

    private func stepDiscrete(grow: Bool) {
        guard let win = window else { return }
        let cardNow = currentVisualCardRect(on: win)
        let anchorBottom = isBelowScreenMidpoint(cardRect: cardNow, on: win)
        let cur = presentationState.sizeTier
        if grow {
            switch cur {
            case .mini:
                performMorphTransition(nextTier: .compact, compactLyrics: false, compactLyricsAbove: anchorBottom, expandedSubmode: .artwork, anchorBottom: anchorBottom, animation: MiniPlayerMotion.morph)
            case .compact:
                let sub: MiniPlayerExpandedSubmode = presentationState.isCompactLyricsEnabled ? .lyrics : .artwork
                performMorphTransition(nextTier: .expanded, compactLyrics: false, compactLyricsAbove: anchorBottom, expandedSubmode: sub, anchorBottom: anchorBottom, animation: MiniPlayerMotion.morph)
            case .expanded:
                playDiscreteBoundaryPulse(grow: true)
            }
        } else {
            switch cur {
            case .expanded:
                let keepLyrics = presentationState.expandedSubmode == .lyrics
                performMorphTransition(nextTier: .compact, compactLyrics: keepLyrics, compactLyricsAbove: anchorBottom, expandedSubmode: .artwork, anchorBottom: anchorBottom, animation: MiniPlayerMotion.morph)
            case .compact:
                if presentationState.isCompactLyricsEnabled {
                    performMorphTransition(nextTier: .compact, compactLyrics: false, compactLyricsAbove: anchorBottom, expandedSubmode: .artwork, anchorBottom: anchorBottom, animation: MiniPlayerMotion.morph)
                } else {
                    performMorphTransition(nextTier: .mini, compactLyrics: false, compactLyricsAbove: anchorBottom, expandedSubmode: .artwork, anchorBottom: anchorBottom, animation: MiniPlayerMotion.morph)
                }
            case .mini:
                playDiscreteBoundaryPulse(grow: false)
            }
        }
    }

    private func playDiscreteBoundaryPulse(grow: Bool) {
        guard !LyricsMotion.isReduced else { return }
        let base = presentationState.sizeTier.morphTarget
        withAnimation(.easeOut(duration: 0.11)) {
            presentationState.morphLevel = base + (grow ? 0.34 : -0.34)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.11) { [weak self] in
            guard let self, !self.isInteractiveGestureActive else { return }
            withAnimation(MiniPlayerMotion.elasticSnapBack) {
                self.presentationState.morphLevel = base
            }
        }
    }

    private func beginInteractiveMorphGesture(timestamp: TimeInterval) {
        guard let win = window else { return }
        springAnimator.stop()
        trimCanvasWorkItem?.cancel()
        trimCanvasWorkItem = nil
        gestureIdleFinishItem?.cancel()
        gestureIdleFinishItem = nil

        let cardNow = currentVisualCardRect(on: win)
        let anchorBottom = isBelowScreenMidpoint(cardRect: cardNow, on: win)
        let maxSize = MiniPlayerSizeTier.expanded.size(scale: presentationState.scale)
        let rawCanvasY = anchorBottom ? cardNow.minY : (cardNow.maxY - maxSize.height)
        let fullCanvasRect = clampedCardRectToScreen(
            NSRect(x: cardNow.minX, y: rawCanvasY, width: maxSize.width, height: maxSize.height),
            on: win
        )
        let pinnedBottom = abs(cardNow.minY - fullCanvasRect.minY) <= abs(cardNow.maxY - fullCanvasRect.maxY)

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        var noAnim = Transaction()
        noAnim.disablesAnimations = true
        withTransaction(noAnim) {
            presentationState.canvasSize = fullCanvasRect.size
            presentationState.cardAnchorBottom = pinnedBottom
        }
        let fullWinRect = windowRect(forCardRect: fullCanvasRect)
        if win.frame != fullWinRect {
            win.setFrame(fullWinRect, display: false)
        }
        win.contentView?.layoutSubtreeIfNeeded()
        CATransaction.commit()

        isInteractiveGestureActive = true
        gestureAnchorBottom = pinnedBottom
        gestureCanvasRect = fullCanvasRect
        gestureVelocity = 0
        gestureLastTimestamp = timestamp
        gestureStartedWithLyrics = (presentationState.sizeTier == .compact && presentationState.isCompactLyricsEnabled)
            || (presentationState.sizeTier == .expanded && presentationState.expandedSubmode == .lyrics)
        pendingTargetCardRect = nil
    }

    private func applyInteractiveMorphDelta(_ rawDelta: CGFloat, timestamp: TimeInterval) {
        guard isInteractiveGestureActive else { return }

        let dt = timestamp - gestureLastTimestamp
        if dt > 0.001 && dt < 0.25 {
            let instVel = rawDelta / CGFloat(dt)
            gestureVelocity = gestureVelocity * 0.45 + instVel * 0.55
        }
        gestureLastTimestamp = timestamp

        let cur = presentationState.morphLevel
        let effectiveDelta: CGFloat
        if (cur < 0 && rawDelta < 0) || (cur > 2 && rawDelta > 0) {
            let over = cur < 0 ? -cur : (cur - 2.0)
            let resistance = 1.0 / (1.0 + over * 4.2)
            effectiveDelta = rawDelta * resistance
        } else {
            effectiveDelta = rawDelta
        }

        let next = min(2.42, max(-0.42, cur + effectiveDelta))

        var live = Transaction()
        live.disablesAnimations = true
        withTransaction(live) {
            presentationState.morphLevel = next
            if gestureStartedWithLyrics {
                let cProg = max(0, min(1, 1.0 - abs(next - 1.0) * 1.4))
                let eProg = max(0, min(1, (next - 1.15) / 0.85))
                presentationState.compactLyricsProgress = next <= 1.0 ? max(0, next) : cProg
                presentationState.expandedOverlayProgress = eProg
                if next > 1.25 {
                    presentationState.expandedSubmode = .lyrics
                }
            } else if presentationState.expandedOverlayProgress > 0 && next < 1.95 {
                presentationState.expandedOverlayProgress = max(0, min(1, (next - 1.2) / 0.8))
            }
        }
    }

    private func scheduleGestureIdleFinish() {
        gestureIdleFinishItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            self?.finishInteractiveMorphGesture()
        }
        gestureIdleFinishItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12, execute: item)
    }

    private func finishInteractiveMorphGesture() {
        gestureIdleFinishItem?.cancel()
        gestureIdleFinishItem = nil
        guard isInteractiveGestureActive, window != nil else { return }
        isInteractiveGestureActive = false

        let cur = presentationState.morphLevel
        let vel = gestureVelocity
        let wasRubberBanded = (cur < 0 || cur > 2.0)

        let targetLevel: CGFloat
        if cur < 0 {
            targetLevel = 0.0
        } else if cur > 2.0 {
            targetLevel = 2.0
        } else {
            let projected = min(2.0, max(0.0, cur + vel * 0.14))
            targetLevel = projected.rounded()
        }

        let nextTier = MiniPlayerSizeTier.fromMorph(targetLevel)
        let keepCompactLyrics = (nextTier == .compact) && gestureStartedWithLyrics && cur >= 0.72
        let nextSubmode: MiniPlayerExpandedSubmode = {
            guard nextTier == .expanded else { return .artwork }
            if gestureStartedWithLyrics { return .lyrics }
            return presentationState.expandedSubmode
        }()

        let speed = abs(vel)
        let finishAnimation: Animation
        if LyricsMotion.isReduced {
            finishAnimation = .easeOut(duration: 0.14)
        } else if wasRubberBanded {
            finishAnimation = .spring(response: 0.30, dampingFraction: 0.64)
        } else {
            let normalizedSpeed = min(1.0, max(0.0, speed / 5.5))
            let response = Double(0.44 - normalizedSpeed * 0.20)
            let damping = Double(0.86 - normalizedSpeed * 0.10)
            finishAnimation = .spring(response: response, dampingFraction: damping)
        }

        let s = presentationState.scale
        let finalSize: CGSize = (nextTier == .compact && keepCompactLyrics)
            ? CGSize(
                width: (MiniPlayerSizeTier.baseWidth * s).rounded(),
                height: (MiniPlayerSizeTier.baseCompactLyricsHeight * s).rounded()
            )
            : nextTier.size(scale: s)
        let targetY = gestureAnchorBottom
            ? gestureCanvasRect.minY
            : (gestureCanvasRect.maxY - finalSize.height)
        let finalCardRect = NSRect(x: gestureCanvasRect.minX, y: targetY, width: finalSize.width, height: finalSize.height)
        pendingTargetCardRect = finalCardRect

        withAnimation(finishAnimation) {
            presentationState.sizeTier = nextTier
            presentationState.morphLevel = targetLevel
            presentationState.isCompactLyricsEnabled = keepCompactLyrics
            presentationState.compactLyricsProgress = keepCompactLyrics ? 1.0 : 0.0
            presentationState.compactLyricsAbove = gestureAnchorBottom
            presentationState.expandedSubmode = nextSubmode
            presentationState.expandedOverlayProgress = (nextTier == .expanded && nextSubmode != .artwork) ? 1.0 : 0.0
        }
        persistMode()
        schedulePersistCardFrame(finalCardRect)

        let trimDelay = wasRubberBanded ? 0.50 : 0.62
        let trim = DispatchWorkItem { [weak self] in
            self?.finishPendingCanvasTrim()
        }
        trimCanvasWorkItem = trim
        DispatchQueue.main.asyncAfter(deadline: .now() + trimDelay, execute: trim)
    }

    private func isPointInScrollableSubregion(_ windowPoint: NSPoint) -> Bool {
        guard let win = window, !isInteractiveGestureActive else { return false }
        let pad = Self.shadowPad
        let s = presentationState.scale
        let cardSize = presentationState.lockedTargetSize
        let cardMinY: CGFloat = presentationState.cardAnchorBottom
            ? pad
            : (win.frame.height - pad - cardSize.height)
        let localY = windowPoint.y - cardMinY
        guard localY >= 0 && localY <= cardSize.height else { return false }

        switch presentationState.sizeTier {
        case .mini:
            return false
        case .compact:
            guard presentationState.isCompactLyricsEnabled else { return false }
            let compactH = MiniPlayerSizeTier.baseCompactHeight * s
            let lyricsH = MiniPlayerSizeTier.baseCompactLyricsStageHeight * s
            return presentationState.compactLyricsAbove ? (localY > compactH) : (localY < lyricsH)
        case .expanded:
            guard presentationState.expandedSubmode == .lyrics || presentationState.expandedSubmode == .upNext else {
                return false
            }
            return localY > (88 * s) && localY < (cardSize.height - 70 * s)
        }
    }

    // MARK: - Dragging, 9-Position PiP + Dock Snapping, & Zero-Resize Apple Stashing

    func beginDrag(with event: NSEvent) {
        guard let win = window else { return }
        if isInteractiveGestureActive {
            finishInteractiveMorphGesture()
        }
        finishPendingCanvasTrim()
        springAnimator.stop()
        let screenPt = NSEvent.mouseLocation
        dragInitialOrigin = win.frame.origin
        dragInitialScreen = screenPt
        dragLastScreen = screenPt
        dragLastTime = event.timestamp
        dragVelocity = .zero
        isDragging = true
    }

    func updateDrag(with event: NSEvent) {
        guard isDragging, let win = window, let startOrigin = dragInitialOrigin, let startScreen = dragInitialScreen else {
            return
        }
        let current = NSEvent.mouseLocation
        let dt = event.timestamp - dragLastTime
        if let prev = dragLastScreen, dt > 0.001 && dt < 0.25 {
            let vx = (current.x - prev.x) / dt
            let vy = (current.y - prev.y) / dt
            dragVelocity.x = dragVelocity.x * 0.45 + vx * 0.55
            dragVelocity.y = dragVelocity.y * 0.45 + vy * 0.55
        }
        dragLastScreen = current
        dragLastTime = event.timestamp

        var targetWinOrigin = NSPoint(
            x: startOrigin.x + (current.x - startScreen.x),
            y: startOrigin.y + (current.y - startScreen.y)
        )
        let activeScreen = NSScreen.screens.first(where: { $0.frame.contains(current) }) ?? win.screen ?? NSScreen.main
        if let activeScreen {
            let pad = Self.shadowPad
            let cardH = presentationState.lockedTargetSize.height
            let maxWinY = activeScreen.visibleFrame.maxY - cardH - pad
            let minWinY = activeScreen.frame.minY - pad
            if targetWinOrigin.y > maxWinY { targetWinOrigin.y = maxWinY }
            if targetWinOrigin.y < minWinY { targetWinOrigin.y = minWinY }
        }
        win.setFrameOrigin(targetWinOrigin)
    }

    func endDrag(with event: NSEvent) {
        guard isDragging, let win = window, let startOrigin = dragInitialOrigin else {
            resetDragState()
            return
        }

        let holdFree = event.modifierFlags.contains(.command) || NSEvent.modifierFlags.contains(.command)
        let idle = max(0, event.timestamp - dragLastTime)
        let decay: CGFloat = idle > 0.10 ? 0 : CGFloat(exp(-idle * 24.0))
        let releaseVelocity = CGPoint(x: dragVelocity.x * decay, y: dragVelocity.y * decay)
        let movedDist = hypot(win.frame.origin.x - startOrigin.x, win.frame.origin.y - startOrigin.y)
        let cardNow = currentVisualCardRect(on: win)
        resetDragState()

        guard movedDist >= 2.0 else { return }

        if let stashEdge = detectStashEdge(forCardRect: cardNow, velocity: releaseVelocity, holdFree: holdFree, on: win) {
            stash(window: win, cardRect: cardNow, to: stashEdge)
            return
        }

        if holdFree {
            updateCompactLyricsDirection(forCardRect: cardNow, on: win, animated: true)
            schedulePersistCardFrame(cardNow)
            return
        }

        snapToNearestAnchor(window: win, cardRect: cardNow, velocity: releaseVelocity)
    }

    func beginStashInteraction(with event: NSEvent) {
        guard let win = window else { return }
        springAnimator.stop()
        stashInitialOrigin = win.frame.origin
        stashInitialScreen = NSEvent.mouseLocation
        stashDidDrag = false
        isDragging = true
    }

    func updateStashInteraction(with event: NSEvent) {
        guard let win = window,
              let edge = presentationState.stashedEdge,
              let initialOrigin = stashInitialOrigin,
              let initialScreen = stashInitialScreen else {
            return
        }
        let current = NSEvent.mouseLocation
        let dx = current.x - initialScreen.x
        let dy = current.y - initialScreen.y
        if hypot(dx, dy) >= 4.0 {
            stashDidDrag = true
        }
        let pulledInward = (edge == .right && dx <= -20) || (edge == .left && dx >= 20)
        if pulledInward {
            stashInitialOrigin = nil
            stashInitialScreen = nil
            stashDidDrag = false
            isDragging = false
            unstash()
            return
        }
        let cardNow = currentVisualCardRect(on: win)
        if let screen = screenFor(rect: cardNow, fallbackWindow: win) {
            let pad = Self.shadowPad
            let cardH = presentationState.lockedTargetSize.height
            let minWinY = screen.frame.minY + Self.dockEdgeMargin - pad
            let maxWinY = max(minWinY, screen.visibleFrame.maxY - cardH - Self.dockEdgeMargin - pad)
            let clampedY = min(maxWinY, max(minWinY, initialOrigin.y + dy))
            win.setFrameOrigin(NSPoint(x: initialOrigin.x, y: clampedY))
        }
    }

    func endStashInteraction(with event: NSEvent) {
        let wasDrag = stashDidDrag
        stashInitialOrigin = nil
        stashInitialScreen = nil
        stashDidDrag = false
        isDragging = false
        if !wasDrag {
            unstash()
        }
    }

    func unstash() {
        guard let win = window, let edge = presentationState.stashedEdge else { return }
        let cardNow = currentVisualCardRect(on: win)
        let screen = screenFor(rect: cardNow, fallbackWindow: win)
        let lockedSize = presentationState.lockedTargetSize

        withAnimation(MiniPlayerMotion.morph) {
            presentationState.stashedEdge = nil
            presentationState.isHoveringStashTab = false
        }

        let targetCardRect: NSRect
        if let screen {
            let visible = screen.visibleFrame
            let full = screen.frame
            let w = lockedSize.width
            let h = lockedSize.height
            let bottomDockBand = visible.minY - full.minY
            let inBottomDockBand = bottomDockBand >= 24 && cardNow.minY < visible.minY + 12

            let x: CGFloat
            let y: CGFloat
            if inBottomDockBand {
                x = edge == .left
                    ? full.minX + Self.dockEdgeMargin
                    : max(full.minX + Self.dockEdgeMargin, full.maxX - w - Self.dockEdgeMargin)
                let centeredInDockY = full.minY + (bottomDockBand - h) * 0.5
                y = min(visible.maxY - h, max(full.minY + 6, centeredInDockY))
            } else {
                x = edge == .left
                    ? visible.minX + Self.pipEdgeMargin
                    : max(visible.minX + Self.pipEdgeMargin, visible.maxX - w - Self.pipEdgeMargin)
                let minY = visible.minY + Self.pipEdgeMargin
                let maxY = max(minY, visible.maxY - h - Self.pipEdgeMargin)
                y = min(maxY, max(minY, cardNow.origin.y))
            }
            targetCardRect = NSRect(x: x, y: y, width: w, height: h)
        } else {
            targetCardRect = unstashedCardRect ?? cardNow
        }

        unstashedCardRect = nil
        refreshVisibilityState()

        let targetWinRect = windowRect(forCardRect: targetCardRect)
        springAnimator.animate(
            window: win,
            to: targetWinRect,
            response: 0.36,
            dampingRatio: 0.84,
            onComplete: { [weak self] in
                guard let self, let win = self.window else { return }
                self.updateCompactLyricsDirection(forCardRect: targetCardRect, on: win, animated: true)
                self.schedulePersistCardFrame(targetCardRect)
            }
        )
    }

    private func stash(window win: NSWindow, cardRect: NSRect, to edge: PopOutStashEdge) {
        guard let screen = screenFor(rect: cardRect, fallbackWindow: win) else { return }
        let visible = screen.visibleFrame
        let full = screen.frame

        let restoredX = edge == .left
            ? visible.minX + Self.pipEdgeMargin
            : max(visible.minX + Self.pipEdgeMargin, visible.maxX - cardRect.width - Self.pipEdgeMargin)
        let savedCard = NSRect(x: restoredX, y: cardRect.origin.y, width: cardRect.width, height: cardRect.height)
        unstashedCardRect = savedCard
        schedulePersistCardFrame(savedCard)

        let tier = presentationState.sizeTier
        let peek = tier.stashVisibleCardPeek(scale: presentationState.scale)
        let cardW = cardRect.width
        let cardH = cardRect.height
        let minY = full.minY + Self.dockEdgeMargin
        let maxY = max(minY, visible.maxY - cardH - Self.dockEdgeMargin)
        let targetCardY = min(maxY, max(minY, cardRect.origin.y))
        let targetCardX: CGFloat = edge == .left
            ? (full.minX - cardW + peek)
            : (full.maxX - peek)

        let stashedCardRect = NSRect(x: targetCardX, y: targetCardY, width: cardW, height: cardH)
        let stashedWinRect = windowRect(forCardRect: stashedCardRect)

        presentationState.lastStashEdge = edge
        withAnimation(MiniPlayerMotion.smooth) {
            presentationState.stashedEdge = edge
            presentationState.isHoveringStashTab = false
        }
        refreshVisibilityState()

        springAnimator.animate(
            window: win,
            to: stashedWinRect,
            response: 0.36,
            dampingRatio: 0.88
        )
    }

    private func detectStashEdge(
        forCardRect rect: NSRect,
        velocity: CGPoint,
        holdFree: Bool,
        on win: NSWindow
    ) -> PopOutStashEdge? {
        guard let screen = screenFor(rect: rect, fallbackWindow: win) else { return nil }
        let full = screen.frame
        let overhangThreshold = rect.width * (holdFree ? 0.45 : 0.28)

        let leftOverhang = full.minX - rect.minX
        if !hasAdjacentScreen(from: screen, side: .left) {
            if leftOverhang >= overhangThreshold || (!holdFree && leftOverhang >= 12 && velocity.x <= -380) {
                return .left
            }
        }
        let rightOverhang = rect.maxX - full.maxX
        if !hasAdjacentScreen(from: screen, side: .right) {
            if rightOverhang >= overhangThreshold || (!holdFree && rightOverhang >= 12 && velocity.x >= 380) {
                return .right
            }
        }
        return nil
    }

    private func hasAdjacentScreen(from screen: NSScreen, side: PopOutStashEdge) -> Bool {
        let f = screen.frame
        for other in NSScreen.screens where other != screen {
            let o = other.frame
            guard o.maxY > f.minY + 10 && o.minY < f.maxY - 10 else { continue }
            switch side {
            case .left: if abs(o.maxX - f.minX) <= 8 { return true }
            case .right: if abs(o.minX - f.maxX) <= 8 { return true }
            }
        }
        return false
    }

    private func snapToNearestAnchor(window win: NSWindow, cardRect: NSRect, velocity: CGPoint) {
        let w = cardRect.width
        let h = cardRect.height

        let projDX = min(180, max(-180, velocity.x * 0.08))
        let projDY = min(180, max(-180, velocity.y * 0.08))
        let projectedOrigin = NSPoint(x: cardRect.origin.x + projDX, y: cardRect.origin.y + projDY)
        let projectedCenter = NSPoint(x: projectedOrigin.x + w * 0.5, y: projectedOrigin.y + h * 0.5)

        let screen = NSScreen.screens.first(where: { $0.frame.contains(projectedCenter) })
            ?? screenFor(rect: cardRect, fallbackWindow: win)
        guard let screen else { return }

        let visible = screen.visibleFrame
        let full = screen.frame
        let margin = Self.pipEdgeMargin
        let dockMargin = Self.dockEdgeMargin

        let bottomDockBand = visible.minY - full.minY
        let leftDockBand = visible.minX - full.minX
        let rightDockBand = full.maxX - visible.maxX

        let target: NSPoint
        if bottomDockBand >= 24 && (cardRect.minY < visible.minY + 12 || projectedOrigin.y < visible.minY - 8) {
            let dockLeftX = full.minX + dockMargin
            let dockRightX = max(dockLeftX, full.maxX - w - dockMargin)
            let snapX = projectedCenter.x < full.midX ? dockLeftX : dockRightX
            let centeredInDockY = full.minY + (bottomDockBand - h) * 0.5
            let snapY = min(visible.maxY - h, max(full.minY + 6, centeredInDockY))
            target = NSPoint(x: snapX, y: snapY)
        } else if leftDockBand >= 24 && cardRect.minX < visible.minX + 12 {
            let snapX = full.minX + dockMargin
            let snapY = projectedCenter.y < full.midY
                ? full.minY + dockMargin
                : max(full.minY + dockMargin, visible.maxY - h - dockMargin)
            target = NSPoint(x: snapX, y: snapY)
        } else if rightDockBand >= 24 && cardRect.maxX > visible.maxX - 12 {
            let snapX = max(full.minX + dockMargin, full.maxX - w - dockMargin)
            let snapY = projectedCenter.y < full.midY
                ? full.minY + dockMargin
                : max(full.minY + dockMargin, visible.maxY - h - dockMargin)
            target = NSPoint(x: snapX, y: snapY)
        } else {
            let leftX = visible.minX + margin
            let rightX = max(leftX, visible.maxX - w - margin)
            let centerX = min(rightX, max(leftX, visible.midX - w * 0.5))

            let bottomY = visible.minY + margin
            let topY = max(bottomY, visible.maxY - h - margin)
            let middleY = min(topY, max(bottomY, visible.midY - h * 0.5))

            var bestTarget = NSPoint(x: leftX, y: topY)
            var bestDist = CGFloat.greatestFiniteMagnitude
            for x in [leftX, centerX, rightX] {
                for y in [bottomY, middleY, topY] {
                    let dist = hypot(x - projectedOrigin.x, y - projectedOrigin.y)
                    if dist < bestDist {
                        bestDist = dist
                        bestTarget = NSPoint(x: x, y: y)
                    }
                }
            }
            target = bestTarget
        }

        let finalCardRect = NSRect(origin: target, size: cardRect.size)
        if hypot(target.x - cardRect.origin.x, target.y - cardRect.origin.y) < 1.0 {
            updateCompactLyricsDirection(forCardRect: finalCardRect, on: win, animated: true)
            schedulePersistCardFrame(finalCardRect)
            return
        }

        let finalWinRect = windowRect(forCardRect: finalCardRect)
        springAnimator.animate(
            window: win,
            to: finalWinRect,
            initialVelocity: velocity,
            response: 0.44,
            dampingRatio: 0.90,
            onComplete: { [weak self] in
                guard let self, let win = self.window else { return }
                self.updateCompactLyricsDirection(forCardRect: finalCardRect, on: win, animated: true)
                self.schedulePersistCardFrame(finalCardRect)
            }
        )
    }

    private func resetDragState() {
        dragInitialOrigin = nil
        dragInitialScreen = nil
        dragLastScreen = nil
        dragLastTime = 0
        dragVelocity = .zero
        isDragging = false
    }

    // MARK: - Option Key Tracking (Scoped to Hover & Key Focus)

    func setOptionHeld(_ held: Bool) {
        guard presentationState.isOptionHeld != held else { return }
        withAnimation(.easeOut(duration: 0.14)) {
            presentationState.isOptionHeld = held
        }
    }

    func setWindowHovered(_ hovered: Bool) {
        if hovered {
            setOptionHeld(NSEvent.modifierFlags.contains(.option))
            guard hoverOptionTimer == nil else { return }
            let timer = Timer.scheduledTimer(withTimeInterval: 0.08, repeats: true) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.setOptionHeld(NSEvent.modifierFlags.contains(.option))
                }
            }
            timer.tolerance = 0.03
            RunLoop.main.add(timer, forMode: .common)
            hoverOptionTimer = timer
        } else {
            hoverOptionTimer?.invalidate()
            hoverOptionTimer = nil
            setOptionHeld(false)
        }
    }

    // MARK: - NSWindowDelegate

    func windowShouldZoom(_ window: NSWindow, toFrame newFrame: NSRect) -> Bool { false }

    func windowDidMove(_ notification: Notification) {
        guard !isDragging, !springAnimator.isRunning, trimCanvasWorkItem == nil,
              !isInteractiveGestureActive, presentationState.stashedEdge == nil, let win = window else { return }
        schedulePersistCardFrame(currentVisualCardRect(on: win))
    }

    func windowDidMiniaturize(_ notification: Notification) {
        syncVisibility(false)
    }

    func windowDidDeminiaturize(_ notification: Notification) {
        syncVisibility(true)
    }

    func windowDidChangeOcclusionState(_ notification: Notification) {
        refreshVisibilityState()
    }

    func windowWillClose(_ notification: Notification) {
        close(persistClosed: !isAppTerminating)
    }

    // MARK: - Geometry & Screen Helpers

    private func windowRect(forCardRect cardRect: NSRect) -> NSRect {
        cardRect.insetBy(dx: -Self.shadowPad, dy: -Self.shadowPad)
    }

    private func currentVisualCardRect(on win: NSWindow) -> NSRect {
        if let pending = pendingTargetCardRect {
            return pending
        }
        let pad = Self.shadowPad
        let size = presentationState.lockedTargetSize
        let x = win.frame.minX + pad
        let y = presentationState.cardAnchorBottom
            ? (win.frame.minY + pad)
            : (win.frame.maxY - pad - size.height)
        return NSRect(x: x, y: y, width: size.width, height: size.height)
    }

    private func refreshVisibilityState() {
        guard let window else {
            syncVisibility(false)
            return
        }
        let visible = window.isVisible
            && !window.isMiniaturized
            && window.occlusionState.contains(.visible)
            && presentationState.stashedEdge == nil
        syncVisibility(visible)
    }

    private func applyFloatingBehavior(to win: MiniPlayerPanel, alwaysOnTop: Bool) {
        win.isFloatingPanel = alwaysOnTop
        win.level = alwaysOnTop ? .floating : .normal
        win.collectionBehavior = alwaysOnTop
            ? [.canJoinAllSpaces, .fullScreenAuxiliary, .fullScreenDisallowsTiling, .canJoinAllApplications]
            : [.moveToActiveSpace, .fullScreenNone, .fullScreenDisallowsTiling, .auxiliary]
    }

    private func presentWindow(_ win: NSWindow, alwaysOnTop: Bool, makeKey: Bool = true) {
        if makeKey {
            win.makeKeyAndOrderFront(nil)
        } else {
            win.orderFront(nil)
        }
        if alwaysOnTop {
            win.orderFrontRegardless()
        }
    }

    private func syncVisibility(_ visible: Bool) {
        guard visible != isRegisteredVisible, let droplet else { return }
        isRegisteredVisible = visible
        if visible {
            droplet.controller.registerVisibleSurface(surfaceToken, isShelfWidget: false, needsArtwork: true)
            if presentationState.sizeTier == .expanded && presentationState.expandedSubmode == .upNext {
                droplet.controller.refreshQueue()
            }
        } else {
            droplet.controller.unregisterVisibleSurface(surfaceToken, isShelfWidget: false)
        }
    }

    private func isBelowScreenMidpoint(cardRect: NSRect, on win: NSWindow) -> Bool {
        guard let screen = screenFor(rect: cardRect, fallbackWindow: win) else { return true }
        return cardRect.midY < screen.frame.midY
    }

    private func updateCompactLyricsDirection(forCardRect cardRect: NSRect, on win: NSWindow, animated: Bool = false) {
        let above = isBelowScreenMidpoint(cardRect: cardRect, on: win)
        guard above != presentationState.compactLyricsAbove else { return }
        if animated {
            withAnimation(MiniPlayerMotion.morph) {
                presentationState.compactLyricsAbove = above
            }
        } else {
            presentationState.compactLyricsAbove = above
        }
    }

    private func clampedCardRectToScreen(_ rect: NSRect, on win: NSWindow) -> NSRect {
        guard let screen = screenFor(rect: rect, fallbackWindow: win) else { return rect }
        var out = rect
        let visible = screen.visibleFrame
        let full = screen.frame
        if out.maxY > visible.maxY - 6 {
            out.origin.y = visible.maxY - out.height - 6
        }
        if out.minY < full.minY + 6 {
            out.origin.y = full.minY + 6
        }
        if out.maxX > full.maxX - 6 {
            out.origin.x = full.maxX - out.width - 6
        }
        if out.minX < full.minX + 6 {
            out.origin.x = full.minX + 6
        }
        return out
    }

    private func screenFor(rect: NSRect, fallbackWindow: NSWindow) -> NSScreen? {
        let center = NSPoint(x: rect.midX, y: rect.midY)
        if let containing = NSScreen.screens.first(where: { $0.frame.contains(center) }) {
            return containing
        }
        var bestScreen: NSScreen?
        var bestArea: CGFloat = 0
        for screen in NSScreen.screens {
            let overlap = screen.frame.intersection(rect)
            guard !overlap.isNull, overlap.width > 0, overlap.height > 0 else { continue }
            let area = overlap.width * overlap.height
            if area > bestArea {
                bestArea = area
                bestScreen = screen
            }
        }
        return bestScreen ?? fallbackWindow.screen ?? NSScreen.main ?? NSScreen.screens.first
    }

    // MARK: - Persistence

    private func schedulePersistCardFrame(_ cardRect: NSRect) {
        saveWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.persistCardFrame(cardRect)
        }
        saveWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: work)
    }

    private func persistCardFrame(_ cardRect: NSRect) {
        let saved = SavedFrame(
            x: cardRect.origin.x,
            y: cardRect.origin.y,
            width: cardRect.size.width,
            height: cardRect.size.height
        )
        droplet?.host?.preferences.setValue(saved, forKey: Self.framePrefKey)
    }

    private func persistMode() {
        let saved = SavedMode(
            tier: presentationState.sizeTier,
            compactLyrics: presentationState.isCompactLyricsEnabled,
            submode: presentationState.expandedSubmode
        )
        droplet?.host?.preferences.setValue(saved, forKey: Self.modePrefKey)
    }

    private func restoreSavedMode() {
        if let saved = droplet?.host?.preferences.value(forKey: Self.modePrefKey, as: SavedMode.self) {
            presentationState.sizeTier = saved.tier
            presentationState.morphLevel = saved.tier.morphTarget
            presentationState.isCompactLyricsEnabled = saved.compactLyrics
            presentationState.compactLyricsProgress = saved.compactLyrics ? 1.0 : 0.0
            presentationState.expandedSubmode = saved.submode
            presentationState.expandedOverlayProgress = (saved.tier == .expanded && saved.submode != .artwork) ? 1.0 : 0.0
        } else {
            presentationState.sizeTier = .expanded
            presentationState.morphLevel = 2.0
            presentationState.isCompactLyricsEnabled = false
            presentationState.compactLyricsProgress = 0.0
            presentationState.expandedSubmode = .artwork
            presentationState.expandedOverlayProgress = 0.0
        }
    }

    private func restoredOrDefaultCardFrame() -> NSRect {
        let lockedSize = presentationState.lockedTargetSize
        let screenFrames = NSScreen.screens.map(\.frame)
        if let saved = droplet?.host?.preferences.value(forKey: Self.framePrefKey, as: SavedFrame.self) {
            let candidate = NSRect(
                x: saved.x,
                y: saved.y,
                width: lockedSize.width,
                height: lockedSize.height
            )
            if screenFrames.contains(where: { $0.intersects(candidate.insetBy(dx: 16, dy: 16)) }) {
                return candidate
            }
        }
        let screenFrame = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame
            ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        return NSRect(
            x: screenFrame.maxX - lockedSize.width - 20,
            y: screenFrame.minY + 20,
            width: lockedSize.width,
            height: lockedSize.height
        )
    }
}

// MARK: - Continuous 1:1 Morphing Unified Scene (Apple HIG Concentricity + Exact Alignment)

struct MiniPlayerRootView: View {
    @ObservedObject var droplet: BetterLyricsDroplet
    let presentation: MiniPlayerPresentationState
    let browseState: LyricsBrowseState
    let interactionFeedback: LyricsInteractionFeedback
    let controller: MiniPlayerWindowController?

    @Environment(\.colorScheme) private var colorScheme
    @State private var isCardHovered = false
    @State private var isMiniWaveformHovered = false

    private var song: LyricsPlaybackModel { droplet.controller.song }
    private var isStashed: Bool { presentation.stashedEdge != nil }
    private var isLiveActive: Bool {
        (controller == nil || droplet.isMiniPlayerOpen) && !isStashed
    }
    private var hasAvailableLyrics: Bool {
        guard song.hasTrack else { return false }
        if case .loaded(let lines, _, _) = song.lyrics, !lines.isEmpty {
            return true
        }
        return false
    }

    private func lerp(_ a: CGFloat, _ b: CGFloat, _ t: CGFloat) -> CGFloat {
        a + (b - a) * t
    }

    var body: some View {
        let pad = controller != nil ? MiniPlayerWindowController.shadowPad : 0
        let canvas = presentation.canvasSize
        let m = presentation.morphLevel
        let rubberScale: CGFloat = {
            if m < 0 { return max(0.92, 1.0 + m * 0.16) }
            if m > 2.0 { return min(1.08, 1.0 + (m - 2.0) * 0.16) }
            return 1.0
        }()

        ZStack(alignment: presentation.cardAnchorBottom ? .bottom : .top) {
            unifiedCardView(morphLevel: m)
                .scaleEffect(
                    x: rubberScale,
                    y: rubberScale,
                    anchor: presentation.cardAnchorBottom ? .bottom : .top
                )
        }
        .frame(width: canvas.width, height: canvas.height, alignment: presentation.cardAnchorBottom ? .bottom : .top)
        .padding(pad)
        .frame(
            width: canvas.width + pad * 2,
            height: canvas.height + pad * 2,
            alignment: .center
        )
    }

    // MARK: - Unified Continuous Morphing Card

    @ViewBuilder
    private func unifiedCardView(morphLevel m: CGFloat) -> some View {
        let sc = presentation.scale
        let t01 = min(1.0, max(0.0, m))           // 0 = Mini, 1 = Compact
        let t12 = min(1.0, max(0.0, m - 1.0))     // 0 = Compact, 1 = Expanded
        let s = min(1.0, max(0.0, presentation.expandedOverlayProgress))
        let cL = min(1.0, max(0.0, presentation.compactLyricsProgress))

        let cardW = (MiniPlayerSizeTier.baseWidth * sc).rounded()
        let miniH = MiniPlayerSizeTier.baseMiniHeight * sc
        let compactH = MiniPlayerSizeTier.baseCompactHeight * sc
        let expandedH = MiniPlayerSizeTier.baseExpandedHeight * sc
        let compactLyricsStageH = MiniPlayerSizeTier.baseCompactLyricsStageHeight * sc

        let baseH = lerp(lerp(miniH, compactH, t01), expandedH, t12)
        let compactLyricsExtra = cL * t01 * (1.0 - t12) * compactLyricsStageH
        let cardH = baseH + compactLyricsExtra
        let radius = lerp(lerp(21 * sc, 24 * sc, t01), 26 * sc, t12)

        let compactBaseY: CGFloat = presentation.compactLyricsAbove ? compactLyricsExtra : 0
        let isMostlyExpanded = (t12 > 0.5)
        let isMostlyMini = (t01 < 0.35)
        let submode = presentation.expandedSubmode

        // Stash ear geometry: smoothly emerges into the transparent shadow margin when stashed.
        let activeEdge = presentation.stashedEdge ?? presentation.lastStashEdge
        let tier = MiniPlayerSizeTier.fromMorph(m)
        let showEar = isStashed && tier.hasStashEar
        let earW: CGFloat = showEar ? MiniPlayerWindowController.stashTabWidth : 0
        let totalW = cardW + earW
        let shape = AppleStashShape(
            edge: activeEdge,
            cornerRadius: radius,
            earProtrusion: earW,
            tabHeight: tier.stashTabHeight(scale: sc)
        )
        let contentOffsetX: CGFloat = (showEar && activeEdge == .right) ? earW : 0

        // Apple HIG concentric coordinates (innerCornerRadius = outerCornerRadius - padding)
        let m01ArtX = lerp(12 * sc, 14 * sc, t01)
        let m01ArtY = lerp(12 * sc, compactBaseY + 14 * sc, t01)
        let m01ArtDim = lerp(48 * sc, 50 * sc, t01)
        let m01ArtR = lerp(9 * sc, 10 * sc, t01)

        let expArtX = lerp(0, 15 * sc, s)
        let expArtY = lerp(0, 15 * sc, s)
        let expArtDim = lerp(cardW, 46 * sc, s)
        let expArtR = lerp(0, 11 * sc, s)

        let artX = lerp(m01ArtX, expArtX, t12)
        let artY = lerp(m01ArtY, expArtY, t12)
        let artDim = lerp(m01ArtDim, expArtDim, t12)
        let artR = lerp(m01ArtR, expArtR, t12)
        let heroBottomFade = Double(min(1.0, t12 * 1.15) * (1.0 - s))

        // Smooth non-overlapping meta trajectory across all states & mid-morphs!
        let metaX = lerp(lerp(72 * sc, 76 * sc, t01), lerp(16 * sc, 72 * sc, s), t12)
        let metaY = lerp(lerp(18 * sc, compactBaseY + 20 * sc, t01), lerp(262 * sc, 19 * sc, s), t12)
        let metaWidth = max(72 * sc, cardW - metaX - 54 * sc)

        let waveBox = 36 * sc
        let waveX = cardW - 14 * sc - waveBox
        let waveY = lerp(lerp(18 * sc, compactBaseY + 21 * sc, t01), lerp(263 * sc, 20 * sc, s), t12)

        let controlsAlpha = Double(min(1.0, max(0.0, (t01 - 0.16) / 0.84)))
        let controlsBlur: CGFloat = LyricsMotion.isReduced ? 0 : CGFloat(1.0 - controlsAlpha) * 6.0
        let progressY = lerp(lerp(52 * sc, compactBaseY + 77 * sc, t01), 314 * sc, t12)
        let transportY = lerp(lerp(74 * sc, compactBaseY + 104 * sc, t01), 342 * sc, t12)

        let titleInk: Color = isMostlyExpanded
            ? Color.white.opacity(song.hasTrack ? 0.98 : 0.68)
            : (colorScheme == .dark ? Color.white : Color.black).opacity(song.hasTrack ? 0.96 : 0.62)
        let artistInk: Color = isMostlyExpanded
            ? Color.white.opacity(0.68)
            : (colorScheme == .dark ? Color.white : Color.black).opacity(0.54)

        ZStack(alignment: .topLeading) {
            // LAYER 0: Pure Droppy Panel Surface (constant settled cornerRadius — zero 120Hz glass flicker)
            // + Smooth Blurred Album Art Cross-Fade
            ZStack {
                DroppyPanelSurface(cornerRadius: presentation.sizeTier.cornerRadius(scale: sc))

                ZStack {
                    ProgressiveFadeArtworkView(
                        image: song.artworkBlurredImage ?? song.artworkImage,
                        revision: song.artworkRevision,
                        isPlaying: song.isPlaying,
                        isActive: isLiveActive,
                        cornerRadius: 0,
                        isHero: true
                    )
                    LinearGradient(
                        colors: [
                            Color.black.opacity(0.16 * Double(s)),
                            Color.black.opacity(0.06 + 0.16 * Double(s)),
                            Color.black.opacity(0.22 + 0.08 * Double(s)),
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                }
                .opacity(Double(t12))
            }
            .frame(width: totalW, height: cardH)

            // LAYER 1: Persistent Continuous Player Interior (explicit `.topLeading` alignment prevents vertical centering shift!)
            ZStack(alignment: .topLeading) {
                if let controller, !isStashed {
                    MiniPlayerDragCatcher(controller: controller)
                        .frame(width: cardW, height: cardH)
                }

                // Persistent Single Album Artwork
                ProgressiveFadeArtworkView(
                    image: song.artworkImage,
                    revision: song.artworkRevision,
                    isPlaying: song.isPlaying,
                    isActive: isLiveActive,
                    cornerRadius: artR,
                    isHero: isMostlyExpanded && s < 0.5,
                    heroBottomFade: heroBottomFade
                )
                .frame(width: artDim, height: artDim)
                .shadow(color: Color.black.opacity(0.24 * Double(t12 * s)), radius: 8 * sc, y: 3 * sc)
                .offset(x: artX, y: artY)
                .allowsHitTesting(false)

                // Compact + Lyrics Region (Fixed layout height — ZERO re-layout while card grows!)
                if cL > 0.02 && t12 < 0.85 {
                    let lyricsOpacity = Double(cL * t01 * (1.0 - t12))
                    let lyricsBlur: CGFloat = LyricsMotion.isReduced ? 0 : CGFloat(1.0 - lyricsOpacity) * 6.0
                    let lyricsY: CGFloat = presentation.compactLyricsAbove ? 0 : (compactH + 1)
                    let dividerY: CGFloat = presentation.compactLyricsAbove ? (compactLyricsStageH - 1) : compactH

                    LyricsViewportHost(
                        song: song,
                        browseState: browseState,
                        interactionFeedback: interactionFeedback,
                        isOpen: isLiveActive && lyricsOpacity > 0.5,
                        inkBase: nil,
                        fontScale: LyricsLayout.miniPlayerFontScale * sc,
                        dragController: nil,
                        onRetry: { droplet.controller.retryLyrics() },
                        onSeek: { droplet.controller.seek(to: $0) }
                    )
                    .padding(.horizontal, 4 * sc)
                    .padding(.vertical, 4 * sc)
                    .frame(width: cardW, height: compactLyricsStageH - 1)
                    .opacity(lyricsOpacity)
                    .blur(radius: lyricsBlur)
                    .allowsHitTesting(lyricsOpacity > 0.6 && !isStashed)
                    .offset(x: 0, y: lyricsY)

                    Rectangle()
                        .fill((colorScheme == .dark ? Color.white : Color.black).opacity(0.14 * lyricsOpacity))
                        .frame(width: cardW - 28 * sc, height: 1)
                        .offset(x: 14 * sc, y: dividerY)
                        .allowsHitTesting(false)
                }

                // Expanded Lyric / Up Next Middle Region
                if s > 0.02 && t12 > 0.25 {
                    let overlayAlpha = Double(s * min(1.0, (t12 - 0.25) / 0.75))
                    let overlayBlur: CGFloat = LyricsMotion.isReduced ? 0 : CGFloat(1.0 - overlayAlpha) * 7.0

                    Group {
                        if submode == .lyrics {
                            LyricsViewportHost(
                                song: song,
                                browseState: browseState,
                                interactionFeedback: interactionFeedback,
                                isOpen: isLiveActive && overlayAlpha > 0.5,
                                inkBase: .white,
                                fontScale: LyricsLayout.miniPlayerFontScale * sc,
                                dragController: nil,
                                onRetry: { droplet.controller.retryLyrics() },
                                onSeek: { droplet.controller.seek(to: $0) }
                            )
                            .padding(.horizontal, 4 * sc)
                        } else {
                            upNextQueueView(scale: sc)
                        }
                    }
                    .frame(width: cardW, height: 238 * sc)
                    .opacity(overlayAlpha)
                    .blur(radius: overlayBlur)
                    .allowsHitTesting(overlayAlpha > 0.6 && !isStashed)
                    .offset(x: 0, y: 70 * sc)
                }

                // Persistent Single Track Meta
                VStack(alignment: .leading, spacing: 2 * sc) {
                    HStack(spacing: 5 * sc) {
                        Text(song.hasTrack ? song.title : "Nothing Playing")
                            .font(.system(size: (isMostlyExpanded ? 15 : 14.5) * sc, weight: .semibold))
                            .foregroundStyle(titleInk)
                            .lineLimit(1)
                            .truncationMode(.tail)

                        if !isMostlyMini && song.hasTrack && song.isExplicit {
                            ExplicitBadgeView(usePlusLighter: isMostlyExpanded, scale: sc)
                        }
                    }

                    Text(song.hasTrack ? (song.artist.isEmpty ? "Unknown Artist" : song.artist) : "Apple Music · Spotify · Kaset")
                        .font(.system(size: (isMostlyExpanded ? 13 : 12.5) * sc, weight: .medium))
                        .foregroundStyle(artistInk)
                        .blendMode(isMostlyExpanded ? .plusLighter : .normal)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                .frame(width: metaWidth, alignment: .leading)
                .offset(x: metaX, y: metaY)
                .allowsHitTesting(false)

                // Persistent Single 7-Bar Live Waveform (+ Mini Hover Blur → Pause/Play Overlay)
                let showMiniPause = isMostlyMini && (isCardHovered || isMiniWaveformHovered) && song.hasTrack && !isStashed
                ZStack {
                    LiveWaveformView(
                        isPlaying: song.isPlaying,
                        isActive: isLiveActive,
                        leadingColor: isMostlyExpanded ? Color.white.opacity(0.76) : song.artworkSecondaryColor,
                        trailingColor: isMostlyExpanded ? Color.white.opacity(0.76) : song.artworkAccentColor,
                        barCount: 7,
                        barWidth: 2.3 * sc,
                        barSpacing: 2.1 * sc,
                        maxHeight: 22 * sc
                    )
                    .frame(width: 30 * sc, height: 24 * sc)
                    .blendMode(isMostlyExpanded ? .plusLighter : .normal)
                    .blur(radius: showMiniPause ? 4.5 : 0)
                    .opacity(showMiniPause ? 0.42 : 1.0)
                    .scaleEffect(showMiniPause ? 1.06 : 1.0)

                    if showMiniPause {
                        Image(systemName: song.isPlaying ? "pause.fill" : "play.fill")
                            .font(.system(size: 16.5 * sc, weight: .bold))
                            .foregroundStyle(colorScheme == .dark ? Color.white : Color.black)
                            .shadow(color: Color.black.opacity(0.45), radius: 4, y: 1)
                            .transition(.opacity.combined(with: .scale(scale: 0.8)))
                    }
                }
                .frame(width: waveBox, height: waveBox)
                .overlay {
                    if isMostlyMini && song.hasTrack && !isStashed {
                        MiniPlayerClickCatcher(
                            helpText: song.isPlaying ? "Pause" : "Play",
                            isEnabled: true,
                            onHoverChanged: { isMiniWaveformHovered = $0 },
                            onPressChanged: { _ in },
                            onClick: { droplet.controller.togglePlayPause() }
                        )
                    }
                }
                .animation(.easeOut(duration: 0.15), value: showMiniPause)
                .offset(x: waveX, y: waveY)

                // Persistent Single Solid-Color Progress Bar (NO gradient!)
                MiniPlayerProgressBar(
                    song: song,
                    isActive: isLiveActive && controlsAlpha > 0.2,
                    solidFillColor: isMostlyExpanded ? nil : song.artworkAccentColor,
                    usePlusLighter: isMostlyExpanded,
                    scale: sc,
                    onSeek: { droplet.controller.seek(to: $0) }
                )
                .frame(width: cardW - 32 * sc, height: 18 * sc)
                .opacity(controlsAlpha)
                .blur(radius: controlsBlur)
                .allowsHitTesting(controlsAlpha > 0.6 && !isStashed)
                .offset(x: 16 * sc, y: progressY)

                // Persistent Single Bold 5-Button Transport Bar (Editable Left & Right Side Slots!)
                transportBar(
                    usePlusLighter: isMostlyExpanded,
                    isLyricsActive: isMostlyExpanded ? (submode == .lyrics && s > 0.5) : (cL > 0.5),
                    isUpNextActive: isMostlyExpanded && (submode == .upNext && s > 0.5),
                    scale: sc
                )
                .frame(width: cardW - 32 * sc, height: 38 * sc)
                .opacity(controlsAlpha)
                .blur(radius: controlsBlur)
                .allowsHitTesting(controlsAlpha > 0.6 && !isStashed)
                .offset(x: 16 * sc, y: transportY)
            }
            .frame(width: cardW, height: cardH, alignment: .topLeading)
            .offset(x: contentOffsetX)
            .opacity(isStashed ? 0.0 : 1.0)
            .allowsHitTesting(!isStashed)

            // LAYER 2: Clean Blurred + Darker Stashed Silhouette & Crisp Chevron (zero unblurred NSView bleed!)
            if isStashed {
                ZStack(alignment: .topLeading) {
                    if !isMostlyExpanded {
                        // Blurred dark preview of Mini / Compact artwork + soft ghost controls
                        HStack(spacing: 12 * sc) {
                            ProgressiveFadeArtworkView(
                                image: song.artworkBlurredImage ?? song.artworkImage,
                                revision: song.artworkRevision,
                                isPlaying: false,
                                isActive: false,
                                cornerRadius: 10 * sc,
                                isHero: false
                            )
                            .frame(width: 46 * sc, height: 46 * sc)
                            .opacity(0.65)
                            VStack(alignment: .leading, spacing: 6 * sc) {
                                Capsule().fill(Color.white.opacity(0.32)).frame(width: 96 * sc, height: 7 * sc)
                                Capsule().fill(Color.white.opacity(0.18)).frame(width: 62 * sc, height: 6 * sc)
                            }
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 16 * sc)
                        .padding(.top, 14 * sc)
                        .blur(radius: 11)
                    }

                    Color.black.opacity(isMostlyExpanded ? 0.26 : 0.36)
                        .frame(width: totalW, height: cardH)
                }
                .frame(width: totalW, height: cardH, alignment: .topLeading)
                .allowsHitTesting(false)
                .transition(.opacity)

                let symbol = activeEdge == .left ? "chevron.compact.right" : "chevron.compact.left"
                let chevX: CGFloat = {
                    if showEar {
                        return activeEdge == .left ? cardW : 0
                    }
                    return activeEdge == .left ? (cardW - 32 * sc) : (4 * sc)
                }()

                Image(systemName: symbol)
                    .font(.system(size: (showEar ? 16.5 : 17.5) * sc, weight: .bold))
                    .foregroundStyle(Color.white.opacity(presentation.isHoveringStashTab ? 0.98 : 0.88))
                    .frame(width: showEar ? earW : 28 * sc, height: cardH)
                    .offset(x: chevX, y: 0)
                    .allowsHitTesting(false)
                    .transition(.opacity)

                if let controller {
                    MiniPlayerStashCatcher(controller: controller) { hovering in
                        presentation.isHoveringStashTab = hovering
                    }
                    .frame(width: totalW, height: cardH)
                }
            }
        }
        .frame(width: totalW, height: cardH, alignment: .topLeading)
        .clipShape(shape)
        // Outer-only ambient shadow with oversized compositing frame & over-punched `.destinationOut`
        // so ZERO 1px black outline ever appears around translucent Liquid Glass!
        .background {
            ZStack {
                shape
                    .fill(Color.black.opacity(0.36))
                    .frame(width: max(8, totalW - 3), height: max(8, cardH - 3))
                    .shadow(
                        color: Color.black.opacity(isStashed ? 0.18 : 0.24),
                        radius: isStashed ? 10 : 16,
                        x: 0,
                        y: isStashed ? 3 : 7
                    )
                ZStack {
                    shape.fill(Color.black)
                    shape.stroke(Color.black, lineWidth: 2.0)
                }
                .frame(width: totalW, height: cardH)
                .blendMode(.destinationOut)
            }
            .frame(width: totalW + 64, height: cardH + 64)
            .compositingGroup()
            .allowsHitTesting(false)
        }
        .offset(x: (showEar && activeEdge == .right) ? -earW * 0.5 : (showEar ? earW * 0.5 : 0))
        .dropletContextMenu("Mini Player") { contextMenuItems }
        .onHover { hovering in
            isCardHovered = hovering
            controller?.setWindowHovered(hovering)
            if !hovering {
                isMiniWaveformHovered = false
            }
        }
    }

    // MARK: - Right-Click Context Menu

    private var contextMenuItems: [DropletLiquidMenuItem] {
        [
            DropletLiquidMenuItem(
                title: "Mini",
                systemImage: "rectangle.compress.vertical",
                isSelected: presentation.sizeTier == .mini
            ) {
                controller?.setTier(.mini)
            },
            DropletLiquidMenuItem(
                title: "Compact",
                systemImage: "rectangle.split.1x2",
                isSelected: presentation.sizeTier == .compact
            ) {
                controller?.setTier(.compact)
            },
            DropletLiquidMenuItem(
                title: "Expanded",
                systemImage: "rectangle.expand.vertical",
                isSelected: presentation.sizeTier == .expanded
            ) {
                controller?.setTier(.expanded)
            },
            DropletLiquidMenuItem(
                title: "Float above windows",
                systemImage: droplet.miniPlayerAlwaysOnTop ? "pin.fill" : "pin",
                isSelected: droplet.miniPlayerAlwaysOnTop,
                beginsGroup: true
            ) {
                droplet.miniPlayerAlwaysOnTopBinding.wrappedValue.toggle()
            },
            DropletLiquidMenuItem(
                title: "Close mini player",
                systemImage: "xmark.circle",
                beginsGroup: true
            ) {
                controller?.close()
            },
        ]
    }

    // MARK: - Shared Bold 5-Button Transport Bar (Editable Left & Right Side Slots)

    @ViewBuilder
    private func transportBar(
        usePlusLighter: Bool,
        isLyricsActive: Bool,
        isUpNextActive: Bool,
        scale sc: CGFloat
    ) -> some View {
        let primaryInk: Color = usePlusLighter ? .white : (colorScheme == .dark ? .white : .black)

        HStack(spacing: 0) {
            MiniPlayerSideSlotButton(
                primaryAction: droplet.miniPlayerLeftAction,
                alternateAction: droplet.miniPlayerLeftAltAction,
                isOptionHeld: presentation.isOptionHeld,
                song: song,
                hasAvailableLyrics: hasAvailableLyrics,
                isLyricsActive: isLyricsActive,
                isUpNextActive: isUpNextActive,
                isPopOutOpen: droplet.isPopOutOpen,
                usePlusLighter: usePlusLighter,
                scale: sc
            ) { action in
                controller?.performSideAction(action)
            }

            Spacer(minLength: 0)

            MiniPlayerGlyphButton(
                systemImage: "backward.fill",
                fontSize: 21 * sc,
                weight: .semibold,
                hitSize: 36 * sc,
                foreground: primaryInk,
                usePlusLighter: false,
                isDisabled: !song.hasTrack,
                helpText: "Previous"
            ) {
                droplet.controller.previousTrack()
            }

            Spacer(minLength: 0)

            MiniPlayerGlyphButton(
                systemImage: song.isPlaying ? "pause.fill" : "play.fill",
                fontSize: 28 * sc,
                weight: .bold,
                hitSize: 40 * sc,
                foreground: primaryInk,
                usePlusLighter: false,
                isDisabled: !song.hasTrack,
                helpText: song.isPlaying ? "Pause" : "Play"
            ) {
                droplet.controller.togglePlayPause()
            }

            Spacer(minLength: 0)

            MiniPlayerGlyphButton(
                systemImage: "forward.fill",
                fontSize: 21 * sc,
                weight: .semibold,
                hitSize: 36 * sc,
                foreground: primaryInk,
                usePlusLighter: false,
                isDisabled: !song.hasTrack,
                helpText: "Next"
            ) {
                droplet.controller.nextTrack()
            }

            Spacer(minLength: 0)

            MiniPlayerSideSlotButton(
                primaryAction: droplet.miniPlayerRightAction,
                alternateAction: droplet.miniPlayerRightAltAction,
                isOptionHeld: presentation.isOptionHeld,
                song: song,
                hasAvailableLyrics: hasAvailableLyrics,
                isLyricsActive: isLyricsActive,
                isUpNextActive: isUpNextActive,
                isPopOutOpen: droplet.isPopOutOpen,
                usePlusLighter: usePlusLighter,
                scale: sc
            ) { action in
                controller?.performSideAction(action)
            }
        }
    }

    // MARK: - Up Next ("Playing Next") View

    @ViewBuilder
    private func upNextQueueView(scale sc: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 7 * sc) {
            Text("Playing Next")
                .font(.system(size: 11 * sc, weight: .semibold))
                .foregroundStyle(Color.white.opacity(0.64))
                .blendMode(.plusLighter)
                .padding(.horizontal, 16 * sc)
                .padding(.top, 2 * sc)

            if song.isLoadingQueue && song.upNextQueue.isEmpty {
                VStack(spacing: 8 * sc) {
                    ProgressView()
                        .controlSize(.small)
                        .tint(.white)
                    Text("Loading queue…")
                        .font(.system(size: 12 * sc, weight: .medium))
                        .foregroundStyle(Color.white.opacity(0.62))
                        .blendMode(.plusLighter)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if !song.supportsQueue {
                VStack(spacing: 6 * sc) {
                    Image(systemName: "list.bullet")
                        .font(.system(size: 20 * sc, weight: .medium))
                        .foregroundStyle(Color.white.opacity(0.48))
                        .blendMode(.plusLighter)
                    Text("Up Next isn't exposed by \(song.sourceApp?.displayName ?? "this player")")
                        .font(.system(size: 12 * sc, weight: .medium))
                        .foregroundStyle(Color.white.opacity(0.65))
                        .blendMode(.plusLighter)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 20 * sc)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if song.upNextQueue.isEmpty {
                VStack(spacing: 6 * sc) {
                    Image(systemName: "music.note.list")
                        .font(.system(size: 20 * sc, weight: .medium))
                        .foregroundStyle(Color.white.opacity(0.48))
                        .blendMode(.plusLighter)
                    Text("No upcoming tracks")
                        .font(.system(size: 12.5 * sc, weight: .medium))
                        .foregroundStyle(Color.white.opacity(0.65))
                        .blendMode(.plusLighter)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView(.vertical, showsIndicators: false) {
                    LazyVStack(spacing: 5 * sc) {
                        ForEach(song.upNextQueue) { item in
                            UpNextTrackRow(
                                item: item,
                                scale: sc,
                                onPlay: { droplet.controller.playQueueItem(item) },
                                onRemove: { droplet.controller.removeFromQueue(item) }
                            )
                        }
                    }
                    .padding(.horizontal, 12 * sc)
                    .padding(.vertical, 2 * sc)
                }
                .mask(
                    LinearGradient(
                        stops: [
                            .init(color: .white, location: 0.0),
                            .init(color: .white, location: 0.86),
                            .init(color: .clear, location: 1.0),
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )
            }
        }
    }
}

// MARK: - Up Next Row

private struct UpNextTrackRow: View {
    let item: QueueTrackItem
    let scale: CGFloat
    let onPlay: () -> Void
    let onRemove: () -> Void

    @State private var isHovered = false

    var body: some View {
        HStack(spacing: 10 * scale) {
            QueueThumbnailView(url: item.artworkURL, scale: scale)
                .allowsHitTesting(false)

            VStack(alignment: .leading, spacing: 1.5 * scale) {
                Text(item.title)
                    .font(.system(size: 13 * scale, weight: .semibold))
                    .foregroundStyle(Color.white.opacity(0.96))
                    .lineLimit(1)
                    .truncationMode(.tail)

                if !item.artist.isEmpty {
                    Text(item.artist)
                        .font(.system(size: 11.5 * scale, weight: .medium))
                        .foregroundStyle(Color.white.opacity(0.62))
                        .blendMode(.plusLighter)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
            .allowsHitTesting(false)

            Spacer(minLength: 4)

            HStack(spacing: 6 * scale) {
                Image(systemName: isHovered ? "play.fill" : "text.line.first.and.arrowtriangle.forward")
                    .font(.system(size: 12 * scale, weight: .medium))
                    .foregroundStyle(Color.white.opacity(isHovered ? 0.90 : 0.56))
                    .blendMode(.plusLighter)
                    .frame(width: 18 * scale, height: 18 * scale)
                    .allowsHitTesting(false)

                if item.canRemove {
                    ZStack {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 14 * scale, weight: .medium))
                            .foregroundStyle(Color.white.opacity(isHovered ? 0.80 : 0.54))
                            .blendMode(.plusLighter)
                    }
                    .frame(width: 22 * scale, height: 22 * scale)
                    .overlay {
                        MiniPlayerClickCatcher(
                            helpText: "Remove from queue",
                            isEnabled: true,
                            onHoverChanged: { _ in },
                            onPressChanged: { _ in },
                            onClick: onRemove
                        )
                    }
                }
            }
        }
        .padding(.horizontal, 6 * scale)
        .padding(.vertical, 4 * scale)
        .background(
            RoundedRectangle(cornerRadius: 10 * scale, style: .continuous)
                .fill(Color.white.opacity(isHovered ? 0.14 : 0.001))
                .blendMode(.plusLighter)
        )
        .contentShape(Rectangle())
        .onHover { isHovered = $0 }
        .onTapGesture { onPlay() }
        .animation(.easeOut(duration: 0.12), value: isHovered)
    }
}

// MARK: - AppKit Drag & Stash Catchers

private struct MiniPlayerDragCatcher: NSViewRepresentable {
    let controller: MiniPlayerWindowController

    func makeNSView(context: Context) -> MiniPlayerDragNSView {
        let view = MiniPlayerDragNSView(frame: .zero)
        view.controller = controller
        return view
    }

    func updateNSView(_ nsView: MiniPlayerDragNSView, context: Context) {
        nsView.controller = controller
    }
}

private final class MiniPlayerDragNSView: NSView {
    weak var controller: MiniPlayerWindowController?

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        if event.modifierFlags.contains(.control) {
            super.mouseDown(with: event)
            return
        }
        controller?.beginDrag(with: event)
    }

    override func mouseDragged(with event: NSEvent) {
        controller?.updateDrag(with: event)
    }

    override func mouseUp(with event: NSEvent) {
        controller?.endDrag(with: event)
    }
}

private struct MiniPlayerStashCatcher: NSViewRepresentable {
    let controller: MiniPlayerWindowController
    let onHoverChanged: (Bool) -> Void

    func makeNSView(context: Context) -> MiniPlayerStashNSView {
        let view = MiniPlayerStashNSView(frame: .zero)
        view.controller = controller
        view.onHoverChanged = onHoverChanged
        return view
    }

    func updateNSView(_ nsView: MiniPlayerStashNSView, context: Context) {
        nsView.controller = controller
        nsView.onHoverChanged = onHoverChanged
    }
}

private final class MiniPlayerStashNSView: NSView {
    weak var controller: MiniPlayerWindowController?
    var onHoverChanged: ((Bool) -> Void)?
    private var tracking: NSTrackingArea?
    private var isShowingPointingCursor = false

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) {
        onHoverChanged?(true)
        if !isShowingPointingCursor {
            NSCursor.pointingHand.set()
            isShowingPointingCursor = true
        }
    }

    override func mouseExited(with event: NSEvent) {
        onHoverChanged?(false)
        if isShowingPointingCursor {
            NSCursor.arrow.set()
            isShowingPointingCursor = false
        }
    }

    override func mouseDown(with event: NSEvent) {
        controller?.beginStashInteraction(with: event)
    }

    override func mouseDragged(with event: NSEvent) {
        controller?.updateStashInteraction(with: event)
    }

    override func mouseUp(with event: NSEvent) {
        if isShowingPointingCursor {
            NSCursor.arrow.set()
            isShowingPointingCursor = false
        }
        controller?.endStashInteraction(with: event)
    }
}
