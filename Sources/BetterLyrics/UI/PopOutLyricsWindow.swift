import AppKit
import DroppyKit
import Observation
import QuartzCore
import SwiftUI

enum PopOutStashEdge: String, Equatable, Sendable {
    case left
    case right
}

/// Observable presentation state shared between `PopOutLyricsWindowController`, `PopOutDragController`,
/// and `PopOutLyricsContentView` for edge-stashing animations and hover feedback.
@MainActor
@Observable
final class PopOutPresentationState {
    var stashedEdge: PopOutStashEdge?
    var isHoveringStashTab = false
}

/// 120 Hz ProMotion-synced damped harmonic spring animator for smooth macOS Picture-in-Picture
/// window gliding, stashing, and unstashing without AppKit's choppy `NSMoveHelper`.
@MainActor
final class PopOutSpringAnimator: NSObject {
    private var displayLink: CADisplayLink?
    private weak var window: NSWindow?
    private var lastTime: CFTimeInterval = 0

    private var curX: CGFloat = 0
    private var curY: CGFloat = 0
    private var curW: CGFloat = 0
    private var curH: CGFloat = 0
    private var velX: CGFloat = 0
    private var velY: CGFloat = 0
    private var velW: CGFloat = 0
    private var velH: CGFloat = 0

    private var targetRect: NSRect = .zero
    private var animatesSize = false
    private var stiffness: CGFloat = 102.7
    private var damping: CGFloat = 19.9
    private var onStep: ((NSRect) -> Void)?
    private var onComplete: (() -> Void)?

    var isRunning: Bool { displayLink != nil }

    func stop() {
        displayLink?.invalidate()
        displayLink = nil
        window = nil
        onStep = nil
        onComplete = nil
    }

    func animate(
        window win: NSWindow,
        to target: NSRect,
        initialVelocity: CGPoint = .zero,
        response: CGFloat = 0.62,
        dampingRatio: CGFloat = 0.98,
        onStep: ((NSRect) -> Void)? = nil,
        onComplete: (() -> Void)? = nil
    ) {
        stop()

        let current = win.frame
        let sizeChanges = abs(current.width - target.width) >= 0.5 || abs(current.height - target.height) >= 0.5

        if LyricsMotion.isReduced {
            if sizeChanges {
                win.setFrame(target, display: true)
            } else {
                win.setFrameOrigin(target.origin)
            }
            onStep?(target)
            onComplete?()
            return
        }

        let omega = (2.0 * CGFloat.pi) / max(0.20, response)
        self.stiffness = omega * omega
        self.damping = 2.0 * dampingRatio * omega

        self.window = win
        self.curX = current.origin.x
        self.curY = current.origin.y
        self.curW = current.size.width
        self.curH = current.size.height
        self.velX = min(520, max(-520, initialVelocity.x * 0.45))
        self.velY = min(520, max(-520, initialVelocity.y * 0.45))
        self.velW = 0
        self.velH = 0
        self.targetRect = target
        self.animatesSize = sizeChanges
        self.onStep = onStep
        self.onComplete = onComplete
        self.lastTime = CACurrentMediaTime()

        let link = win.displayLink(target: self, selector: #selector(handleDisplayLink(_:)))
        link.add(to: .main, forMode: .common)
        self.displayLink = link
    }

    @objc private func handleDisplayLink(_ link: CADisplayLink) {
        guard let win = window else {
            stop()
            return
        }

        let now = CACurrentMediaTime()
        let rawDt = now - lastTime
        lastTime = now
        let dt = CGFloat(min(1.0 / 15.0, max(1.0 / 240.0, rawDt > 0 ? rawDt : (1.0 / 120.0))))

        // Step through the elapsed time instead of slowing the spring when Low Power Mode
        // delivers fewer frames. Keep each integration step as small as before.
        let subSteps = max(4, Int(ceil(dt * 120)))
        let subDt = dt / CGFloat(subSteps)
        let k = stiffness
        let c = damping

        for _ in 0..<subSteps {
            step(&curX, &velX, target: targetRect.origin.x, dt: subDt, k: k, c: c)
            step(&curY, &velY, target: targetRect.origin.y, dt: subDt, k: k, c: c)
            if animatesSize {
                step(&curW, &velW, target: targetRect.size.width, dt: subDt, k: k, c: c)
                step(&curH, &velH, target: targetRect.size.height, dt: subDt, k: k, c: c)
            }
        }

        let posErr = hypot(curX - targetRect.origin.x, curY - targetRect.origin.y)
        let posVel = hypot(velX, velY)
        let sizeErr = animatesSize ? hypot(curW - targetRect.size.width, curH - targetRect.size.height) : 0
        let sizeVel = animatesSize ? hypot(velW, velH) : 0

        if posErr < 0.25 && posVel < 2.0 && sizeErr < 0.25 && sizeVel < 2.0 {
            let finalTarget = targetRect
            let stepCb = onStep
            let completion = onComplete
            stop()
            if animatesSize {
                win.setFrame(finalTarget, display: true)
            } else {
                win.setFrameOrigin(finalTarget.origin)
            }
            stepCb?(finalTarget)
            completion?()
            return
        }

        let scale = max(1, win.backingScaleFactor)
        let rx = (curX * scale).rounded() / scale
        let ry = (curY * scale).rounded() / scale

        if animatesSize {
            let rw = (max(48, curW) * scale).rounded() / scale
            let rh = (max(48, curH) * scale).rounded() / scale
            let rect = NSRect(x: rx, y: ry, width: rw, height: rh)
            win.setFrame(rect, display: true)
            onStep?(rect)
        } else {
            let pt = NSPoint(x: rx, y: ry)
            win.setFrameOrigin(pt)
            onStep?(NSRect(origin: pt, size: win.frame.size))
        }
    }

    private func step(_ value: inout CGFloat, _ velocity: inout CGFloat, target: CGFloat, dt: CGFloat, k: CGFloat, c: CGFloat) {
        let accel = -k * (value - target) - c * velocity
        velocity += accel * dt
        value += velocity * dt
    }
}

/// Handles smooth live window dragging, flick velocity estimation, macOS Picture-in-Picture
/// corner snapping (hold `⌘` to move freely anywhere; drop near the Dock strip to tuck beside the Dock),
/// and off-screen edge stashing with a clickable/draggable chevron tab.
@MainActor
final class PopOutDragController {
    private static let pipEdgeMargin: CGFloat = 16
    private static let dockEdgeMargin: CGFloat = 10
    static let stashVisibleWidth: CGFloat = 42
    static let stashOffscreenBleed: CGFloat = 20
    static let stashTabWidth: CGFloat = stashVisibleWidth + stashOffscreenBleed
    static let stashTabHeight: CGFloat = 112

    private weak var window: NSWindow?
    private let presentation: PopOutPresentationState
    private let normalMinSize: CGSize
    private let onPersistFrame: (NSRect) -> Void
    private let onStashChanged: (Bool) -> Void
    private let springAnimator = PopOutSpringAnimator()

    private var initialOrigin: NSPoint?
    private var initialScreenMouse: NSPoint?
    private var lastScreenMouse: NSPoint?
    private var lastEventTime: TimeInterval = 0
    private var velocity: CGPoint = .zero
    private(set) var isDragging = false
    var isAnimating: Bool { springAnimator.isRunning }

    /// Saved full-size frame from before edge-stashing so un-stashing (and frame persistence)
    /// always restores the exact pre-stash dimensions instead of the compact tab size.
    private(set) var unstashedFrame: NSRect?

    init(
        presentation: PopOutPresentationState,
        normalMinSize: CGSize,
        onPersistFrame: @escaping (NSRect) -> Void,
        onStashChanged: @escaping (Bool) -> Void
    ) {
        self.presentation = presentation
        self.normalMinSize = normalMinSize
        self.onPersistFrame = onPersistFrame
        self.onStashChanged = onStashChanged
    }

    func attach(window: NSWindow?) {
        self.window = window
    }

    func clearStashState() {
        springAnimator.stop()
        unstashedFrame = nil
        presentation.stashedEdge = nil
        presentation.isHoveringStashTab = false
        resetDragState()
    }

    // MARK: - Normal Window Drag

    func beginDrag(with event: NSEvent) {
        guard let win = window else { return }
        springAnimator.stop()
        let currentOrigin = win.frame.origin

        let screenPt = NSEvent.mouseLocation
        initialOrigin = currentOrigin
        initialScreenMouse = screenPt
        lastScreenMouse = screenPt
        lastEventTime = event.timestamp
        velocity = .zero
        isDragging = true
    }

    func updateDrag(with event: NSEvent) {
        guard isDragging,
              let win = window,
              let initialOrigin,
              let initialScreenMouse else {
            return
        }

        let current = NSEvent.mouseLocation
        let dt = event.timestamp - lastEventTime
        if let prev = lastScreenMouse, dt > 0.001 && dt < 0.25 {
            let vx = (current.x - prev.x) / dt
            let vy = (current.y - prev.y) / dt
            velocity.x = velocity.x * 0.45 + vx * 0.55
            velocity.y = velocity.y * 0.45 + vy * 0.55
        }
        lastScreenMouse = current
        lastEventTime = event.timestamp

        var target = NSPoint(
            x: initialOrigin.x + (current.x - initialScreenMouse.x),
            y: initialOrigin.y + (current.y - initialScreenMouse.y)
        )

        let activeScreen = NSScreen.screens.first(where: { $0.frame.contains(current) })
            ?? win.screen
            ?? NSScreen.main
        if let activeScreen {
            let maxOriginY = activeScreen.visibleFrame.maxY - win.frame.height
            if target.y > maxOriginY { target.y = maxOriginY }
            if target.y < activeScreen.frame.minY { target.y = activeScreen.frame.minY }
        }

        win.setFrameOrigin(target)
    }

    func endDrag(with event: NSEvent) {
        guard isDragging, let win = window, let startOrigin = initialOrigin else {
            resetDragState()
            return
        }

        let holdFree = event.modifierFlags.contains(.command) || NSEvent.modifierFlags.contains(.command)
        let idleSinceLastMove = max(0, event.timestamp - lastEventTime)
        let velocityDecay: CGFloat = idleSinceLastMove > 0.10 ? 0 : CGFloat(exp(-idleSinceLastMove * 24.0))
        let releaseVelocity = CGPoint(
            x: velocity.x * velocityDecay,
            y: velocity.y * velocityDecay
        )
        let currentFrame = win.frame
        let movedDist = hypot(currentFrame.origin.x - startOrigin.x, currentFrame.origin.y - startOrigin.y)

        resetDragState()

        guard movedDist >= 2.0 else { return }

        // Check whether the user dragged or flicked the window past an outer screen edge to stash it.
        if let stashEdge = detectStashEdge(for: currentFrame, velocity: releaseVelocity, holdFree: holdFree, on: win) {
            stash(window: win, to: stashEdge, velocity: releaseVelocity)
            return
        }

        if holdFree {
            onPersistFrame(currentFrame)
            return
        }

        snapToNearestCorner(window: win, velocity: releaseVelocity)
    }

    func cancelDrag() {
        springAnimator.stop()
        resetDragState()
    }

    // MARK: - Stashed Tab Interaction (Click to Reveal, Pull Inward to Reveal, Slide Vertically)

    private var stashInitialOrigin: NSPoint?
    private var stashInitialScreen: NSPoint?
    private var stashDidDrag = false

    func beginStashTabInteraction(with event: NSEvent) {
        guard let win = window else { return }
        springAnimator.stop()
        stashInitialOrigin = win.frame.origin
        stashInitialScreen = NSEvent.mouseLocation
        stashDidDrag = false
        isDragging = true
    }

    func updateStashTabInteraction(with event: NSEvent) {
        guard let win = window,
              let edge = presentation.stashedEdge,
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

        // Pulling inward >= 22 pt immediately glides the pop-out window back out onto the screen.
        let pulledInward = (edge == .right && dx <= -22) || (edge == .left && dx >= 22)
        if pulledInward {
            stashInitialOrigin = nil
            stashInitialScreen = nil
            stashDidDrag = false
            isDragging = false
            unstash()
            return
        }

        // Otherwise allow sliding the tucked tab smoothly up and down along the screen edge.
        if let screen = screenFor(frame: win.frame, fallbackWindow: win) {
            let minY = screen.frame.minY + Self.dockEdgeMargin
            let maxY = max(minY, screen.visibleFrame.maxY - win.frame.height - Self.dockEdgeMargin)
            let clampedY = min(maxY, max(minY, initialOrigin.y + dy))
            win.setFrameOrigin(NSPoint(x: initialOrigin.x, y: clampedY))
        }
    }

    func endStashTabInteraction(with event: NSEvent) {
        let wasDrag = stashDidDrag
        stashInitialOrigin = nil
        stashInitialScreen = nil
        stashDidDrag = false
        isDragging = false

        if !wasDrag {
            unstash()
        }
    }

    // MARK: - Stash / Unstash Transitions

    func unstash() {
        guard let win = window, let edge = presentation.stashedEdge else { return }
        let tabFrame = win.frame
        let screen = screenFor(frame: tabFrame, fallbackWindow: win)
        let saved = unstashedFrame ?? NSRect(origin: tabFrame.origin, size: CGSize(width: 360, height: 420))

        win.contentMinSize = normalMinSize
        presentation.stashedEdge = nil
        presentation.isHoveringStashTab = false
        onStashChanged(false)

        let targetFrame: NSRect
        if let screen {
            let visible = screen.visibleFrame
            let full = screen.frame
            let w = saved.width
            let h = saved.height
            let bottomDockBand = visible.minY - full.minY
            let inBottomDockBand = bottomDockBand >= 24 && tabFrame.minY < visible.minY + 12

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
                let idealY = tabFrame.midY - h * 0.5
                let minY = visible.minY + Self.pipEdgeMargin
                let maxY = max(minY, visible.maxY - h - Self.pipEdgeMargin)
                y = min(maxY, max(minY, idealY))
            }
            targetFrame = NSRect(x: x, y: y, width: w, height: h)
        } else {
            targetFrame = saved
        }

        unstashedFrame = nil

        springAnimator.animate(
            window: win,
            to: targetFrame,
            response: 0.42,
            dampingRatio: 0.90,
            onComplete: { [weak self] in
                self?.onPersistFrame(targetFrame)
            }
        )
    }

    private func stash(window win: NSWindow, to edge: PopOutStashEdge, velocity: CGPoint = .zero) {
        let currentFrame = win.frame
        guard let screen = screenFor(frame: currentFrame, fallbackWindow: win) else { return }

        // Save the full on-screen size and nearest on-screen position before collapsing into the edge tab.
        let visible = screen.visibleFrame
        let full = screen.frame
        let restoredX = edge == .left
            ? visible.minX + Self.pipEdgeMargin
            : max(visible.minX + Self.pipEdgeMargin, visible.maxX - currentFrame.width - Self.pipEdgeMargin)
        let savedRect = NSRect(x: restoredX, y: currentFrame.origin.y, width: currentFrame.width, height: currentFrame.height)
        unstashedFrame = savedRect
        onPersistFrame(savedRect)

        let tabW = Self.stashTabWidth
        let tabH = Self.stashTabHeight
        let minY = full.minY + Self.dockEdgeMargin
        let maxY = max(minY, visible.maxY - tabH - Self.dockEdgeMargin)
        let tabY = min(maxY, max(minY, currentFrame.midY - tabH * 0.5))
        let tabX: CGFloat = edge == .right
            ? full.maxX - Self.stashVisibleWidth
            : full.minX - Self.stashOffscreenBleed

        let stashedRect = NSRect(x: tabX, y: tabY, width: tabW, height: tabH)

        // Allow the window to animate cleanly down to the native Apple PiP edge tab size.
        win.contentMinSize = NSSize(width: tabW, height: tabH)
        withAnimation(MiniPlayerMotion.smooth) {
            presentation.stashedEdge = edge
            presentation.isHoveringStashTab = false
        }
        onStashChanged(true)

        springAnimator.animate(
            window: win,
            to: stashedRect,
            initialVelocity: velocity,
            response: 0.42,
            dampingRatio: 0.90
        )
    }

    private func detectStashEdge(
        for frame: NSRect,
        velocity: CGPoint,
        holdFree: Bool,
        on win: NSWindow
    ) -> PopOutStashEdge? {
        guard let screen = screenFor(frame: frame, fallbackWindow: win) else { return nil }
        let full = screen.frame
        let overhangThreshold = frame.width * (holdFree ? 0.45 : 0.28)

        let leftOverhang = full.minX - frame.minX
        if !hasAdjacentScreen(from: screen, side: .left) {
            if leftOverhang >= overhangThreshold || (!holdFree && leftOverhang >= 12 && velocity.x <= -380) {
                return .left
            }
        }

        let rightOverhang = frame.maxX - full.maxX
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
            let verticalOverlap = o.maxY > f.minY + 10 && o.minY < f.maxY - 10
            guard verticalOverlap else { continue }
            switch side {
            case .left:
                if abs(o.maxX - f.minX) <= 8 { return true }
            case .right:
                if abs(o.minX - f.maxX) <= 8 { return true }
            }
        }
        return false
    }

    private func screenFor(frame: NSRect, fallbackWindow: NSWindow) -> NSScreen? {
        let center = NSPoint(x: frame.midX, y: frame.midY)
        if let containing = NSScreen.screens.first(where: { $0.frame.contains(center) }) {
            return containing
        }
        // When dragged partially off-screen, pick the display with largest area intersection.
        var bestScreen: NSScreen?
        var bestArea: CGFloat = 0
        for screen in NSScreen.screens {
            let overlap = screen.frame.intersection(frame)
            guard !overlap.isNull, overlap.width > 0, overlap.height > 0 else { continue }
            let area = overlap.width * overlap.height
            if area > bestArea {
                bestArea = area
                bestScreen = screen
            }
        }
        if let bestScreen { return bestScreen }
        return fallbackWindow.screen ?? NSScreen.main ?? NSScreen.screens.first
    }

    private func resetDragState() {
        initialOrigin = nil
        initialScreenMouse = nil
        lastScreenMouse = nil
        lastEventTime = 0
        velocity = .zero
        isDragging = false
    }

    /// Snaps smoothly like macOS Picture-in-Picture across all 9 screen anchor positions:
    /// top-left, top-middle, top-right, middle-left, center, middle-right, bottom-left,
    /// bottom-middle, and bottom-right — plus Dock-adjacent corners when dragged down beside the Dock.
    private func snapToNearestCorner(window win: NSWindow, velocity: CGPoint) {
        let frame = win.frame
        let w = frame.width
        let h = frame.height

        let projDX = min(180, max(-180, velocity.x * 0.08))
        let projDY = min(180, max(-180, velocity.y * 0.08))
        let projectedOrigin = NSPoint(x: frame.origin.x + projDX, y: frame.origin.y + projDY)
        let projectedCenter = NSPoint(x: projectedOrigin.x + w * 0.5, y: projectedOrigin.y + h * 0.5)

        let screen = NSScreen.screens.first(where: { $0.frame.contains(projectedCenter) })
            ?? screenFor(frame: frame, fallbackWindow: win)
        guard let screen else { return }

        let visible = screen.visibleFrame
        let full = screen.frame
        let margin = Self.pipEdgeMargin
        let dockMargin = Self.dockEdgeMargin

        let bottomDockBand = visible.minY - full.minY
        let leftDockBand = visible.minX - full.minX
        let rightDockBand = full.maxX - visible.maxX

        let target: NSPoint

        if bottomDockBand >= 24 && (frame.minY < visible.minY + 12 || projectedOrigin.y < visible.minY - 8) {
            // Dropped in or flicked down into the empty space beside a bottom Dock.
            let dockLeftX = full.minX + dockMargin
            let dockRightX = max(dockLeftX, full.maxX - w - dockMargin)
            let snapX = projectedCenter.x < full.midX ? dockLeftX : dockRightX
            let centeredInDockY = full.minY + (bottomDockBand - h) * 0.5
            let snapY = min(visible.maxY - h, max(full.minY + 6, centeredInDockY))
            target = NSPoint(x: snapX, y: snapY)
        } else if leftDockBand >= 24 && frame.minX < visible.minX + 12 {
            let snapX = full.minX + dockMargin
            let snapY = projectedCenter.y < full.midY
                ? full.minY + dockMargin
                : max(full.minY + dockMargin, visible.maxY - h - dockMargin)
            target = NSPoint(x: snapX, y: snapY)
        } else if rightDockBand >= 24 && frame.maxX > visible.maxX - 12 {
            let snapX = max(full.minX + dockMargin, full.maxX - w - dockMargin)
            let snapY = projectedCenter.y < full.midY
                ? full.minY + dockMargin
                : max(full.minY + dockMargin, visible.maxY - h - dockMargin)
            target = NSPoint(x: snapX, y: snapY)
        } else {
            // Full 3x3 snap grid across `visibleFrame`:
            // Top-Left, Top-Middle, Top-Right,
            // Middle-Left, Center, Middle-Right,
            // Bottom-Left, Bottom-Middle, Bottom-Right.
            let leftX = visible.minX + margin
            let rightX = max(leftX, visible.maxX - w - margin)
            let centerX = min(rightX, max(leftX, visible.midX - w * 0.5))

            let bottomY = visible.minY + margin
            let topY = max(bottomY, visible.maxY - h - margin)
            let middleY = min(topY, max(bottomY, visible.midY - h * 0.5))

            let xs = [leftX, centerX, rightX]
            let ys = [bottomY, middleY, topY]
            var bestTarget = NSPoint(x: leftX, y: topY)
            var bestDistance = CGFloat.greatestFiniteMagnitude
            for x in xs {
                for y in ys {
                    let dist = hypot(x - projectedOrigin.x, y - projectedOrigin.y)
                    if dist < bestDistance {
                        bestDistance = dist
                        bestTarget = NSPoint(x: x, y: y)
                    }
                }
            }
            target = bestTarget
        }

        let finalRect = NSRect(origin: target, size: frame.size)
        if hypot(target.x - frame.origin.x, target.y - frame.origin.y) < 1.0 {
            onPersistFrame(finalRect)
            return
        }

        // Smooth 120 Hz ProMotion critically-damped spring inheriting live release velocity.
        springAnimator.animate(
            window: win,
            to: finalRect,
            initialVelocity: velocity,
            response: 0.62,
            dampingRatio: 0.98,
            onComplete: { [weak self] in
                self?.onPersistFrame(finalRect)
            }
        )
    }
}

/// Resizable floating window styled with Droppy's `DroppyPanelSurface`, built on a standard
/// transparent-titlebar `NSWindow` (matching Droppy's own fixed-hosting window assembly) with
/// macOS Picture-in-Picture corner snapping, `⌘`-drag free placement, Dock-side sizing, and
/// drag-off-screen edge stashing.
@MainActor
final class PopOutLyricsWindowController: NSObject, NSWindowDelegate {
    private static let framePrefKey = BetterLyricsDroplet.popOutFramePrefKey
    private static let wasOpenPrefKey = BetterLyricsDroplet.popOutWasOpenPrefKey
    private static let defaultSize = CGSize(width: 360, height: 420)
    /// Small enough to fit comfortably in the empty space beside even a compact macOS Dock.
    private static let minSize = CGSize(width: 160, height: 52)
    private static let maxSize = CGSize(width: 780, height: 960)
    private static let cornerRadius: CGFloat = 24

    private struct SavedFrame: Codable {
        let x: Double
        let y: Double
        let width: Double
        let height: Double
    }

    private final class PopOutWindow: NSPanel {
        struct ResizeEdges: OptionSet {
            let rawValue: UInt8
            static let left = ResizeEdges(rawValue: 1 << 0)
            static let right = ResizeEdges(rawValue: 1 << 1)
            static let bottom = ResizeEdges(rawValue: 1 << 2)
            static let top = ResizeEdges(rawValue: 1 << 3)
        }

        var isResizingAllowed: (() -> Bool)?
        var onWillBeginResize: (() -> Void)?
        var onDidEndResize: ((NSRect) -> Void)?

        private var activeResizeEdges: ResizeEdges = []
        private var resizeStartMouse: NSPoint = .zero
        private var resizeStartFrame: NSRect = .zero
        private var isShowingResizeCursor = false

        override var canBecomeKey: Bool { true }
        override var canBecomeMain: Bool { false }

        /// Block AppKit server-side drags and zoom/fill gestures so macOS automatic window
        /// tiling/snapping overlays never intercept or hijack the pop-out window.
        override func performDrag(with event: NSEvent) {}
        override func performZoom(_ sender: Any?) {}

        /// Prevents AppKit from pushing the window back up above the Dock or back on-screen
        /// horizontally when edge-stashing, while keeping the top edge below the menu bar.
        override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
            guard let targetScreen = screen ?? self.screen ?? NSScreen.main else { return frameRect }
            var rect = frameRect
            let visible = targetScreen.visibleFrame
            let full = targetScreen.frame
            if rect.maxY > visible.maxY {
                rect.origin.y = visible.maxY - rect.height
            }
            if rect.minY < full.minY {
                rect.origin.y = full.minY
            }
            return rect
        }

        /// Handles edge and corner resizing directly via `setFrame` so macOS AppKit's native
        /// resize loop never refuses to shrink the top edge below `visibleFrame.minY` when the
        /// pop-out window is already sitting beside the Dock.
        override func sendEvent(_ event: NSEvent) {
            switch event.type {
            case .leftMouseDown:
                if isResizingAllowed?() ?? true {
                    let edges = resizeHitEdges(for: event.locationInWindow)
                    if !edges.isEmpty {
                        onWillBeginResize?()
                        activeResizeEdges = edges
                        resizeStartMouse = NSEvent.mouseLocation
                        resizeStartFrame = frame
                        applyResizeCursor(for: edges)
                        return
                    }
                }
            case .leftMouseDragged:
                if !activeResizeEdges.isEmpty {
                    performCustomResize()
                    applyResizeCursor(for: activeResizeEdges)
                    return
                }
            case .leftMouseUp:
                if !activeResizeEdges.isEmpty {
                    activeResizeEdges = []
                    resetResizeCursorIfNeeded()
                    onDidEndResize?(frame)
                    return
                }
            case .mouseMoved:
                if activeResizeEdges.isEmpty {
                    if isResizingAllowed?() ?? true {
                        let edges = resizeHitEdges(for: event.locationInWindow)
                        if !edges.isEmpty {
                            applyResizeCursor(for: edges)
                        } else {
                            resetResizeCursorIfNeeded()
                        }
                    } else {
                        resetResizeCursorIfNeeded()
                    }
                }
            case .mouseExited:
                if activeResizeEdges.isEmpty {
                    resetResizeCursorIfNeeded()
                }
            default:
                break
            }
            super.sendEvent(event)
        }

        private func resizeHitEdges(for p: NSPoint) -> ResizeEdges {
            let w = frame.width
            let h = frame.height
            let outerMargin: CGFloat = 8
            guard p.x >= -outerMargin && p.x <= w + outerMargin && p.y >= -outerMargin && p.y <= h + outerMargin else {
                return []
            }

            let innerEdge: CGFloat = 6
            let cornerInset: CGFloat = (h < 100) ? 10 : 14

            // Protect Close and Pin buttons on the top-left of the bar so clicks there never start a resize.
            let nearTopButtons = (p.x >= 7 && p.x <= 72 && p.y >= h - 34 && p.y <= h - 2.5)
            if nearTopButtons {
                return []
            }

            let isOutsideHoriz = p.x < 0 || p.x > w
            let isOutsideVert = p.y < 0 || p.y > h

            var edges: ResizeEdges = []
            if p.x <= innerEdge { edges.insert(.left) }
            else if p.x >= w - innerEdge { edges.insert(.right) }

            let topThreshold: CGFloat = (p.x >= 7 && p.x <= 72 && h < 100) ? 2.5 : innerEdge
            if p.y <= innerEdge { edges.insert(.bottom) }
            else if p.y >= h - topThreshold { edges.insert(.top) }

            // Expand rounded corner grab zones when already on an edge or in the outer halo.
            if !edges.isEmpty || isOutsideHoriz || isOutsideVert {
                if edges.contains(.top) || edges.contains(.bottom) {
                    let leftCornerLimit: CGFloat = (edges.contains(.top) && h < 100) ? 7 : cornerInset
                    if p.x <= leftCornerLimit { edges.insert(.left) }
                    else if p.x >= w - cornerInset { edges.insert(.right) }
                }
                if edges.contains(.left) || edges.contains(.right) {
                    if p.y <= cornerInset { edges.insert(.bottom) }
                    else if p.y >= h - cornerInset {
                        if !(edges.contains(.left) && h < 100 && p.x >= 7) {
                            edges.insert(.top)
                        }
                    }
                }
            }

            return edges
        }

        private func performCustomResize() {
            let currentMouse = NSEvent.mouseLocation
            let dx = currentMouse.x - resizeStartMouse.x
            let dy = currentMouse.y - resizeStartMouse.y

            let minW = max(contentMinSize.width, 160)
            let minH = max(contentMinSize.height, 52)
            let maxW = contentMaxSize.width > 0 ? contentMaxSize.width : 780
            let maxH = contentMaxSize.height > 0 ? contentMaxSize.height : 960

            let targetScreen = self.screen ?? NSScreen.main
            let visible = targetScreen?.visibleFrame
            let full = targetScreen?.frame

            var newX = resizeStartFrame.origin.x
            var newY = resizeStartFrame.origin.y
            var newW = resizeStartFrame.size.width
            var newH = resizeStartFrame.size.height

            if activeResizeEdges.contains(.right) {
                newW = min(maxW, max(minW, resizeStartFrame.width + dx))
            } else if activeResizeEdges.contains(.left) {
                newW = min(maxW, max(minW, resizeStartFrame.width - dx))
                newX = resizeStartFrame.maxX - newW
            }

            if activeResizeEdges.contains(.top) {
                var proposedH = min(maxH, max(minH, resizeStartFrame.height + dy))
                if let visible, newY + proposedH > visible.maxY {
                    proposedH = max(minH, visible.maxY - newY)
                }
                newH = proposedH
            } else if activeResizeEdges.contains(.bottom) {
                var proposedH = min(maxH, max(minH, resizeStartFrame.height - dy))
                var proposedY = resizeStartFrame.maxY - proposedH
                if let full, proposedY < full.minY {
                    proposedY = full.minY
                    proposedH = max(minH, resizeStartFrame.maxY - proposedY)
                }
                newY = proposedY
                newH = proposedH
            }

            setFrame(NSRect(x: newX, y: newY, width: newW, height: newH), display: true)
        }

        private func applyResizeCursor(for edges: ResizeEdges) {
            let cursor: NSCursor
            if #available(macOS 15.0, *) {
                let pos: NSCursor.FrameResizePosition
                switch (edges.contains(.left), edges.contains(.right), edges.contains(.top), edges.contains(.bottom)) {
                case (true, false, true, false): pos = .topLeft
                case (false, true, true, false): pos = .topRight
                case (true, false, false, true): pos = .bottomLeft
                case (false, true, false, true): pos = .bottomRight
                case (true, false, false, false): pos = .left
                case (false, true, false, false): pos = .right
                case (false, false, true, false): pos = .top
                default: pos = .bottom
                }
                cursor = NSCursor.frameResize(position: pos, directions: .all)
            } else {
                if edges.contains(.left) || edges.contains(.right) {
                    cursor = NSCursor.resizeLeftRight
                } else {
                    cursor = NSCursor.resizeUpDown
                }
            }
            cursor.set()
            isShowingResizeCursor = true
        }

        private func resetResizeCursorIfNeeded() {
            if isShowingResizeCursor {
                NSCursor.arrow.set()
                isShowingResizeCursor = false
            }
        }
    }

    /// Mirrors Droppy's `DroppyFixedWindowHostingView` policy so `NSHostingView` never fights the
    /// window frame or triggers macOS 26/27 constraint re-entry during live 120 fps lyrics ticks,
    /// while enabling first-click interaction even when another app is active.
    final class FixedFirstMouseHostingView<Content: View>: NSHostingView<Content> {
        private var pinnedSafeAreaInsets: NSEdgeInsets?

        required init(rootView: Content) {
            super.init(rootView: rootView)
            applyPolicy()
        }

        @MainActor required dynamic init?(coder: NSCoder) {
            super.init(coder: coder)
            applyPolicy()
        }

        private func applyPolicy() {
            sizingOptions = []
            translatesAutoresizingMaskIntoConstraints = true
            autoresizingMask = [.width, .height]
            safeAreaRegions = []
            setContentHuggingPriority(.defaultLow, for: .horizontal)
            setContentHuggingPriority(.defaultLow, for: .vertical)
            setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        }

        override var safeAreaInsets: NSEdgeInsets {
            if let pinnedSafeAreaInsets { return pinnedSafeAreaInsets }
            let insets = super.safeAreaInsets
            pinnedSafeAreaInsets = insets
            return insets
        }

        override var mouseDownCanMoveWindow: Bool { false }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func setFrameSize(_ newSize: NSSize) {
            let targetSize = superview?.bounds.size ?? newSize
            guard targetSize != frame.size else { return }
            super.setFrameSize(targetSize)
        }
    }

    private weak var droplet: BetterLyricsDroplet?
    private var window: PopOutWindow?
    private let browseState = LyricsBrowseState()
    private let interactionFeedback = LyricsInteractionFeedback()
    private let presentationState = PopOutPresentationState()
    private lazy var dragController = PopOutDragController(
        presentation: presentationState,
        normalMinSize: Self.minSize,
        onPersistFrame: { [weak self] frame in
            self?.schedulePersistFrame(frame)
        },
        onStashChanged: { [weak self] _ in
            self?.refreshVisibilityState()
        }
    )
    private let surfaceToken = UUID()
    private var isRegisteredVisible = false
    private var saveFrameWorkItem: DispatchWorkItem?
    private var isAppTerminating = false
    private var terminateObserver: NSObjectProtocol?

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
                dragController.unstash()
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
            applyFloatingBehavior(to: existing, alwaysOnTop: droplet.popOutAlwaysOnTop)
            presentWindow(existing, alwaysOnTop: droplet.popOutAlwaysOnTop, makeKey: makeKey)
            if presentationState.stashedEdge != nil {
                dragController.unstash()
            }
            syncVisibility(true)
            droplet.popOutVisibilityDidChange()
            return
        }

        presentationState.stashedEdge = nil
        presentationState.isHoveringStashTab = false

        let initialRect = restoredOrCenteredFrame()
        let win = PopOutWindow(
            contentRect: initialRect,
            styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        win.title = "Better Lyrics"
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
        win.hasShadow = true
        // Disable AppKit's native window dragging and tabbing so macOS automatic edge-tiling /
        // window-snapping overlays never intercept drags; `PopOutDragController` handles movement.
        win.isMovable = false
        win.isMovableByWindowBackground = false
        win.tabbingMode = .disallowed
        win.becomesKeyOnlyIfNeeded = false
        win.hidesOnDeactivate = false
        win.isReleasedWhenClosed = false
        win.acceptsMouseMovedEvents = true
        win.contentMinSize = Self.minSize
        win.contentMaxSize = Self.maxSize
        win.delegate = self
        win.isResizingAllowed = { [weak self] in
            guard let self else { return false }
            return self.presentationState.stashedEdge == nil && !self.dragController.isDragging
        }
        win.onWillBeginResize = { [weak self] in
            self?.dragController.cancelDrag()
        }
        win.onDidEndResize = { [weak self] newFrame in
            self?.schedulePersistFrame(newFrame)
        }
        applyFloatingBehavior(to: win, alwaysOnTop: droplet.popOutAlwaysOnTop)
        dragController.attach(window: win)

        let rootView = PopOutLyricsContentView(
            droplet: droplet,
            browseState: browseState,
            interactionFeedback: interactionFeedback,
            presentationState: presentationState,
            dragController: dragController,
            cornerRadius: Self.cornerRadius,
            onClose: { [weak self] in self?.close() }
        )
        let hosting = FixedFirstMouseHostingView(rootView: rootView)
        hosting.wantsLayer = true
        hosting.layer?.backgroundColor = NSColor.clear.cgColor

        let container = NSView(frame: NSRect(origin: .zero, size: initialRect.size))
        container.autoresizingMask = [.width, .height]
        hosting.frame = container.bounds
        container.addSubview(hosting)
        win.contentView = container

        window = win
        presentWindow(win, alwaysOnTop: droplet.popOutAlwaysOnTop, makeKey: makeKey)
        syncVisibility(true)
        droplet.popOutVisibilityDidChange()
    }

    func close(persistClosed: Bool = true) {
        if persistClosed {
            droplet?.host?.preferences.setValue(false, forKey: Self.wasOpenPrefKey)
        }
        saveFrameWorkItem?.cancel()
        saveFrameWorkItem = nil
        if let win = window {
            let frameToSave = dragController.unstashedFrame ?? win.frame
            persistFrame(frameToSave)
            dragController.clearStashState()
            dragController.attach(window: nil)
            win.delegate = nil
            win.orderOut(nil)
            win.contentView = nil
            window = nil
        } else {
            dragController.clearStashState()
        }
        browseState.cancelTimers()
        browseState.resetLyricsBrowse(animated: false)
        interactionFeedback.hoveredLineID = nil
        interactionFeedback.pressedLineID = nil
        syncVisibility(false)
        droplet?.popOutVisibilityDidChange()
    }

    func updateFloatingPreference(_ alwaysOnTop: Bool) {
        guard let window else { return }
        applyFloatingBehavior(to: window, alwaysOnTop: alwaysOnTop)
    }

    // MARK: - NSWindowDelegate

    func windowShouldZoom(_ window: NSWindow, toFrame newFrame: NSRect) -> Bool {
        false
    }

    func windowDidMove(_ notification: Notification) {
        guard !dragController.isDragging, !dragController.isAnimating, presentationState.stashedEdge == nil, let win = window else { return }
        schedulePersistFrame(win.frame)
    }

    func windowDidResize(_ notification: Notification) {
        guard !dragController.isAnimating, presentationState.stashedEdge == nil, let win = window else { return }
        schedulePersistFrame(win.frame)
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

    func windowWillClose(_ notification: Notification) {
        close(persistClosed: !isAppTerminating)
    }

    // MARK: - Helpers

    private func applyFloatingBehavior(to win: PopOutWindow, alwaysOnTop: Bool) {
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
            droplet.controller.registerVisibleSurface(surfaceToken, isShelfWidget: false)
        } else {
            droplet.controller.unregisterVisibleSurface(surfaceToken, isShelfWidget: false)
        }
    }

    private func schedulePersistFrame(_ frame: NSRect) {
        saveFrameWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.persistFrame(frame)
        }
        saveFrameWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: work)
    }

    private func persistFrame(_ frame: NSRect) {
        guard frame.width >= Self.minSize.width && frame.height >= Self.minSize.height else { return }
        let saved = SavedFrame(
            x: frame.origin.x,
            y: frame.origin.y,
            width: frame.size.width,
            height: frame.size.height
        )
        droplet?.host?.preferences.setValue(saved, forKey: Self.framePrefKey)
    }

    private func restoredOrCenteredFrame() -> NSRect {
        let screenFrames = NSScreen.screens.map(\.frame)
        if let saved = droplet?.host?.preferences.value(forKey: Self.framePrefKey, as: SavedFrame.self) {
            let candidate = NSRect(
                x: saved.x,
                y: saved.y,
                width: min(Self.maxSize.width, max(Self.minSize.width, saved.width)),
                height: min(Self.maxSize.height, max(Self.minSize.height, saved.height))
            )
            if screenFrames.contains(where: { $0.intersects(candidate.insetBy(dx: 16, dy: 16)) }) {
                return candidate
            }
        }
        let screenFrame = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame
            ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        return NSRect(
            x: screenFrame.midX - Self.defaultSize.width / 2,
            y: screenFrame.midY - Self.defaultSize.height / 2,
            width: Self.defaultSize.width,
            height: Self.defaultSize.height
        )
    }
}

// MARK: - Pop-Out Window Content & Native AppKit Controls

/// Content inside the pop-out window: switches smoothly between the full/compact lyrics stage
/// and macOS Picture-in-Picture's sleek edge-stashed chevron tab when dragged off-screen.
private struct PopOutLyricsContentView: View {
    private static let topBarHeight: CGFloat = 44
    private static let compactThresholdHeight: CGFloat = 150

    @ObservedObject var droplet: BetterLyricsDroplet
    let browseState: LyricsBrowseState
    let interactionFeedback: LyricsInteractionFeedback
    let presentationState: PopOutPresentationState
    let dragController: PopOutDragController
    let cornerRadius: CGFloat
    let onClose: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var isTopBarHovered = false
    @State private var isWindowHovered = false

    var body: some View {
        GeometryReader { proxy in
            let height = proxy.size.height
            let stashedEdge = presentationState.stashedEdge
            let isCompact = height < Self.compactThresholdHeight
            let resolvedRadius: CGFloat = stashedEdge != nil
                ? 20
                : (isCompact ? min(cornerRadius, max(14, height * 0.26)) : cornerRadius)
            let shape = RoundedRectangle(cornerRadius: resolvedRadius, style: .continuous)

            Group {
                if let edge = stashedEdge {
                    stashedTabView(edge: edge, shape: shape)
                        .transition(.opacity)
                } else if isCompact {
                    ZStack(alignment: .top) {
                        LyricsViewportHost(
                            song: droplet.controller.song,
                            browseState: browseState,
                            interactionFeedback: interactionFeedback,
                            isOpen: droplet.isPopOutOpen && stashedEdge == nil,
                            inkBase: nil,
                            fontScale: droplet.popOutLyricFontSize / LyricsLayout.fontSize,
                            dragController: dragController,
                            onRetry: { droplet.controller.retryLyrics() },
                            onSeek: { droplet.controller.seek(to: $0) }
                        )
                        .padding(.vertical, height < 72 ? 2 : 4)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)

                        topBar(isCompact: true, windowHeight: height)
                            .opacity(isWindowHovered || isTopBarHovered ? 1 : 0)
                            .animation(.easeOut(duration: 0.14), value: isWindowHovered || isTopBarHovered)
                    }
                    .transition(.opacity)
                } else {
                    VStack(spacing: 0) {
                        topBar(isCompact: false, windowHeight: height)

                        LyricsViewportHost(
                            song: droplet.controller.song,
                            browseState: browseState,
                            interactionFeedback: interactionFeedback,
                            isOpen: droplet.isPopOutOpen && stashedEdge == nil,
                            inkBase: nil,
                            fontScale: droplet.popOutLyricFontSize / LyricsLayout.fontSize,
                            dragController: dragController,
                            onRetry: { droplet.controller.retryLyrics() },
                            onSeek: { droplet.controller.seek(to: $0) }
                        )
                        .padding(.bottom, 6)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                    .transition(.opacity)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background {
                let smallFrost = (stashedEdge != nil || height < 110) ? droplet.droppySmallSurfaceFrostAmount : 0.0
                ZStack {
                    DroppyPanelSurface(cornerRadius: resolvedRadius)
                    if smallFrost > 0.01 {
                        PopOutFrostMaterialView()
                            .clipShape(shape)
                            .opacity(smallFrost)
                            .allowsHitTesting(false)
                    }
                    // Keep a subtle >= 0.05 alpha floor inside the rounded shape so macOS WindowServer
                    // never treats transparent Liquid Glass pixels as click-through.
                    shape.fill((colorScheme == .dark ? Color.black : Color.white).opacity(stashedEdge != nil ? 0.14 : 0.06))
                }
            }
            .overlay {
                if stashedEdge != nil {
                    shape
                        .strokeBorder(
                            (colorScheme == .dark ? Color.white : Color.black).opacity(presentationState.isHoveringStashTab ? 0.20 : 0.12),
                            lineWidth: 1
                        )
                        .allowsHitTesting(false)
                }
            }
            .clipShape(shape)
            .animation(.easeOut(duration: 0.18), value: stashedEdge != nil)
            .onHover { hovering in
                isWindowHovered = hovering
            }
        }
    }

    @ViewBuilder
    private func stashedTabView(edge: PopOutStashEdge, shape: RoundedRectangle) -> some View {
        let symbol = edge == .right ? "chevron.compact.left" : "chevron.compact.right"
        let bleed = PopOutDragController.stashOffscreenBleed
        let hovered = presentationState.isHoveringStashTab
        let nudgeX: CGFloat = hovered ? (edge == .right ? -2.5 : 2.5) : 0

        ZStack {
            Image(systemName: symbol)
                .font(.system(size: 26, weight: .semibold))
                .foregroundStyle(
                    LyricInk(
                        base: nil,
                        opacity: hovered ? 0.98 : 0.80
                    )
                )
                .offset(x: nudgeX)
                .padding(.leading, edge == .left ? bleed : 0)
                .padding(.trailing, edge == .right ? bleed : 0)
                .animation(.spring(response: 0.24, dampingFraction: 0.82), value: hovered)

            PopOutStashTabCatcher(
                dragController: dragController,
                onHoverChanged: { hovering in
                    presentationState.isHoveringStashTab = hovering
                }
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Show Better Lyrics")
        .accessibilityAddTraits(.isButton)
    }

    @ViewBuilder
    private func topBar(isCompact: Bool, windowHeight: CGFloat) -> some View {
        let isUltraCompact = windowHeight < 76
        let barHeight: CGFloat = isUltraCompact ? 24 : (isCompact ? 28 : Self.topBarHeight)
        let buttonDiameter: CGFloat = isUltraCompact ? 20 : (isCompact ? 22 : 30)
        let iconSize: CGFloat = isUltraCompact ? 9.5 : (isCompact ? 10.5 : 12.5)
        let hPadding: CGFloat = isCompact ? 8 : 12

        ZStack {
            PopOutDragStripView(
                dragController: dragController,
                onHoverChanged: { hovering in
                    isTopBarHovered = hovering
                }
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            Capsule(style: .continuous)
                .fill(LyricInk(base: nil, opacity: isTopBarHovered ? 0.34 : 0.18))
                .frame(width: isCompact ? 32 : 42, height: isCompact ? 3.5 : 4)
                .allowsHitTesting(false)
                .animation(.easeOut(duration: 0.14), value: isTopBarHovered)

            HStack(spacing: isCompact ? 6 : 8) {
                PopOutCircleButton(
                    systemImage: "xmark",
                    diameter: buttonDiameter,
                    iconSize: iconSize,
                    isAccent: false,
                    helpText: "Close",
                    action: onClose
                )

                PopOutCircleButton(
                    systemImage: droplet.popOutAlwaysOnTop ? "pin.fill" : "pin",
                    diameter: buttonDiameter,
                    iconSize: iconSize,
                    isAccent: droplet.popOutAlwaysOnTop,
                    helpText: droplet.popOutAlwaysOnTop ? "Stop floating on top" : "Float above windows"
                ) {
                    droplet.popOutAlwaysOnTopBinding.wrappedValue.toggle()
                }

                Spacer(minLength: 0)
            }
            .padding(.horizontal, hPadding)
        }
        .frame(maxWidth: .infinity)
        .frame(height: barHeight)
    }
}

private final class PopOutFrostMaterialNSView: NSVisualEffectView {
    override var mouseDownCanMoveWindow: Bool { false }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

private struct PopOutFrostMaterialView: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = PopOutFrostMaterialNSView(frame: .zero)
        view.material = .popover
        view.blendingMode = .behindWindow
        view.state = .active
        return view
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSVisualEffectView, context: Context) -> CGSize? {
        CGSize(
            width: proposal.width.flatMap { $0.isFinite ? $0 : nil } ?? 0,
            height: proposal.height.flatMap { $0.isFinite ? $0 : nil } ?? 0
        )
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {
        if nsView.material != .popover { nsView.material = .popover }
        if nsView.blendingMode != .behindWindow { nsView.blendingMode = .behindWindow }
        if nsView.state != .active { nsView.state = .active }
    }
}

/// First-click interactive surface for the edge-stashed chevron tab:
/// click to reveal, drag inward to pull back out, or drag vertically to slide along the screen edge.
private struct PopOutStashTabCatcher: NSViewRepresentable {
    let dragController: PopOutDragController
    let onHoverChanged: (Bool) -> Void

    func makeNSView(context: Context) -> PopOutStashTabNSView {
        let view = PopOutStashTabNSView(frame: .zero)
        view.dragController = dragController
        view.onHoverChanged = onHoverChanged
        return view
    }

    func updateNSView(_ nsView: PopOutStashTabNSView, context: Context) {
        nsView.dragController = dragController
        nsView.onHoverChanged = onHoverChanged
    }
}

private final class PopOutStashTabNSView: NSView {
    var dragController: PopOutDragController?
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
        dragController?.beginStashTabInteraction(with: event)
    }

    override func mouseDragged(with event: NSEvent) {
        dragController?.updateStashTabInteraction(with: event)
    }

    override func mouseUp(with event: NSEvent) {
        if isShowingPointingCursor {
            NSCursor.arrow.set()
            isShowingPointingCursor = false
        }
        dragController?.endStashTabInteraction(with: event)
    }
}

/// Native AppKit drag surface for the pop-out top bar using `PopOutDragController` for live 1:1
/// dragging, Dock-side placement, flick-to-corner PiP snapping, edge stashing, and `⌘` free placement.
private struct PopOutDragStripView: NSViewRepresentable {
    let dragController: PopOutDragController
    let onHoverChanged: (Bool) -> Void

    func makeNSView(context: Context) -> PopOutDragStripNSView {
        let view = PopOutDragStripNSView(frame: .zero)
        view.dragController = dragController
        view.onHoverChanged = onHoverChanged
        return view
    }

    func updateNSView(_ nsView: PopOutDragStripNSView, context: Context) {
        nsView.dragController = dragController
        nsView.onHoverChanged = onHoverChanged
    }
}

private final class PopOutDragStripNSView: NSView {
    var dragController: PopOutDragController?
    var onHoverChanged: ((Bool) -> Void)?
    private var tracking: NSTrackingArea?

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
    }

    override func mouseExited(with event: NSEvent) {
        onHoverChanged?(false)
    }

    override func mouseDown(with event: NSEvent) {
        if event.modifierFlags.contains(.control) {
            super.mouseDown(with: event)
            return
        }
        dragController?.beginDrag(with: event)
    }

    override func mouseDragged(with event: NSEvent) {
        dragController?.updateDrag(with: event)
    }

    override func mouseUp(with event: NSEvent) {
        dragController?.endDrag(with: event)
    }
}

/// First-click responsive circular wash control backed by an AppKit responder view so Close
/// and Pin always highlight on hover and fire on the very first click even when another app is active.
private struct PopOutCircleButton: View {
    let systemImage: String
    let diameter: CGFloat
    let iconSize: CGFloat
    let isAccent: Bool
    var usesDarkSurface: Bool = false
    let helpText: String
    let action: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var isHovered = false
    @State private var isPressed = false

    private var onDark: Bool {
        usesDarkSurface || colorScheme == .dark
    }

    private var fillColor: Color {
        if isAccent {
            return Color.accentColor.opacity(isPressed ? 0.44 : (isHovered ? 0.34 : 0.24))
        }
        let base: Color = onDark ? .white : .black
        return base.opacity(isPressed ? 0.24 : (isHovered ? 0.16 : 0.09))
    }

    private var iconColor: Color {
        if isAccent {
            return Color.accentColor
        }
        let base: Color = onDark ? .white : .black
        return base.opacity(isHovered ? 0.94 : 0.78)
    }

    var body: some View {
        ZStack {
            Circle()
                .fill(fillColor)
            Image(systemName: systemImage)
                .font(.system(size: iconSize, weight: .semibold))
                .foregroundStyle(iconColor)
        }
        .frame(width: diameter, height: diameter)
        .overlay {
            FirstMouseButtonCatcher(
                helpText: helpText,
                onHoverChanged: { isHovered = $0 },
                onPressChanged: { isPressed = $0 },
                onClick: action
            )
        }
        .animation(.easeOut(duration: 0.12), value: isHovered)
        .animation(.easeOut(duration: 0.08), value: isPressed)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(helpText)
        .accessibilityAddTraits(.isButton)
    }
}

private struct FirstMouseButtonCatcher: NSViewRepresentable {
    let helpText: String
    let onHoverChanged: (Bool) -> Void
    let onPressChanged: (Bool) -> Void
    let onClick: () -> Void

    func makeNSView(context: Context) -> FirstMouseButtonCatcherNSView {
        let view = FirstMouseButtonCatcherNSView(frame: .zero)
        configure(view)
        return view
    }

    func updateNSView(_ nsView: FirstMouseButtonCatcherNSView, context: Context) {
        configure(nsView)
    }

    private func configure(_ view: FirstMouseButtonCatcherNSView) {
        view.toolTip = helpText
        view.onHoverChanged = onHoverChanged
        view.onPressChanged = onPressChanged
        view.onClick = onClick
    }
}

private final class FirstMouseButtonCatcherNSView: NSView {
    var onHoverChanged: ((Bool) -> Void)?
    var onPressChanged: ((Bool) -> Void)?
    var onClick: (() -> Void)?

    private var tracking: NSTrackingArea?
    private var isTrackingPress = false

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
    }

    override func mouseExited(with event: NSEvent) {
        onHoverChanged?(false)
        if isTrackingPress {
            onPressChanged?(false)
        }
    }

    override func mouseDown(with event: NSEvent) {
        isTrackingPress = true
        onPressChanged?(true)
    }

    override func mouseDragged(with event: NSEvent) {
        guard isTrackingPress else { return }
        let local = convert(event.locationInWindow, from: nil)
        onPressChanged?(bounds.contains(local))
    }

    override func mouseUp(with event: NSEvent) {
        guard isTrackingPress else { return }
        isTrackingPress = false
        onPressChanged?(false)
        let local = convert(event.locationInWindow, from: nil)
        if bounds.contains(local) {
            onClick?()
        }
    }
}
