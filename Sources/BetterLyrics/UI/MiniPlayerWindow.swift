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

enum MiniPlayerVerticalAnchor: String, Codable, Equatable, Sendable {
    case top
    case center
    case bottom

    var swiftUIAlignment: Alignment {
        switch self {
        case .top: return .top
        case .center: return .center
        case .bottom: return .bottom
        }
    }
}

enum MiniPlayerHorizontalAnchor: String, Codable, Equatable, Sendable {
    case leading
    case center
    case trailing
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
    var isStashAnimating = false
    var isOptionHeld = false
    var isSurfaceVisible = false
    /// `true` while enabled but automatically collapsed/hidden because nothing is currently playing.
    var isCollapsedForIdle = false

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
    /// Anchors the morphing card to top, vertical center, or bottom of `canvasSize` matching its snapped edge.
    var verticalAnchor: MiniPlayerVerticalAnchor = .bottom
    /// Tracks snapped horizontal edge (left / center / right) so rubber-band overshoot anchors to the exact corner.
    var horizontalAnchor: MiniPlayerHorizontalAnchor = .trailing
    /// Continuous vertical offset inside `canvasSize` for edge-clamped transitions (zero alignment teleport).
    var cardExtraOffsetY: CGFloat = 0

    /// Exact 9-point UnitPoint matching whichever corner, edge, or screen center the player is snapped to.
    var anchorUnitPoint: UnitPoint {
        switch (horizontalAnchor, verticalAnchor) {
        case (.leading, .top): return .topLeading
        case (.center, .top): return .top
        case (.trailing, .top): return .topTrailing
        case (.leading, .center): return .leading
        case (.center, .center): return .center
        case (.trailing, .center): return .trailing
        case (.leading, .bottom): return .bottomLeading
        case (.center, .bottom): return .bottom
        case (.trailing, .bottom): return .bottomTrailing
        }
    }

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

    static let shadowPad: CGFloat = 36
    static let stashVisibleWidth: CGFloat = 42
    static let stashOffscreenBleed: CGFloat = 20
    static let stashTabWidth: CGFloat = stashVisibleWidth + stashOffscreenBleed
    static let stashTabHeight: CGFloat = 112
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
        private var scrollResizesPlayer: Bool?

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

        override func sendEvent(_ event: NSEvent) {
            switch event.type {
            case .flagsChanged, .leftMouseDown, .mouseMoved:
                onOptionModifierChanged?(event.modifierFlags.contains(.option))
            case .scrollWheel:
                if event.momentumPhase != [] {
                    let consume = scrollResizesPlayer == true
                    if event.momentumPhase.contains(.ended) || event.momentumPhase.contains(.cancelled) {
                        scrollResizesPlayer = nil
                    }
                    if consume { return }
                } else {
                    let phase = event.phase
                    let resizeAtPointer = (isGestureAllowed?() ?? true)
                        && !(isScrollRegionAtPoint?(event.locationInWindow) ?? false)
                    if phase != [] && (phase.contains(.began) || phase.contains(.mayBegin) || scrollResizesPlayer == nil) {
                        scrollResizesPlayer = resizeAtPointer
                    }
                    // Keep a trackpad sequence with its original target, even if the
                    // player's card changes size under the pointer during the gesture.
                    let shouldResize = phase == [] ? resizeAtPointer : scrollResizesPlayer == true
                    if shouldResize {
                        let delta = event.scrollingDeltaY * (event.isDirectionInvertedFromDevice ? -1 : 1)
                        let raw = event.hasPreciseScrollingDeltas ? delta : delta * 18
                        onScrollGestureDelta?(raw, phase, event.hasPreciseScrollingDeltas, event.timestamp)
                        return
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
    private let backgroundWatchToken = UUID()
    private var isUserEnabled = false
    private var isRegisteredVisible = false
    private var isRegisteredBackgroundWatch = false
    private var isWindowHovered = false
    private var saveWorkItem: DispatchWorkItem?
    private var trimCanvasWorkItem: DispatchWorkItem?
    private var gestureIdleFinishItem: DispatchWorkItem?
    private var idleCollapseWorkItem: DispatchWorkItem?
    private var idleOrderOutWorkItem: DispatchWorkItem?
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
    private var gestureAnchor: MiniPlayerVerticalAnchor = .bottom
    private var gestureCanvasRect: NSRect = .zero
    private var gestureVelocity: CGFloat = 0
    private var gestureLastTimestamp: TimeInterval = 0
    private var gestureStartedWithLyrics = false

    var isOpen: Bool { isUserEnabled }

    private var shouldBeVisibleForPlayback: Bool {
        guard let song = droplet?.controller.song else { return false }
        return song.hasTrack && song.isPlaying
    }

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
        if isUserEnabled {
            if presentationState.stashedEdge != nil && !presentationState.isCollapsedForIdle {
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
        isUserEnabled = true
        droplet.host?.preferences.setValue(true, forKey: Self.wasOpenPrefKey)
        syncBackgroundWatch(true)

        if let existing = window {
            applyFloatingBehavior(to: existing, alwaysOnTop: droplet.miniPlayerAlwaysOnTop)
            if shouldBeVisibleForPlayback {
                revealFromIdleCollapse(makeKey: makeKey)
                if presentationState.stashedEdge != nil {
                    unstash()
                }
            } else {
                droplet.controller.refreshNow()
            }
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
        presentationState.verticalAnchor = .bottom
        let winRect = windowRect(forCardRect: cardRect)

        let win = MiniPlayerPanel(
            contentRect: winRect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        win.title = "Better Lyrics Mini Player"
        win.isOpaque = false
        win.backgroundColor = .clear
        win.hasShadow = false
        win.isMovable = false
        win.isMovableByWindowBackground = false
        win.tabbingMode = .disallowed
        win.becomesKeyOnlyIfNeeded = true
        win.hidesOnDeactivate = false
        win.isReleasedWhenClosed = false
        win.acceptsMouseMovedEvents = true
        win.delegate = self

        win.isGestureAllowed = { [weak self] in
            guard let self else { return false }
            return self.presentationState.stashedEdge == nil && !self.isDragging && !self.presentationState.isCollapsedForIdle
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
        updateSnappedAnchors(forCardRect: cardRect, on: win)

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
        if shouldBeVisibleForPlayback {
            presentationState.isCollapsedForIdle = false
            presentWindow(win, alwaysOnTop: droplet.miniPlayerAlwaysOnTop, makeKey: makeKey)
            refreshVisibilityState()
        } else {
            // Stay collapsed off-screen until a song actually starts playing.
            presentationState.isCollapsedForIdle = true
            syncVisibility(false)
            droplet.controller.refreshNow()
        }
        droplet.miniPlayerVisibilityDidChange()
    }

    func close(persistClosed: Bool = true) {
        isUserEnabled = false
        if persistClosed {
            droplet?.host?.preferences.setValue(false, forKey: Self.wasOpenPrefKey)
        }
        syncBackgroundWatch(false)
        saveWorkItem?.cancel()
        saveWorkItem = nil
        trimCanvasWorkItem?.cancel()
        trimCanvasWorkItem = nil
        gestureIdleFinishItem?.cancel()
        gestureIdleFinishItem = nil
        idleCollapseWorkItem?.cancel()
        idleCollapseWorkItem = nil
        idleOrderOutWorkItem?.cancel()
        idleOrderOutWorkItem = nil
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
            presentationState.isCollapsedForIdle = false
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

    // MARK: - Auto-Collapse When Nothing Is Playing

    func handlePlaybackStateChanged() {
        guard isUserEnabled, let song = droplet?.controller.song else { return }

        if song.hasTrack && song.isPlaying {
            idleCollapseWorkItem?.cancel()
            idleCollapseWorkItem = nil
            idleOrderOutWorkItem?.cancel()
            idleOrderOutWorkItem = nil
            if presentationState.isCollapsedForIdle || window?.isVisible != true {
                revealFromIdleCollapse(makeKey: false)
            }
            return
        }

        if !song.hasTrack {
            // Stopped / music app quit: collapse right away.
            collapseForIdleNow()
            return
        }

        // Paused (`song.hasTrack && !song.isPlaying`):
        // If already hidden, stay hidden; if visible, wait briefly (and defer while pointer hovers
        // so clicking Pause → Play never yanks the player out from under the cursor).
        guard window?.isVisible == true && !presentationState.isCollapsedForIdle else { return }
        if !isWindowHovered {
            scheduleIdleCollapse(after: 2.0)
        }
    }

    private func scheduleIdleCollapse(after delay: TimeInterval) {
        idleCollapseWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self, self.isUserEnabled, !self.shouldBeVisibleForPlayback, !self.isWindowHovered else { return }
            self.collapseForIdleNow()
        }
        idleCollapseWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }

    private func collapseForIdleNow() {
        idleCollapseWorkItem?.cancel()
        idleCollapseWorkItem = nil
        idleOrderOutWorkItem?.cancel()
        idleOrderOutWorkItem = nil

        guard let win = window else { return }
        guard win.isVisible || !presentationState.isCollapsedForIdle else {
            syncVisibility(false)
            return
        }

        withAnimation(MiniPlayerMotion.smooth) {
            presentationState.isCollapsedForIdle = true
        }

        let orderOut = DispatchWorkItem { [weak self] in
            guard let self, let win = self.window, self.presentationState.isCollapsedForIdle else { return }
            win.orderOut(nil)
            self.setWindowHovered(false)
            self.syncVisibility(false)
        }
        idleOrderOutWorkItem = orderOut
        DispatchQueue.main.asyncAfter(deadline: .now() + (LyricsMotion.isReduced ? 0.16 : 0.28), execute: orderOut)
    }

    private func revealFromIdleCollapse(makeKey: Bool) {
        idleCollapseWorkItem?.cancel()
        idleCollapseWorkItem = nil
        idleOrderOutWorkItem?.cancel()
        idleOrderOutWorkItem = nil

        guard isUserEnabled, let droplet, let win = window else { return }
        applyFloatingBehavior(to: win, alwaysOnTop: droplet.miniPlayerAlwaysOnTop)

        if !win.isVisible {
            var noAnim = Transaction()
            noAnim.disablesAnimations = true
            withTransaction(noAnim) {
                presentationState.isCollapsedForIdle = true
            }
            presentWindow(win, alwaysOnTop: droplet.miniPlayerAlwaysOnTop, makeKey: makeKey)
        }

        withAnimation(MiniPlayerMotion.morph) {
            presentationState.isCollapsedForIdle = false
        }
        refreshVisibilityState()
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
            if presentationState.stashedEdge == nil {
                presentationState.canvasSize = presentationState.lockedTargetSize
            }
            return
        }

        let oldCard = currentVisualCardRect(on: win)
        let vAnchor = verticalAnchor(forCardRect: oldCard, on: win)
        let hAnchor = horizontalAnchor(forCardRect: oldCard, on: win)

        presentationState.scale = clamped
        let newSize = presentationState.lockedTargetSize
        let newX: CGFloat = {
            switch hAnchor {
            case .leading: return oldCard.minX
            case .center: return oldCard.midX - newSize.width * 0.5
            case .trailing: return oldCard.maxX - newSize.width
            }
        }()
        let newY: CGFloat = {
            switch vAnchor {
            case .bottom: return oldCard.minY
            case .center: return oldCard.midY - newSize.height * 0.5
            case .top: return oldCard.maxY - newSize.height
            }
        }()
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
            presentationState.verticalAnchor = vAnchor
            presentationState.horizontalAnchor = hAnchor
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
        case .shuffle:
            droplet?.controller.toggleShuffle()
        case .repeatMode:
            droplet?.controller.cycleRepeat()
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
        case .mini, .compact:
            let cardNow = currentVisualCardRect(on: win)
            let anchor = verticalAnchor(forCardRect: cardNow, on: win)
            performMorphTransition(
                nextTier: .expanded,
                compactLyrics: false,
                compactLyricsAbove: anchor != .top,
                expandedSubmode: .lyrics,
                anchor: anchor,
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
            persistMode()
        case .mini, .compact:
            let cardNow = currentVisualCardRect(on: win)
            let anchor = verticalAnchor(forCardRect: cardNow, on: win)
            performMorphTransition(
                nextTier: .expanded,
                compactLyrics: false,
                compactLyricsAbove: anchor != .top,
                expandedSubmode: .upNext,
                anchor: anchor,
                animation: MiniPlayerMotion.morph
            )
        }
    }

    func setTier(_ tier: MiniPlayerSizeTier) {
        guard let win = window, presentationState.stashedEdge == nil else { return }
        let cardNow = currentVisualCardRect(on: win)
        let anchor = verticalAnchor(forCardRect: cardNow, on: win)
        performMorphTransition(
            nextTier: tier,
            compactLyrics: false,
            compactLyricsAbove: anchor != .top,
            expandedSubmode: .artwork,
            anchor: anchor,
            animation: MiniPlayerMotion.morph
        )
    }

    private func performMorphTransition(
        nextTier: MiniPlayerSizeTier,
        compactLyrics: Bool,
        compactLyricsAbove: Bool,
        expandedSubmode: MiniPlayerExpandedSubmode,
        anchor: MiniPlayerVerticalAnchor,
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
        let hAnchor = horizontalAnchor(forCardRect: oldCardRect, on: win)
        let targetSize: CGSize = (nextTier == .compact && compactLyrics)
            ? CGSize(
                width: (MiniPlayerSizeTier.baseWidth * s).rounded(),
                height: (MiniPlayerSizeTier.baseCompactLyricsHeight * s).rounded()
            )
            : nextTier.size(scale: s)

        let rawTargetY: CGFloat = {
            switch anchor {
            case .bottom: return oldCardRect.minY
            case .center: return oldCardRect.midY - targetSize.height * 0.5
            case .top: return oldCardRect.maxY - targetSize.height
            }
        }()
        let newCardRect = clampedCardRectToScreen(
            NSRect(x: oldCardRect.minX, y: rawTargetY, width: targetSize.width, height: targetSize.height),
            on: win
        )

        let unionCardRect = oldCardRect.union(newCardRect)
        let oldNaturalTopY = naturalTopY(cardHeight: oldCardRect.height, canvasHeight: unionCardRect.height, anchor: anchor)
        let oldActualTopY = unionCardRect.maxY - oldCardRect.maxY
        let oldExtraOffsetY = oldActualTopY - oldNaturalTopY

        let newNaturalTopY = naturalTopY(cardHeight: newCardRect.height, canvasHeight: unionCardRect.height, anchor: anchor)
        let newActualTopY = unionCardRect.maxY - newCardRect.maxY
        let newExtraOffsetY = newActualTopY - newNaturalTopY

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        var noAnim = Transaction()
        noAnim.disablesAnimations = true
        withTransaction(noAnim) {
            presentationState.canvasSize = unionCardRect.size
            presentationState.verticalAnchor = anchor
            presentationState.horizontalAnchor = hAnchor
            presentationState.cardExtraOffsetY = oldExtraOffsetY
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
            presentationState.cardExtraOffsetY = newExtraOffsetY
        }
        persistMode()
        schedulePersistCardFrame(newCardRect)

        let trim = DispatchWorkItem { [weak self] in
            self?.finishPendingCanvasTrim()
        }
        trimCanvasWorkItem = trim
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.85, execute: trim)
    }

    private func finishPendingCanvasTrim() {
        trimCanvasWorkItem?.cancel()
        trimCanvasWorkItem = nil
        guard !isInteractiveGestureActive, !isDragging, let win = window, let targetCard = pendingTargetCardRect else { return }
        pendingTargetCardRect = nil

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        var noAnim = Transaction()
        noAnim.disablesAnimations = true
        withTransaction(noAnim) {
            presentationState.canvasSize = targetCard.size
            presentationState.cardExtraOffsetY = 0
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

        if phase.contains(.ended) || phase.contains(.cancelled) {
            finishInteractiveMorphGesture()
            return
        }
        guard phase == [] || phase.contains(.began) || phase.contains(.changed) else { return }
        if !isInteractiveGestureActive { beginInteractiveMorphGesture(timestamp: timestamp) }

        // Balance finger travel proportionally across Mini↔Compact (82pt) vs Compact↔Expanded (242pt).
        let tierSpan: CGFloat = presentationState.morphLevel < 1.0 ? 105.0 : 175.0
        let morphDelta = deltaY / (tierSpan * presentationState.scale)
        applyInteractiveMorphDelta(morphDelta, timestamp: timestamp)
        if phase == [] { scheduleGestureIdleFinish() }
    }

    private func handleMagnifyGesture(magnification: CGFloat, phase: NSEvent.Phase, timestamp: TimeInterval) {
        if phase.contains(.ended) || phase.contains(.cancelled) {
            finishInteractiveMorphGesture()
            return
        }
        guard phase == [] || phase.contains(.began) || phase.contains(.changed) else { return }
        if !isInteractiveGestureActive { beginInteractiveMorphGesture(timestamp: timestamp) }
        applyInteractiveMorphDelta(magnification * 3.8, timestamp: timestamp)
        if phase == [] { scheduleGestureIdleFinish() }
    }

    private func stepDiscrete(grow: Bool) {
        guard let win = window else { return }
        let cardNow = currentVisualCardRect(on: win)
        let anchor = verticalAnchor(forCardRect: cardNow, on: win)
        let lyricsAbove = anchor != .top
        let cur = presentationState.sizeTier
        if grow {
            switch cur {
            case .mini:
                performMorphTransition(nextTier: .compact, compactLyrics: false, compactLyricsAbove: lyricsAbove, expandedSubmode: .artwork, anchor: anchor, animation: MiniPlayerMotion.morph)
            case .compact:
                let sub: MiniPlayerExpandedSubmode = presentationState.isCompactLyricsEnabled ? .lyrics : .artwork
                performMorphTransition(nextTier: .expanded, compactLyrics: false, compactLyricsAbove: lyricsAbove, expandedSubmode: sub, anchor: anchor, animation: MiniPlayerMotion.morph)
            case .expanded:
                playDiscreteBoundaryPulse(grow: true)
            }
        } else {
            switch cur {
            case .expanded:
                performMorphTransition(nextTier: .compact, compactLyrics: false, compactLyricsAbove: lyricsAbove, expandedSubmode: .artwork, anchor: anchor, animation: MiniPlayerMotion.morph)
            case .compact:
                performMorphTransition(nextTier: .mini, compactLyrics: false, compactLyricsAbove: lyricsAbove, expandedSubmode: .artwork, anchor: anchor, animation: MiniPlayerMotion.morph)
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
        let vAnchor = verticalAnchor(forCardRect: cardNow, on: win)
        let hAnchor = horizontalAnchor(forCardRect: cardNow, on: win)
        let maxSize = MiniPlayerSizeTier.expanded.size(scale: presentationState.scale)
        let rawCanvasY: CGFloat = {
            switch vAnchor {
            case .bottom: return cardNow.minY
            case .center: return cardNow.midY - maxSize.height * 0.5
            case .top: return cardNow.maxY - maxSize.height
            }
        }()
        let fullCanvasRect = clampedCardRectToScreen(
            NSRect(x: cardNow.minX, y: rawCanvasY, width: maxSize.width, height: maxSize.height),
            on: win
        )
        let initialNaturalTopY = naturalTopY(cardHeight: cardNow.height, canvasHeight: fullCanvasRect.height, anchor: vAnchor)
        let initialActualTopY = fullCanvasRect.maxY - cardNow.maxY
        let initialExtraOffsetY = initialActualTopY - initialNaturalTopY

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        var noAnim = Transaction()
        noAnim.disablesAnimations = true
        withTransaction(noAnim) {
            presentationState.canvasSize = fullCanvasRect.size
            presentationState.verticalAnchor = vAnchor
            presentationState.horizontalAnchor = hAnchor
            presentationState.cardExtraOffsetY = initialExtraOffsetY
        }
        let fullWinRect = windowRect(forCardRect: fullCanvasRect)
        if win.frame != fullWinRect {
            win.setFrame(fullWinRect, display: false)
        }
        win.contentView?.layoutSubtreeIfNeeded()
        CATransaction.commit()

        isInteractiveGestureActive = true
        gestureAnchor = vAnchor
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
            let resistance = 1.0 / (1.0 + over * 4.8)
            effectiveDelta = rawDelta * resistance
        } else {
            effectiveDelta = rawDelta
        }

        let next = min(2.42, max(-0.42, cur + effectiveDelta))

        var live = Transaction()
        live.disablesAnimations = true
        withTransaction(live) {
            presentationState.morphLevel = next
            presentationState.compactLyricsProgress = 0
            if gestureStartedWithLyrics {
                let eProg = max(0, min(1, (next - 1.15) / 0.85))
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
        let keepCompactLyrics = false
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
            finishAnimation = .spring(response: 0.34, dampingFraction: 0.72)
        } else {
            let normalizedSpeed = min(1.0, max(0.0, speed / 5.5))
            let response = Double(0.42 - normalizedSpeed * 0.18)
            let damping = Double(0.88 - normalizedSpeed * 0.08)
            finishAnimation = .spring(response: response, dampingFraction: damping)
        }

        let s = presentationState.scale
        let finalSize: CGSize = (nextTier == .compact && keepCompactLyrics)
            ? CGSize(
                width: (MiniPlayerSizeTier.baseWidth * s).rounded(),
                height: (MiniPlayerSizeTier.baseCompactLyricsHeight * s).rounded()
            )
            : nextTier.size(scale: s)
        let targetY: CGFloat = {
            switch gestureAnchor {
            case .bottom: return gestureCanvasRect.minY
            case .center: return gestureCanvasRect.midY - finalSize.height * 0.5
            case .top: return gestureCanvasRect.maxY - finalSize.height
            }
        }()
        let finalCardRect = NSRect(x: gestureCanvasRect.minX, y: targetY, width: finalSize.width, height: finalSize.height)
        pendingTargetCardRect = finalCardRect

        withAnimation(finishAnimation) {
            presentationState.sizeTier = nextTier
            presentationState.morphLevel = targetLevel
            presentationState.isCompactLyricsEnabled = keepCompactLyrics
            presentationState.compactLyricsProgress = keepCompactLyrics ? 1.0 : 0.0
            presentationState.compactLyricsAbove = (gestureAnchor != .top)
            presentationState.expandedSubmode = nextSubmode
            presentationState.expandedOverlayProgress = (nextTier == .expanded && nextSubmode != .artwork) ? 1.0 : 0.0
            presentationState.cardExtraOffsetY = 0
        }
        persistMode()
        schedulePersistCardFrame(finalCardRect)

        let trimDelay = wasRubberBanded ? 0.75 : 0.85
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
        let cardMinY: CGFloat = {
            switch presentationState.verticalAnchor {
            case .bottom: return pad
            case .center: return (win.frame.height - cardSize.height) * 0.5
            case .top: return win.frame.height - pad - cardSize.height
            }
        }()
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
            stash(window: win, cardRect: cardNow, velocity: releaseVelocity, to: stashEdge)
            return
        }

        if holdFree {
            updateCompactLyricsDirection(forCardRect: cardNow, on: win, animated: true)
            updateSnappedAnchors(forCardRect: cardNow, on: win)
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
            let tabH = Self.stashTabHeight
            let minWinY = screen.frame.minY + Self.dockEdgeMargin - pad
            let maxWinY = max(minWinY, screen.visibleFrame.maxY - tabH - Self.dockEdgeMargin - pad)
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
        let pad = Self.shadowPad
        let tabCardRect = NSRect(
            x: win.frame.minX + pad,
            y: win.frame.minY + pad,
            width: max(Self.stashTabWidth, win.frame.width - pad * 2),
            height: max(Self.stashTabHeight, win.frame.height - pad * 2)
        )
        let screen = screenFor(rect: tabCardRect, fallbackWindow: win)
        let lockedSize = presentationState.lockedTargetSize

        presentationState.isStashAnimating = true
        withAnimation(.easeOut(duration: 0.20)) {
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
            let inBottomDockBand = bottomDockBand >= 24 && tabCardRect.minY < visible.minY + 12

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
                let idealY = tabCardRect.midY - h * 0.5
                let minY = visible.minY + Self.pipEdgeMargin
                let maxY = max(minY, visible.maxY - h - Self.pipEdgeMargin)
                y = min(maxY, max(minY, idealY))
            }
            targetCardRect = NSRect(x: x, y: y, width: w, height: h)
        } else {
            targetCardRect = unstashedCardRect ?? NSRect(origin: tabCardRect.origin, size: lockedSize)
        }

        unstashedCardRect = nil
        refreshVisibilityState()

        let targetWinRect = windowRect(forCardRect: targetCardRect)
        springAnimator.animate(
            window: win,
            to: targetWinRect,
            response: 0.40,
            dampingRatio: 0.88,
            onStep: { [weak self] stepWin in
                guard let self else { return }
                let stepSize = CGSize(
                    width: max(Self.stashTabWidth, stepWin.width - pad * 2),
                    height: max(48, stepWin.height - pad * 2)
                )
                var noAnim = Transaction()
                noAnim.disablesAnimations = true
                withTransaction(noAnim) {
                    self.presentationState.canvasSize = stepSize
                    self.presentationState.verticalAnchor = .bottom
                    self.presentationState.cardExtraOffsetY = 0
                }
            },
            onComplete: { [weak self] in
                guard let self, let win = self.window else { return }
                var noAnim = Transaction()
                noAnim.disablesAnimations = true
                withTransaction(noAnim) {
                    self.presentationState.isStashAnimating = false
                    self.presentationState.canvasSize = targetCardRect.size
                    self.presentationState.cardExtraOffsetY = 0
                }
                self.updateCompactLyricsDirection(forCardRect: targetCardRect, on: win, animated: true)
                self.updateSnappedAnchors(forCardRect: targetCardRect, on: win)
                self.schedulePersistCardFrame(targetCardRect)
            }
        )
    }

    private func stash(window win: NSWindow, cardRect: NSRect, velocity: CGPoint = .zero, to edge: PopOutStashEdge) {
        guard let screen = screenFor(rect: cardRect, fallbackWindow: win) else { return }
        let visible = screen.visibleFrame
        let full = screen.frame

        let restoredX = edge == .left
            ? visible.minX + Self.pipEdgeMargin
            : max(visible.minX + Self.pipEdgeMargin, visible.maxX - cardRect.width - Self.pipEdgeMargin)
        let savedCard = NSRect(x: restoredX, y: cardRect.origin.y, width: cardRect.width, height: cardRect.height)
        unstashedCardRect = savedCard
        schedulePersistCardFrame(savedCard)

        let tabW = Self.stashTabWidth
        let tabH = Self.stashTabHeight
        let minY = full.minY + Self.dockEdgeMargin
        let maxY = max(minY, visible.maxY - tabH - Self.dockEdgeMargin)
        let targetTabY = min(maxY, max(minY, cardRect.midY - tabH * 0.5))
        let targetTabX: CGFloat = edge == .right
            ? (full.maxX - Self.stashVisibleWidth)
            : (full.minX - Self.stashOffscreenBleed)

        let stashedCardRect = NSRect(x: targetTabX, y: targetTabY, width: tabW, height: tabH)
        let stashedWinRect = windowRect(forCardRect: stashedCardRect)
        let pad = Self.shadowPad

        presentationState.lastStashEdge = edge
        presentationState.isStashAnimating = true
        withAnimation(.easeOut(duration: 0.18)) {
            presentationState.stashedEdge = edge
            presentationState.isHoveringStashTab = false
        }
        refreshVisibilityState()

        springAnimator.animate(
            window: win,
            to: stashedWinRect,
            initialVelocity: velocity,
            response: 0.40,
            dampingRatio: 0.90,
            onStep: { [weak self] stepWin in
                guard let self else { return }
                let stepSize = CGSize(
                    width: max(Self.stashTabWidth, stepWin.width - pad * 2),
                    height: max(Self.stashTabHeight, stepWin.height - pad * 2)
                )
                var noAnim = Transaction()
                noAnim.disablesAnimations = true
                withTransaction(noAnim) {
                    self.presentationState.canvasSize = stepSize
                    self.presentationState.verticalAnchor = .bottom
                    self.presentationState.cardExtraOffsetY = 0
                }
            },
            onComplete: { [weak self] in
                guard let self else { return }
                var noAnim = Transaction()
                noAnim.disablesAnimations = true
                withTransaction(noAnim) {
                    self.presentationState.isStashAnimating = false
                    self.presentationState.canvasSize = stashedCardRect.size
                }
            }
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
            updateSnappedAnchors(forCardRect: finalCardRect, on: win)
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
                self.updateSnappedAnchors(forCardRect: finalCardRect, on: win)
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
        withAnimation(.easeOut(duration: 0.07)) {
            presentationState.isOptionHeld = held
        }
    }

    func setWindowHovered(_ hovered: Bool) {
        isWindowHovered = hovered
        if hovered {
            idleCollapseWorkItem?.cancel()
            idleCollapseWorkItem = nil
        } else if isUserEnabled, window?.isVisible == true, !presentationState.isCollapsedForIdle, !shouldBeVisibleForPlayback {
            scheduleIdleCollapse(after: 1.5)
        }
        syncOptionTracking()
    }

    private func syncOptionTracking() {
        let isKey = window?.isKeyWindow == true
        let shouldTrack = presentationState.isSurfaceVisible && (isWindowHovered || isKey)
        setOptionHeld(shouldTrack && NSEvent.modifierFlags.contains(.option))

        // The key panel already gets flagsChanged through sendEvent. Only a hovered,
        // non-key panel needs a fallback when Option changes without moving the mouse.
        guard shouldTrack, !isKey else {
            hoverOptionTimer?.invalidate()
            hoverOptionTimer = nil
            return
        }
        guard hoverOptionTimer == nil else { return }
        let timer = Timer(timeInterval: 0.05, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.setOptionHeld(NSEvent.modifierFlags.contains(.option))
            }
        }
        timer.tolerance = 0.015
        RunLoop.main.add(timer, forMode: .common)
        hoverOptionTimer = timer
    }

    // MARK: - NSWindowDelegate

    func windowDidBecomeKey(_ notification: Notification) { syncOptionTracking() }
    func windowDidResignKey(_ notification: Notification) { syncOptionTracking() }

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
        refreshVisibilityState()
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
        let y: CGFloat = {
            switch presentationState.verticalAnchor {
            case .bottom: return win.frame.minY + pad
            case .center: return win.frame.midY - size.height * 0.5
            case .top: return win.frame.maxY - pad - size.height
            }
        }()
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
            && !presentationState.isCollapsedForIdle
        syncVisibility(visible)
    }

    private func syncBackgroundWatch(_ active: Bool) {
        guard active != isRegisteredBackgroundWatch, let droplet else { return }
        isRegisteredBackgroundWatch = active
        if active {
            droplet.controller.registerBackgroundPlaybackWatch(backgroundWatchToken)
        } else {
            droplet.controller.unregisterBackgroundPlaybackWatch(backgroundWatchToken)
        }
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
        if presentationState.isSurfaceVisible != visible {
            presentationState.isSurfaceVisible = visible
            syncOptionTracking()
        }
        guard visible != isRegisteredVisible, let droplet else { return }
        isRegisteredVisible = visible
        if visible {
            droplet.controller.registerVisibleSurface(surfaceToken, isShelfWidget: false, needsArtwork: true)
        } else {
            droplet.controller.unregisterVisibleSurface(surfaceToken, isShelfWidget: false)
        }
    }

    private func verticalAnchor(forCardRect cardRect: NSRect, on win: NSWindow) -> MiniPlayerVerticalAnchor {
        guard let screen = screenFor(rect: cardRect, fallbackWindow: win) else { return .bottom }
        let visible = screen.visibleFrame
        let full = screen.frame
        if (visible.minY - full.minY) >= 24 && cardRect.minY < visible.minY + 12 {
            return .bottom
        }
        let relY = (cardRect.midY - visible.minY) / max(1, visible.height)
        if relY > 0.64 { return .top }
        if relY < 0.36 { return .bottom }
        return .center
    }

    private func horizontalAnchor(forCardRect cardRect: NSRect, on win: NSWindow) -> MiniPlayerHorizontalAnchor {
        guard let screen = screenFor(rect: cardRect, fallbackWindow: win) else { return .trailing }
        let visible = screen.visibleFrame
        let relX = (cardRect.midX - visible.minX) / max(1, visible.width)
        if relX < 0.36 { return .leading }
        if relX > 0.64 { return .trailing }
        return .center
    }

    private func updateSnappedAnchors(forCardRect cardRect: NSRect, on win: NSWindow) {
        presentationState.verticalAnchor = verticalAnchor(forCardRect: cardRect, on: win)
        presentationState.horizontalAnchor = horizontalAnchor(forCardRect: cardRect, on: win)
    }

    private func naturalTopY(cardHeight: CGFloat, canvasHeight: CGFloat, anchor: MiniPlayerVerticalAnchor) -> CGFloat {
        switch anchor {
        case .top: return 0
        case .center: return (canvasHeight - cardHeight) * 0.5
        case .bottom: return canvasHeight - cardHeight
        }
    }

    private func updateCompactLyricsDirection(forCardRect cardRect: NSRect, on win: NSWindow, animated: Bool = false) {
        let above = verticalAnchor(forCardRect: cardRect, on: win) != .top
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
            presentationState.isCompactLyricsEnabled = false
            presentationState.compactLyricsProgress = 0.0
            presentationState.expandedSubmode = saved.tier == .expanded ? saved.submode : .artwork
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
    let droplet: BetterLyricsDroplet
    let presentation: MiniPlayerPresentationState
    let browseState: LyricsBrowseState
    let interactionFeedback: LyricsInteractionFeedback
    let controller: MiniPlayerWindowController?

    @State private var isCardHovered = false
    @State private var isMiniWaveformHovered = false
    @State private var isMiniPausePressed = false

    var body: some View {
        let pad = controller != nil ? MiniPlayerWindowController.shadowPad : 0
        let canvas = presentation.canvasSize
        let collapsed = presentation.isCollapsedForIdle

        MiniPlayerMorphStage(
            morphLevel: presentation.morphLevel,
            compactLyricsProgress: presentation.compactLyricsProgress,
            expandedOverlayProgress: presentation.expandedOverlayProgress,
            cardExtraOffsetY: presentation.cardExtraOffsetY,
            droplet: droplet,
            presentation: presentation,
            browseState: browseState,
            interactionFeedback: interactionFeedback,
            controller: controller,
            isCardHovered: $isCardHovered,
            isMiniWaveformHovered: $isMiniWaveformHovered,
            isMiniPausePressed: $isMiniPausePressed
        )
        .opacity(collapsed ? 0.0 : 1.0)
        .allowsHitTesting(!collapsed)
        .frame(width: canvas.width, height: canvas.height, alignment: presentation.verticalAnchor.swiftUIAlignment)
        .padding(pad)
        .frame(
            width: canvas.width + pad * 2,
            height: canvas.height + pad * 2,
            alignment: .center
        )
    }
}

/// 120 Hz `Animatable` stage so BOTH interactive trackpad gestures AND discrete `withAnimation(.spring)`
/// transitions evaluate every interpolated frame of `morphLevel`, `compactLyricsProgress`,
/// `expandedOverlayProgress`, and `cardExtraOffsetY` — guaranteeing lush concentric cropping corners,
/// stationary directional rise-and-blur headers, and zero progress-bar/title stutter or jumps.
private struct MiniPlayerMorphStage: View, Animatable {
    var morphLevel: CGFloat
    var compactLyricsProgress: CGFloat
    var expandedOverlayProgress: CGFloat
    var cardExtraOffsetY: CGFloat

    @ObservedObject var droplet: BetterLyricsDroplet
    let presentation: MiniPlayerPresentationState
    let browseState: LyricsBrowseState
    let interactionFeedback: LyricsInteractionFeedback
    let controller: MiniPlayerWindowController?

    @Binding var isCardHovered: Bool
    @Binding var isMiniWaveformHovered: Bool
    @Binding var isMiniPausePressed: Bool

    @Environment(\.colorScheme) private var colorScheme

    nonisolated var animatableData: AnimatablePair<
        AnimatablePair<CGFloat, CGFloat>,
        AnimatablePair<CGFloat, CGFloat>
    > {
        get {
            AnimatablePair(
                AnimatablePair(morphLevel, compactLyricsProgress),
                AnimatablePair(expandedOverlayProgress, cardExtraOffsetY)
            )
        }
        set {
            morphLevel = newValue.first.first
            compactLyricsProgress = newValue.first.second
            expandedOverlayProgress = newValue.second.first
            cardExtraOffsetY = newValue.second.second
        }
    }

    private var song: LyricsPlaybackModel { droplet.controller.song }
    private var isStashed: Bool { presentation.stashedEdge != nil }
    private var isLiveActive: Bool {
        (controller == nil || (presentation.isSurfaceVisible && !presentation.isCollapsedForIdle)) && !isStashed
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
        let canvas = presentation.canvasSize
        let m = morphLevel
        let collapsed = presentation.isCollapsedForIdle

        // Volume-preserving squash & stretch overshoot: stretching taller narrows width by half as much
        // (and compressing shorter widens slightly), matching classic Apple elastic physics.
        let rubberDeltaY: CGFloat = {
            if m < 0 { return max(-0.075, m * 0.16) }
            if m > 2.0 { return min(0.065, (m - 2.0) * 0.16) }
            return 0.0
        }()
        let idleScale: CGFloat = collapsed ? 0.92 : 1.0
        let scaleX = (1.0 - rubberDeltaY * 0.5) * idleScale
        let scaleY = (1.0 + rubberDeltaY) * idleScale

        ZStack(alignment: presentation.verticalAnchor.swiftUIAlignment) {
            if isStashed {
                nativeStashedTabView(width: canvas.width, height: canvas.height)
                    .transition(.opacity)
            } else if presentation.isStashAnimating {
                let revealEdge: Alignment = presentation.lastStashEdge == .left ? .trailing : .leading
                let revealRadius = lerp(lerp(21 * presentation.scale, 24 * presentation.scale, min(1, max(0, m))), 26 * presentation.scale, min(1, max(0, m - 1)))
                let revealShape = RoundedRectangle(cornerRadius: revealRadius, style: .continuous)
                unifiedCardView(morphLevel: m, renderOuterShadow: false)
                    .frame(width: canvas.width, height: canvas.height, alignment: revealEdge)
                    .clipShape(revealShape)
                    .background {
                        outerOnlyShadow(shape: revealShape, width: canvas.width, height: canvas.height, isSubtle: false)
                    }
                    .transition(.opacity)
            } else {
                unifiedCardView(morphLevel: m, renderOuterShadow: true)
                    .offset(y: cardExtraOffsetY)
                    .scaleEffect(
                        x: scaleX,
                        y: scaleY,
                        anchor: presentation.anchorUnitPoint
                    )
                    .transition(.opacity)
            }
        }
        .frame(width: canvas.width, height: canvas.height, alignment: presentation.verticalAnchor.swiftUIAlignment)
    }

    // MARK: - Native Apple Picture-in-Picture Stashed Edge Tab

    @ViewBuilder
    private func nativeStashedTabView(width: CGFloat, height: CGFloat) -> some View {
        let edge = presentation.stashedEdge ?? presentation.lastStashEdge
        let bleed = MiniPlayerWindowController.stashOffscreenBleed
        let hovered = presentation.isHoveringStashTab
        let symbol = edge == .right ? "chevron.compact.left" : "chevron.compact.right"
        let nudgeX: CGFloat = hovered ? (edge == .right ? -2.5 : 2.5) : 0
        let tabRadius: CGFloat = 20
        let tabShape = RoundedRectangle(cornerRadius: tabRadius, style: .continuous)

        ZStack {
            DroppyPanelSurface(cornerRadius: tabRadius)

            tabShape
                .fill((colorScheme == .dark ? Color.black : Color.white).opacity(0.22))
                .allowsHitTesting(false)

            tabShape
                .strokeBorder(
                    (colorScheme == .dark ? Color.white : Color.black).opacity(hovered ? 0.20 : 0.12),
                    lineWidth: 1
                )
                .allowsHitTesting(false)

            Image(systemName: symbol)
                .font(.system(size: 26, weight: .semibold))
                .foregroundStyle(
                    (colorScheme == .dark ? Color.white : Color.black).opacity(hovered ? 0.98 : 0.80)
                )
                .offset(x: nudgeX)
                .padding(.leading, edge == .left ? bleed : 0)
                .padding(.trailing, edge == .right ? bleed : 0)
                .animation(.spring(response: 0.24, dampingFraction: 0.82), value: hovered)
                .allowsHitTesting(false)

            if let controller {
                MiniPlayerStashCatcher(controller: controller) { isHovering in
                    presentation.isHoveringStashTab = isHovering
                }
                .frame(width: width, height: height)
            }
        }
        .frame(width: width, height: height)
        .clipShape(tabShape)
        .background {
            outerOnlyShadow(shape: tabShape, width: width, height: height, isSubtle: true)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Show Better Lyrics Mini Player")
        .accessibilityAddTraits(.isButton)
    }

    @ViewBuilder
    private func outerOnlyShadow(shape: RoundedRectangle, width: CGFloat, height: CGFloat, isSubtle: Bool) -> some View {
        ZStack {
            shape
                .fill(Color.black.opacity(0.36))
                .frame(width: max(8, width - 3), height: max(8, height - 3))
                .shadow(
                    color: Color.black.opacity(isSubtle ? 0.18 : 0.24),
                    radius: isSubtle ? 10 : 16,
                    x: 0,
                    y: isSubtle ? 3 : 7
                )
            ZStack {
                shape.fill(Color.black)
                shape.stroke(Color.black, lineWidth: 2.0)
            }
            .frame(width: width, height: height)
            .blendMode(.destinationOut)
        }
        .frame(width: width + 64, height: height + 64)
        .compositingGroup()
        .allowsHitTesting(false)
    }

    // MARK: - Unified Continuous Morphing Card

    @ViewBuilder
    private func unifiedCardView(morphLevel m: CGFloat, renderOuterShadow: Bool) -> some View {
        let sc = presentation.scale
        let t01 = min(1.0, max(0.0, m))           // 0 = Mini, 1 = Compact
        let t12 = min(1.0, max(0.0, m - 1.0))     // 0 = Compact, 1 = Expanded
        let s = min(1.0, max(0.0, expandedOverlayProgress))
        let cL = min(1.0, max(0.0, compactLyricsProgress))

        let cardW = (MiniPlayerSizeTier.baseWidth * sc).rounded()
        let miniH = MiniPlayerSizeTier.baseMiniHeight * sc
        let compactH = MiniPlayerSizeTier.baseCompactHeight * sc
        let expandedH = MiniPlayerSizeTier.baseExpandedHeight * sc
        let compactLyricsStageH = MiniPlayerSizeTier.baseCompactLyricsStageHeight * sc

        let baseH = lerp(lerp(miniH, compactH, t01), expandedH, t12)
        let compactLyricsExtra = cL * t01 * (1.0 - t12) * compactLyricsStageH
        let cardH = baseH + compactLyricsExtra
        let radius = lerp(lerp(21 * sc, 24 * sc, t01), 26 * sc, t12)
        let cardShape = RoundedRectangle(cornerRadius: radius, style: .continuous)

        let compactBaseY: CGFloat = presentation.compactLyricsAbove ? compactLyricsExtra : 0
        let isMostlyExpanded = (t12 > 0.5)
        let isMostlyMini = (t01 < 0.35)
        let submode = presentation.expandedSubmode
        let usesDarkSurface = false
        let compactOnDark = (colorScheme == .dark)

        // Apple HIG concentric cropping curve: keeps lush ~21–24pt rounded corners and clean
        // top-left inset during mid-morph, settling flush at Expanded Hero without a sharp-corner phase!
        let m01ArtX = lerp(12 * sc, 14 * sc, t01)
        let m01ArtY = lerp(12 * sc, compactBaseY + 14 * sc, t01)
        let m01ArtDim = lerp(48 * sc, 50 * sc, t01)
        let m01ArtR = lerp(10 * sc, 11 * sc, t01)

        let expArtX = lerp(0, 15 * sc, s)
        let expArtY = lerp(0, 15 * sc, s)
        let expArtDim = lerp(cardW, 46 * sc, s)
        let expArtR = lerp(25 * sc, 11 * sc, s)

        let insetCurve = pow(t12, 1.85)
        let cornerCurve = pow(t12, 0.55)
        let artX = lerp(m01ArtX, expArtX, insetCurve)
        let artY = lerp(m01ArtY, expArtY, insetCurve)
        let artDim = lerp(m01ArtDim, expArtDim, t12)
        let artR = lerp(m01ArtR, expArtR, cornerCurve)
        // Keep crisp rounded bottom corners during cropping; only melt the bottom edge near full Hero.
        let heroBottomFade = Double(min(1.0, max(0.0, (t12 - 0.84) / 0.16)) * (1.0 - s))

        // Stationary disjoint reveal buckets for Title & Live Waveform (evaluated every 120 Hz frame by Animatable):
        // Compact drifts UP while blurring out; Expanded rises UP from below while unblurring in.
        let travel: CGFloat = LyricsMotion.isReduced ? 0 : 10 * sc
        let compactReveal = min(1.0, max(0.0, 1.0 - t12 / 0.46))
        let compactBlur: CGFloat = LyricsMotion.isReduced ? 0 : (1.0 - compactReveal) * 7.0
        let compactShiftY: CGFloat = -(1.0 - compactReveal) * travel

        let expTierEnter = min(1.0, max(0.0, (t12 - 0.54) / 0.46))
        let heroSubReveal = min(1.0, max(0.0, 1.0 - s / 0.46))
        let expHeroReveal = expTierEnter * heroSubReveal
        let expHeroBlur: CGFloat = LyricsMotion.isReduced ? 0 : (1.0 - expHeroReveal) * 7.0
        let expHeroShiftY: CGFloat = (1.0 - expTierEnter) * travel - (1.0 - heroSubReveal) * travel

        let subModeReveal = min(1.0, max(0.0, (s - 0.54) / 0.46))
        let expSubReveal = expTierEnter * subModeReveal
        let expSubBlur: CGFloat = LyricsMotion.isReduced ? 0 : (1.0 - expSubReveal) * 7.0
        let expSubShiftY: CGFloat = (1.0 - expSubReveal) * travel

        let m01MetaX = lerp(72 * sc, 76 * sc, t01)
        let m01MetaY = lerp(20 * sc, compactBaseY + 22 * sc, t01)
        let m01WaveY = lerp(20 * sc, compactBaseY + 23 * sc, t01)
        let waveBox = 32 * sc
        let waveW = 21 * sc
        let waveH = 16 * sc
        // Align live waveform trailing edge cleanly with `cardW - 16 * sc` (matching `-2:00` and right button)
        let waveX = cardW - 16 * sc - waveW
        let miniWaveHitX = cardW - 10 * sc - waveBox
        let explicitAlpha = Double(min(1.0, max(0.0, (t01 - 0.25) / 0.55)))

        // Matched exact bottom distances (79pt progress, 54pt transport) across Compact & Expanded:
        // visible gap between progress bar and 32pt pause glyph == visible bottom padding == 19pt!
        let controlsAlpha = Double(min(1.0, max(0.0, (t01 - 0.16) / 0.84)))
        let controlsScale: CGFloat = LyricsMotion.isReduced ? 1.0 : (0.96 + 0.04 * CGFloat(controlsAlpha))
        let progressY = lerp(lerp(52 * sc, compactBaseY + 75 * sc, t01), 317 * sc, t12)
        let transportY = lerp(lerp(72 * sc, compactBaseY + 100 * sc, t01), 342 * sc, t12)

        let bgSat = droplet.miniPlayerBgSaturation
        let bgDark = droplet.miniPlayerBgDarkness
        let showsArtworkBackdrop = isMostlyExpanded && s < 0.45
        let contrast = song.miniPlayerArtworkContrast
        let isExpandedLightBackdrop = showsArtworkBackdrop && contrast.transport
        let hasLightTimeline = showsArtworkBackdrop && contrast.timeline
        let hasLightHeroHeader = contrast.header
        let hasLightHeroWaveform = contrast.waveform
        let compactNeedsGrey = !compactOnDark && song.isAccentVeryLight
        let useGreyProgressOnWhite = isMostlyExpanded ? hasLightTimeline : compactNeedsGrey
        let greyFill = Color(red: 0.28, green: 0.28, blue: 0.31).opacity(0.87)
        let compactFill = compactNeedsGrey ? greyFill : song.artworkAccentColor
        let expandedFill = hasLightTimeline ? greyFill : Color.white.opacity(0.96)

        let compactTitleInk: Color = (compactOnDark ? Color.white : Color.black).opacity(song.hasTrack ? 0.96 : 0.62)
        let compactArtistInk: Color = (compactOnDark ? Color.white : Color.black).opacity(0.54)
        let expHeroTitleInk: Color = hasLightHeroHeader
            ? Color(red: 0.24, green: 0.24, blue: 0.27).opacity(song.hasTrack ? 0.86 : 0.62)
            : Color.white.opacity(song.hasTrack ? 0.98 : 0.68)
        let expHeroArtistInk: Color = hasLightHeroHeader
            ? Color(red: 0.28, green: 0.28, blue: 0.31).opacity(0.72)
            : Color.white.opacity(0.68)
        let expHeroWaveformInk: Color = hasLightHeroWaveform
            ? Color(red: 0.28, green: 0.28, blue: 0.31).opacity(0.82) : .white.opacity(0.68)
        let expSubTitleInk: Color = Color.white.opacity(song.hasTrack ? 0.98 : 0.68)
        let expSubArtistInk: Color = Color.white.opacity(0.68)

        ZStack(alignment: .topLeading) {
            // LAYER 0: Pure Droppy Panel Surface (Mini & Compact Liquid Glass)
            // + Vertically Mirrored Blurred Artwork Reflection for Expanded Artwork (`s == 0`)
            // + Live Waveform-Color Ambient Backdrop for Expanded Lyrics & Up Next (`s == 1`)
            ZStack(alignment: .topLeading) {
                DroppyPanelSurface(cornerRadius: presentation.sizeTier.cornerRadius(scale: sc))

                // Expanded Artwork Non-Lyrics Backdrop: single seamless upright+mirrored blurred canvas
                // (upper square matches Hero 1:1; lower band reflects the cover vertically with zero seam).
                if s < 0.99 && t12 > 0.01 {
                    ZStack(alignment: .topLeading) {
                        ProgressiveFadeArtworkView(
                            image: song.artworkBlurredImage ?? song.artworkImage,
                            isPlaying: song.isPlaying,
                            isActive: isLiveActive,
                            cornerRadius: 0,
                            isHero: true
                        )
                        .frame(width: cardW, height: cardH)

                        LinearGradient(
                            colors: [
                                Color.black.opacity(0.0),
                                Color.black.opacity(0.04),
                                Color.black.opacity(isExpandedLightBackdrop ? 0.04 : 0.18),
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    }
                    .frame(width: cardW, height: cardH)
                    .clipped()
                    .opacity(Double(t12) * Double(1.0 - s))
                }

                // Expanded Lyrics / Up Next Backdrop: live waveform colors + Saturation & Darkness sliders
                if s > 0.01 && t12 > 0.01 {
                    ZStack {
                        WaveformColorBackdropView(
                            primaryColor: song.artworkAccentColor,
                            secondaryColor: song.artworkSecondaryColor,
                            saturation: bgSat,
                            darkness: bgDark
                        )
                        Color.black.opacity(0.28)
                    }
                    .frame(width: cardW, height: cardH)
                    .opacity(Double(t12) * Double(s))
                }
            }
            .frame(width: cardW, height: cardH)
            .zIndex(0)

            // Persistent Single Full-Bleed Undistorted Album Artwork (Static + Animated Cover Video)
            ProgressiveFadeArtworkView(
                image: song.artworkImage,
                videoURL: song.lowPowerOptions.contains(.staticArtwork) ? nil : song.artworkVideoURL,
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
            .zIndex(1.0)

            // LAYER 2: Crisp Foreground Player Content
            ZStack(alignment: .topLeading) {
                if let controller, !isStashed {
                    MiniPlayerDragCatcher(controller: controller)
                        .frame(width: cardW, height: cardH)
                }

                // Expanded Lyric / Up Next Middle Region (Pure GPU opacity + micro-slide, synced from Frame 0!)
                if s > 0.02 && t12 > 0.25 {
                    let rawOverlay = s * min(1.0, (t12 - 0.25) / 0.75)
                    let overlayAlpha = Double(min(1.0, max(0.0, (rawOverlay - 0.12) / 0.88)))
                    let overlaySlideY: CGFloat = LyricsMotion.isReduced ? 0 : CGFloat(1.0 - overlayAlpha) * 12 * sc

                    Group {
                        if submode == .lyrics {
                            LyricsViewportHost(
                                song: song,
                                browseState: browseState,
                                interactionFeedback: interactionFeedback,
                                isOpen: isLiveActive,
                                inkBase: .white,
                                fontScale: droplet.miniPlayerLyricFontSize / LyricsLayout.fontSize,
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
                    .offset(x: 0, y: 70 * sc + overlaySlideY)
                    .allowsHitTesting(overlayAlpha > 0.6 && !isStashed)

                    // Keep the full header in front of the native lyrics hit-testing view.
                    // Stop at the viewport edge so lyric clicks and scrolling still work.
                    if let controller, submode == .lyrics, overlayAlpha > 0.6, !isStashed {
                        MiniPlayerDragCatcher(controller: controller)
                            .frame(width: cardW, height: 70 * sc + overlaySlideY)
                            .zIndex(1)
                    }
                }

                // STATIONARY HEADER SLOT 1: Mini & Compact (drifts up while fading & blurring out into Expanded)
                if compactReveal > 0.005 {
                    let compactMetaW = max(72 * sc, cardW - m01MetaX - 44 * sc)
                    headerMetaView(
                        titleSize: 13.0 * sc,
                        artistSize: 11.5 * sc,
                        titleInk: compactTitleInk,
                        artistInk: compactArtistInk,
                        usePlusLighter: false,
                        usesDarkSurface: usesDarkSurface,
                        explicitAlpha: explicitAlpha,
                        scale: sc
                    )
                    .frame(width: compactMetaW, alignment: .leading)
                    .opacity(Double(compactReveal))
                    .blur(radius: compactBlur)
                    .offset(x: m01MetaX, y: m01MetaY + compactShiftY)
                    .allowsHitTesting(false)
                    .id("meta-compact")

                    let showMiniPause = isMostlyMini && (isCardHovered || isMiniWaveformHovered) && song.hasTrack && !isStashed
                    ZStack {
                        MiniPlayerActivityIndicatorView(
                            isAutoMixing: song.isAutoMixing,
                            usesPresetWaveform: song.lowPowerOptions.contains(.presetWaveform),
                            isPlaying: song.isPlaying,
                            isActive: isLiveActive,
                            ink: compactFill,
                            width: waveW,
                            height: waveH,
                            scale: sc,
                            alignment: .center
                        )
                        .blur(radius: showMiniPause ? 3.5 : 0)
                        .opacity(showMiniPause ? 0.42 : 1.0)

                        if showMiniPause {
                            let miniHighlightBase: Color = compactOnDark ? .white : .black
                            ZStack {
                                Circle()
                                    .fill(miniHighlightBase.opacity(isMiniPausePressed ? 0.16 : 0.0))
                                    .frame(width: waveBox, height: waveBox)
                                    .scaleEffect(isMiniPausePressed ? 1.0 : 0.78)

                                Image(systemName: song.isPlaying ? "pause.fill" : "play.fill")
                                    .font(.system(size: 16.5 * sc, weight: .bold))
                                    .foregroundStyle(miniHighlightBase)
                                    .contentTransition(.symbolEffect(.replace))
                                    .shadow(color: Color.black.opacity(0.45), radius: 4, y: 1)
                            }
                            .scaleEffect(isMiniPausePressed ? 0.86 : 1.0)
                            .animation(.spring(response: 0.22, dampingFraction: 0.72), value: isMiniPausePressed)
                            .transition(.opacity.combined(with: .scale(scale: 0.85)))
                        }
                    }
                    .frame(width: waveBox, height: waveBox)
                    .opacity(Double(compactReveal))
                    .blur(radius: compactBlur)
                    .overlay {
                        if isMostlyMini && song.hasTrack && !isStashed {
                            MiniPlayerClickCatcher(
                                helpText: song.isPlaying ? "Pause" : "Play",
                                isEnabled: true,
                                onHoverChanged: { isMiniWaveformHovered = $0 },
                                onPressChanged: { isMiniPausePressed = $0 },
                                onClick: { droplet.controller.togglePlayPause() }
                            )
                        }
                    }
                    .animation(.easeOut(duration: 0.15), value: showMiniPause)
                    .offset(x: miniWaveHitX, y: m01WaveY + compactShiftY)
                    .id("wave-compact")
                }

                // STATIONARY HEADER SLOT 2: Expanded Artwork Hero (rises from below while unblurring into place)
                if expHeroReveal > 0.005 {
                    let heroMetaX: CGFloat = 16 * sc
                    let heroMetaW = max(72 * sc, cardW - heroMetaX - 44 * sc)
                    headerMetaView(
                        titleSize: 13.5 * sc,
                        artistSize: 12.0 * sc,
                        titleInk: expHeroTitleInk,
                        artistInk: expHeroArtistInk,
                        usePlusLighter: !hasLightHeroHeader,
                        usesDarkSurface: !hasLightHeroHeader,
                        useGreyOnLightBackdrop: hasLightHeroHeader,
                        explicitAlpha: 1.0,
                        scale: sc
                    )
                    .frame(width: heroMetaW, alignment: .leading)
                    .opacity(Double(expHeroReveal))
                    .blur(radius: expHeroBlur)
                    .offset(x: heroMetaX, y: 268 * sc + expHeroShiftY)
                    .allowsHitTesting(false)
                    .id("meta-hero")

                    MiniPlayerActivityIndicatorView(
                        isAutoMixing: song.isAutoMixing,
                        usesPresetWaveform: song.lowPowerOptions.contains(.presetWaveform),
                        isPlaying: song.isPlaying,
                        isActive: isLiveActive,
                        ink: expHeroWaveformInk,
                        width: waveW,
                        height: waveH,
                        scale: sc,
                        alignment: .trailing
                    )
                    .blendMode(hasLightHeroWaveform ? .normal : .plusLighter)
                    .opacity(Double(expHeroReveal))
                    .blur(radius: expHeroBlur)
                    .offset(x: waveX, y: 276 * sc + expHeroShiftY)
                    .allowsHitTesting(false)
                    .id("wave-hero")
                }

                // STATIONARY HEADER SLOT 3: Expanded Lyrics / Up Next (rises from below while unblurring into place)
                if expSubReveal > 0.005 {
                    let subMetaX: CGFloat = 72 * sc
                    let subMetaW = max(72 * sc, cardW - subMetaX - 44 * sc)
                    headerMetaView(
                        titleSize: 13.5 * sc,
                        artistSize: 12.0 * sc,
                        titleInk: expSubTitleInk,
                        artistInk: expSubArtistInk,
                        usePlusLighter: true,
                        usesDarkSurface: true,
                        explicitAlpha: 1.0,
                        scale: sc
                    )
                    .frame(width: subMetaW, alignment: .leading)
                    .opacity(Double(expSubReveal))
                    .blur(radius: expSubBlur)
                    .offset(x: subMetaX, y: 22 * sc + expSubShiftY)
                    .allowsHitTesting(false)
                    .id("meta-sub")

                    MiniPlayerActivityIndicatorView(
                        isAutoMixing: song.isAutoMixing,
                        usesPresetWaveform: song.lowPowerOptions.contains(.presetWaveform),
                        isPlaying: song.isPlaying,
                        isActive: isLiveActive,
                        ink: expSubArtistInk,
                        width: waveW,
                        height: waveH,
                        scale: sc,
                        alignment: .trailing
                    )
                    .blendMode(.plusLighter)
                    .opacity(Double(expSubReveal))
                    .blur(radius: expSubBlur)
                    .offset(x: waveX, y: 30 * sc + expSubShiftY)
                    .allowsHitTesting(false)
                    .id("wave-sub")
                }

                // Persistent Single Solid-Color Progress Bar (ZERO competing offset animation!)
                MiniPlayerProgressBar(
                    song: song,
                    isActive: isLiveActive && controlsAlpha > 0.2,
                    fillColor: isMostlyExpanded ? expandedFill : compactFill,
                    usePlusLighter: isMostlyExpanded,
                    usesDarkSurface: usesDarkSurface,
                    useGreyOnLightBackdrop: useGreyProgressOnWhite,
                    isThinTrack: droplet.useThinProgressBar,
                    scale: sc,
                    onSeek: { droplet.controller.seek(to: $0) }
                )
                .frame(width: cardW - 32 * sc, height: 18 * sc)
                .opacity(controlsAlpha)
                .scaleEffect(controlsScale)
                .allowsHitTesting(controlsAlpha > 0.6 && !isStashed)
                .offset(x: 16 * sc, y: progressY)

                // Persistent Single Bold 5-Button Transport Bar (pure GPU alpha + micro-scale)
                transportBar(
                    usePlusLighter: isMostlyExpanded,
                    usesDarkSurface: usesDarkSurface,
                    useGreyOnLightBackdrop: isExpandedLightBackdrop,
                    isLyricsActive: isMostlyExpanded && (submode == .lyrics && s > 0.5),
                    isUpNextActive: isMostlyExpanded && (submode == .upNext && s > 0.5),
                    scale: sc
                )
                .frame(width: cardW - 32 * sc, height: 44 * sc)
                .opacity(controlsAlpha)
                .scaleEffect(controlsScale)
                .allowsHitTesting(controlsAlpha > 0.6 && !isStashed)
                .offset(x: 16 * sc, y: transportY)
            }
            .frame(width: cardW, height: cardH, alignment: .topLeading)
            .zIndex(2.0)

            // LAYER 3: Subtle Top-Lit Apple Widget Glass Rim (zero distortion, tunable intensity, identical focused or unfocused)
            if t12 > 0.01 && droplet.miniPlayerRimIntensity > 0.001 {
                AppleWidgetGlassRimOverlay(
                    cornerRadius: radius,
                    isLightBackdrop: isExpandedLightBackdrop,
                    intensity: droplet.miniPlayerRimIntensity
                )
                .frame(width: cardW, height: cardH)
                .opacity(Double(t12))
                .allowsHitTesting(false)
                .zIndex(3.0)
            }
        }
        .frame(width: cardW, height: cardH, alignment: .topLeading)
        .clipShape(cardShape)
        .background {
            if renderOuterShadow {
                outerOnlyShadow(shape: cardShape, width: cardW, height: cardH, isSubtle: false)
            }
        }
        .dropletContextMenu("Mini Player") { contextMenuItems }
        .onHover { hovering in
            isCardHovered = hovering
            controller?.setWindowHovered(hovering)
            if !hovering {
                isMiniWaveformHovered = false
            }
        }
    }

    @ViewBuilder
    private func headerMetaView(
        titleSize: CGFloat,
        artistSize: CGFloat,
        titleInk: Color,
        artistInk: Color,
        usePlusLighter: Bool,
        usesDarkSurface: Bool,
        useGreyOnLightBackdrop: Bool = false,
        explicitAlpha: Double,
        scale sc: CGFloat
    ) -> some View {
        let effectivePlusLighter = usePlusLighter && !useGreyOnLightBackdrop
        VStack(alignment: .leading, spacing: 2 * sc) {
            HStack(spacing: 5 * sc) {
                Text(song.hasTrack ? song.title : "Nothing Playing")
                    .font(.system(size: titleSize, weight: .semibold))
                    .foregroundStyle(titleInk)
                    .lineLimit(1)
                    .truncationMode(.tail)

                if explicitAlpha > 0.02 && song.hasTrack && song.isExplicit {
                    ExplicitBadgeView(
                        usePlusLighter: effectivePlusLighter,
                        usesDarkSurface: usesDarkSurface,
                        useGreyOnLightBackdrop: useGreyOnLightBackdrop,
                        scale: sc
                    )
                    .opacity(explicitAlpha)
                }
            }

            Text(song.hasTrack ? (song.artist.isEmpty ? "Unknown Artist" : song.artist) : "Apple Music · Spotify · Kaset")
                .font(.system(size: artistSize, weight: .regular))
                .foregroundStyle(artistInk)
                .blendMode(effectivePlusLighter ? .plusLighter : .normal)
                .lineLimit(1)
                .truncationMode(.tail)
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
                title: "Mini player settings",
                systemImage: "gearshape"
            ) {
                droplet.openSettings(tab: .miniPlayer)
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
        usesDarkSurface: Bool,
        useGreyOnLightBackdrop: Bool = false,
        isLyricsActive: Bool,
        isUpNextActive: Bool,
        scale sc: CGFloat
    ) -> some View {
        let effectivePlusLighter = usePlusLighter && !useGreyOnLightBackdrop
        let onDark = effectivePlusLighter || usesDarkSurface || colorScheme == .dark
        let primaryInk: Color = useGreyOnLightBackdrop
            ? Color(red: 0.26, green: 0.26, blue: 0.29).opacity(0.82)
            : (onDark ? .white : .black)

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
                usePlusLighter: effectivePlusLighter,
                usesDarkSurface: usesDarkSurface,
                useGreyOnLightBackdrop: useGreyOnLightBackdrop,
                horizontalAlignment: .leading,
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
                highlightUsesPlusLighter: effectivePlusLighter,
                usesDarkSurface: usesDarkSurface,
                useGreyOnLightBackdrop: useGreyOnLightBackdrop,
                isDisabled: !song.hasTrack,
                helpText: "Previous"
            ) {
                droplet.controller.previousTrack()
            }

            Spacer(minLength: 0)

            MiniPlayerGlyphButton(
                systemImage: song.isPlaying ? "pause.fill" : "play.fill",
                fontSize: 32 * sc,
                weight: .bold,
                hitSize: 44 * sc,
                foreground: primaryInk,
                usePlusLighter: false,
                highlightUsesPlusLighter: effectivePlusLighter,
                usesDarkSurface: usesDarkSurface,
                useGreyOnLightBackdrop: useGreyOnLightBackdrop,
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
                highlightUsesPlusLighter: effectivePlusLighter,
                usesDarkSurface: usesDarkSurface,
                useGreyOnLightBackdrop: useGreyOnLightBackdrop,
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
                usePlusLighter: effectivePlusLighter,
                usesDarkSurface: usesDarkSurface,
                useGreyOnLightBackdrop: useGreyOnLightBackdrop,
                horizontalAlignment: .trailing,
                scale: sc
            ) { action in
                controller?.performSideAction(action)
            }
        }
    }

    // MARK: - Up Next ("Playing Next") View

    private struct QueueRefreshKey: Equatable {
        let isVisible: Bool
        let source: MediaSourceApp?
        let trackID: String?
        let title: String
        let artist: String
        let album: String
    }

    @ViewBuilder
    private func upNextQueueView(scale sc: CGFloat) -> some View {
        let refreshKey = QueueRefreshKey(isVisible: isLiveActive, source: song.sourceApp, trackID: song.videoID,
                                         title: song.title, artist: song.artist, album: song.album)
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
                                sourceName: song.sourceApp?.displayName ?? "player",
                                loadThumbnail: { await droplet.controller.loadQueueThumbnail(item) },
                                onPlay: { droplet.controller.playQueueItem(item) },
                                onOpenPlayer: { droplet.controller.openActivePlayerApp() },
                                onRefresh: { droplet.controller.refreshQueue() },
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
        .task(id: refreshKey) {
            if refreshKey.isVisible { droplet.controller.refreshQueue() }
        }
    }
}

// MARK: - Up Next Row

private struct UpNextTrackRow: View {
    let item: QueueTrackItem
    let scale: CGFloat
    let sourceName: String
    let loadThumbnail: @MainActor () async -> NSImage?
    let onPlay: () -> Void
    let onOpenPlayer: () -> Void
    let onRefresh: () -> Void
    let onRemove: () -> Void

    @State private var isHovered = false

    var body: some View {
        HStack(spacing: 4 * scale) {
            Button(action: onPlay) {
                HStack(spacing: 10 * scale) {
                    QueueThumbnailView(item: item, scale: scale, load: loadThumbnail)
                    VStack(alignment: .leading, spacing: 1.5 * scale) {
                        Text(item.title)
                            .font(.system(size: 13 * scale, weight: .semibold))
                            .foregroundStyle(Color.white.opacity(0.96))
                            .lineLimit(1)
                        if !item.artist.isEmpty {
                            Text(item.artist)
                                .font(.system(size: 11.5 * scale, weight: .medium))
                                .foregroundStyle(Color.white.opacity(0.62))
                                .blendMode(.plusLighter)
                                .lineLimit(1)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint("Play this track")

            HStack(spacing: 6 * scale) {
                DroppyKitLiquidMenuButton(title: item.title, items: [
                    DropletLiquidMenuItem(title: "Play now", systemImage: "play.fill", action: onPlay),
                    DropletLiquidMenuItem(title: "Reorder in \(sourceName)", systemImage: "arrow.up.arrow.down", action: onOpenPlayer),
                    DropletLiquidMenuItem(title: "Refresh queue", systemImage: "arrow.clockwise", action: onRefresh),
                ]) {
                    Image(systemName: "line.3.horizontal")
                        .font(.system(size: 12 * scale, weight: .semibold))
                        .foregroundStyle(Color.white.opacity(isHovered ? 0.90 : 0.64))
                        .frame(width: 24 * scale, height: 24 * scale)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("Queue actions for \(item.title)")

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
