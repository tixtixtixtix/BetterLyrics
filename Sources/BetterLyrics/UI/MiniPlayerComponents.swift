import AppKit
import AVFoundation
import QuartzCore
import SwiftUI

// MARK: - Blur & Fade Transition & Apple Spring Curves

struct BlurFadeModifier: ViewModifier {
    let progress: CGFloat

    func body(content: Content) -> some View {
        content
            .opacity(Double(1.0 - progress))
            .blur(radius: LyricsMotion.isReduced ? 0 : progress * 7.0)
            .scaleEffect(LyricsMotion.isReduced ? 1.0 : (1.0 - progress * 0.025))
    }
}

extension AnyTransition {
    /// Spec transition: smooth blur & fade for views entering or leaving the Mini Player.
    static var miniPlayerBlurFade: AnyTransition {
        .modifier(
            active: BlurFadeModifier(progress: 1.0),
            identity: BlurFadeModifier(progress: 0.0)
        )
    }
}

enum MiniPlayerMotion {
    /// Primary Apple-style spring for tier morphs, artwork scale-down, and lyrics drawer growth.
    static var morph: Animation {
        LyricsMotion.isReduced
            ? .easeOut(duration: 0.16)
            : .spring(response: 0.36, dampingFraction: 0.84)
    }

    /// Buttery single-settle spring for elastic boundary snap-back and tactile button feedback.
    static var elasticSnapBack: Animation {
        LyricsMotion.isReduced
            ? .easeOut(duration: 0.14)
            : .spring(response: 0.34, dampingFraction: 0.72)
    }

    /// Smooth critically-damped curve for background cross-fades and idle collapse transitions.
    static var smooth: Animation {
        LyricsMotion.isReduced
            ? .easeOut(duration: 0.14)
            : .spring(response: 0.30, dampingFraction: 0.90)
    }
}

// MARK: - Apple-Native 6-Bar Live Audio Spectrum Waveform (Real System Audio Tap + Resting Dots)

/// Apple-native 6-bar live audio equalizer backed by real-time CoreAudio system audio FFT
/// (`LiveAudioSpectrumTap`). Collapses cleanly into 6 circular dots whenever audio is paused
/// or silent, and stops both the CoreAudio tap and DisplayLink immediately (0% idle CPU).
struct LiveWaveformView: NSViewRepresentable {
    let isPlaying: Bool
    let isActive: Bool
    let leadingColor: Color
    let trailingColor: Color
    let barCount: Int
    let barWidth: CGFloat
    let barSpacing: CGFloat
    let maxHeight: CGFloat

    init(
        isPlaying: Bool,
        isActive: Bool,
        leadingColor: Color,
        trailingColor: Color? = nil,
        barCount: Int = 6,
        barWidth: CGFloat = 2.0,
        barSpacing: CGFloat = 1.65,
        maxHeight: CGFloat = 14.5
    ) {
        self.isPlaying = isPlaying
        self.isActive = isActive
        self.leadingColor = leadingColor
        self.trailingColor = trailingColor ?? leadingColor
        self.barCount = barCount
        self.barWidth = barWidth
        self.barSpacing = barSpacing
        self.maxHeight = maxHeight
    }

    func makeNSView(context: Context) -> LiveWaveformNSView {
        let view = LiveWaveformNSView(
            barCount: barCount,
            barWidth: barWidth,
            barSpacing: barSpacing,
            maxHeight: maxHeight
        )
        view.update(
            shouldAnimate: isPlaying && isActive && !LyricsMotion.isReduced,
            leading: NSColor(leadingColor),
            trailing: NSColor(trailingColor)
        )
        return view
    }

    func updateNSView(_ nsView: LiveWaveformNSView, context: Context) {
        nsView.updateGeometry(barWidth: barWidth, barSpacing: barSpacing, maxHeight: maxHeight)
        nsView.update(
            shouldAnimate: isPlaying && isActive && !LyricsMotion.isReduced,
            leading: NSColor(leadingColor),
            trailing: NSColor(trailingColor)
        )
    }

    static func dismantleNSView(_ nsView: LiveWaveformNSView, coordinator: ()) {
        nsView.teardown()
    }
}

final class LiveWaveformNSView: NSView {
    private let gradientLayer = CAGradientLayer()
    private let maskContainer = CALayer()
    private var barLayers: [CALayer] = []
    private let barCount: Int
    private var barWidth: CGFloat
    private var barSpacing: CGFloat
    private var maxHeight: CGFloat

    private let tapToken = UUID()
    private var isRetainingTap = false
    private var shouldAnimate = false
    private var displayLink: CADisplayLink?
    private var fallbackTimer: Timer?
    private var lastFrameTime: CFTimeInterval = 0
    private var smoothedLevels: [CGFloat]
    private var barVelocities: [CGFloat]
    private var currentLeadingCG: CGColor?
    private var currentTrailingCG: CGColor?

    init(barCount: Int, barWidth: CGFloat, barSpacing: CGFloat, maxHeight: CGFloat) {
        self.barCount = max(3, barCount)
        self.barWidth = barWidth
        self.barSpacing = barSpacing
        self.maxHeight = maxHeight
        self.smoothedLevels = [CGFloat](repeating: 0, count: max(3, barCount))
        self.barVelocities = [CGFloat](repeating: 0, count: max(3, barCount))
        super.init(frame: .zero)
        wantsLayer = true
        layer?.masksToBounds = false

        gradientLayer.startPoint = CGPoint(x: 0.0, y: 0.5)
        gradientLayer.endPoint = CGPoint(x: 1.0, y: 0.5)
        gradientLayer.mask = maskContainer
        layer?.addSublayer(gradientLayer)

        let opaqueWhite = CGColor(red: 1, green: 1, blue: 1, alpha: 1)
        for _ in 0..<self.barCount {
            let bar = CALayer()
            bar.anchorPoint = CGPoint(x: 0.5, y: 0.5)
            bar.backgroundColor = opaqueWhite
            bar.allowsEdgeAntialiasing = true
            maskContainer.addSublayer(bar)
            barLayers.append(bar)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var intrinsicContentSize: NSSize {
        let totalW = CGFloat(barCount) * barWidth + CGFloat(max(0, barCount - 1)) * barSpacing
        return NSSize(width: totalW, height: maxHeight)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil && (shouldAnimate || hasNonZeroBar()) {
            startFrameLoop()
        } else if window == nil {
            stopFrameLoop()
        }
    }

    override func layout() {
        super.layout()
        layoutBars()
    }

    func updateGeometry(barWidth: CGFloat, barSpacing: CGFloat, maxHeight: CGFloat) {
        guard self.barWidth != barWidth || self.barSpacing != barSpacing || self.maxHeight != maxHeight else { return }
        self.barWidth = barWidth
        self.barSpacing = barSpacing
        self.maxHeight = maxHeight
        invalidateIntrinsicContentSize()
        layoutBars()
    }

    func update(shouldAnimate: Bool, leading: NSColor, trailing: NSColor) {
        let lCG = leading.usingColorSpace(.sRGB)?.cgColor ?? leading.cgColor
        let tCG = trailing.usingColorSpace(.sRGB)?.cgColor ?? trailing.cgColor
        if currentLeadingCG != lCG || currentTrailingCG != tCG {
            currentLeadingCG = lCG
            currentTrailingCG = tCG
            CATransaction.begin()
            CATransaction.setAnimationDuration(0.24)
            gradientLayer.colors = [lCG, tCG]
            CATransaction.commit()
        }

        if shouldAnimate != self.shouldAnimate {
            self.shouldAnimate = shouldAnimate
            if shouldAnimate {
                if !isRetainingTap {
                    isRetainingTap = true
                    LiveAudioSpectrumTap.shared.retain(token: tapToken)
                }
                startFrameLoop()
            } else {
                if isRetainingTap {
                    isRetainingTap = false
                    LiveAudioSpectrumTap.shared.release(token: tapToken)
                }
                // Keep DisplayLink running briefly until bars decay smoothly back into circular dots.
                if hasNonZeroBar() {
                    startFrameLoop()
                } else {
                    stopFrameLoop()
                    layoutBars()
                }
            }
        }
    }

    func teardown() {
        shouldAnimate = false
        if isRetainingTap {
            isRetainingTap = false
            LiveAudioSpectrumTap.shared.release(token: tapToken)
        }
        stopFrameLoop()
        for i in 0..<smoothedLevels.count {
            smoothedLevels[i] = 0
            barVelocities[i] = 0
        }
        layoutBars()
    }

    private func hasNonZeroBar() -> Bool {
        for i in 0..<barCount {
            if smoothedLevels[i] > 0.004 || abs(barVelocities[i]) > 0.01 { return true }
        }
        return false
    }

    private func startFrameLoop() {
        guard displayLink == nil && fallbackTimer == nil else { return }
        lastFrameTime = CACurrentMediaTime()
        if let win = window {
            let link = win.displayLink(target: self, selector: #selector(handleTick))
            link.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 60, preferred: 60)
            link.add(to: .main, forMode: .common)
            displayLink = link
        } else {
            let timer = Timer.scheduledTimer(withTimeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.stepFrame()
                }
            }
            RunLoop.main.add(timer, forMode: .common)
            fallbackTimer = timer
        }
    }

    private func stopFrameLoop() {
        displayLink?.invalidate()
        displayLink = nil
        fallbackTimer?.invalidate()
        fallbackTimer = nil
    }

    @objc private func handleTick() {
        stepFrame()
    }

    private func stepFrame() {
        let now = CACurrentMediaTime()
        let dt = min(1.0 / 20.0, max(1.0 / 120.0, now - lastFrameTime))
        lastFrameTime = now

        let targets: [CGFloat]
        if shouldAnimate {
            let snap = LiveAudioSpectrumTap.shared.snapshot()
            if snap.isLiveAvailable {
                targets = (0..<barCount).map { idx in
                    let srcIdx = min(snap.levels.count - 1, (idx * snap.levels.count) / max(1, barCount))
                    return CGFloat(snap.levels[srcIdx])
                }
            } else {
                // Organic multi-frequency fallback ONLY if CoreAudio tap failed to open.
                targets = (0..<barCount).map { idx in
                    let phase = now * (3.2 + Double(idx) * 0.55) + Double(idx) * 1.15
                    let secondary = now * (5.1 - Double(idx) * 0.35) + Double(idx) * 2.1
                    let raw = 0.5 + 0.32 * sin(phase) + 0.18 * sin(secondary)
                    return CGFloat(max(0.08, min(0.88, raw)))
                }
            }
        } else {
            targets = [CGFloat](repeating: 0, count: barCount)
        }

        // Fluid critically-damped 2nd-order spring physics per bar: brisk musical attack on beats
        // and silky liquid-mercury decay back toward rest (collapsing into 6 crisp circular dots).
        var anyActive = false

        for i in 0..<barCount {
            let target = targets[i]
            let cur = smoothedLevels[i]
            var vel = barVelocities[i]

            let rising = target > cur
            let stiffness: CGFloat = rising ? 460.0 : 165.0
            let damping: CGFloat = rising ? 34.0 : 23.0

            let force = (target - cur) * stiffness - vel * damping
            vel += force * CGFloat(dt)
            var next = cur + vel * CGFloat(dt)
            if next < 0 {
                next = 0
                if vel < 0 { vel = 0 }
            } else if next > 1 {
                next = 1
                if vel > 0 { vel = 0 }
            }
            if target == 0 && next < 0.003 && abs(vel) < 0.02 {
                next = 0
                vel = 0
            }
            smoothedLevels[i] = next
            barVelocities[i] = vel
            if next > 0.003 || abs(vel) > 0.015 { anyActive = true }
        }

        layoutBars()

        if !shouldAnimate && !anyActive {
            stopFrameLoop()
        }
    }

    private func layoutBars() {
        let totalW = CGFloat(barCount) * barWidth + CGFloat(max(0, barCount - 1)) * barSpacing
        let startX = (bounds.width - totalW) * 0.5 + barWidth * 0.5
        let midY = bounds.height * 0.5
        let dotH = barWidth
        let travel = max(0, maxHeight - dotH)

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        gradientLayer.frame = bounds
        maskContainer.frame = bounds
        for (idx, bar) in barLayers.enumerated() {
            let x = startX + CGFloat(idx) * (barWidth + barSpacing)
            let level = idx < smoothedLevels.count ? smoothedLevels[idx] : 0
            let h = dotH + level * travel
            bar.position = CGPoint(x: x, y: midY)
            bar.bounds = CGRect(x: 0, y: 0, width: barWidth, height: h)
            bar.cornerRadius = barWidth * 0.5
        }
        CATransaction.commit()
    }
}

// MARK: - Hardware-Decoded Looping Animated Album Artwork (AVFoundation GPU Layer)

/// Pure-GPU looping Apple Music animated album cover (`AVQueuePlayer` + `AVPlayerLooper` for
/// direct `.mp4` loops, with `.m3u8` fallback). Muted, never prevents display sleep, cross-fades
/// smoothly over static artwork only once the first video frame is ready, and pauses immediately
/// (0% CPU/GPU) when playback pauses, the player hides/stashes, or Reduce Motion is enabled.
struct AnimatedArtworkVideoView: NSViewRepresentable {
    let url: URL
    let shouldPlay: Bool

    func makeNSView(context: Context) -> AnimatedArtworkVideoNSView {
        let view = AnimatedArtworkVideoNSView(frame: .zero)
        view.update(url: url, shouldPlay: shouldPlay)
        return view
    }

    func updateNSView(_ nsView: AnimatedArtworkVideoNSView, context: Context) {
        nsView.update(url: url, shouldPlay: shouldPlay)
    }

    static func dismantleNSView(_ nsView: AnimatedArtworkVideoNSView, coordinator: ()) {
        nsView.teardown()
    }
}

final class AnimatedArtworkVideoNSView: NSView {
    private let playerLayer = AVPlayerLayer()
    private var queuePlayer: AVQueuePlayer?
    private var looper: AVPlayerLooper?
    private var hlsPlayer: AVPlayer?
    private var endObserver: NSObjectProtocol?
    private var readyObserver: NSKeyValueObservation?
    private var currentURL: URL?
    private var isPlayingDesired = false
    private var isReadyVisible = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = true
        layer?.backgroundColor = NSColor.clear.cgColor

        playerLayer.videoGravity = .resizeAspectFill
        playerLayer.opacity = 0.0
        playerLayer.backgroundColor = NSColor.clear.cgColor
        layer?.addSublayer(playerLayer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        playerLayer.frame = bounds
        CATransaction.commit()
    }

    func update(url: URL, shouldPlay: Bool) {
        let effectivePlay = shouldPlay && !LyricsMotion.isReduced
        if currentURL != url {
            loadVideo(url: url, playImmediately: effectivePlay)
        } else if isPlayingDesired != effectivePlay {
            isPlayingDesired = effectivePlay
            applyPlaybackState()
        }
    }

    func teardown() {
        readyObserver?.invalidate()
        readyObserver = nil
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
            self.endObserver = nil
        }
        looper?.disableLooping()
        looper = nil
        queuePlayer?.pause()
        queuePlayer?.removeAllItems()
        queuePlayer = nil
        hlsPlayer?.pause()
        hlsPlayer = nil
        playerLayer.player = nil
        currentURL = nil
        isPlayingDesired = false
        isReadyVisible = false
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        playerLayer.opacity = 0.0
        CATransaction.commit()
    }

    private func loadVideo(url: URL, playImmediately: Bool) {
        teardown()
        currentURL = url
        isPlayingDesired = playImmediately

        let asset = AVURLAsset(url: url)
        let item = AVPlayerItem(asset: asset)
        item.preferredForwardBufferDuration = 8.0
        item.preferredMaximumResolution = CGSize(width: 1080, height: 1080)

        if url.pathExtension.lowercased() == "mp4" {
            let qp = AVQueuePlayer()
            qp.isMuted = true
            qp.volume = 0
            qp.allowsExternalPlayback = false
            qp.preventsDisplaySleepDuringVideoPlayback = false
            qp.automaticallyWaitsToMinimizeStalling = false
            let playerLooper = AVPlayerLooper(player: qp, templateItem: item)
            queuePlayer = qp
            looper = playerLooper
            playerLayer.player = qp
        } else {
            let p = AVPlayer(playerItem: item)
            p.isMuted = true
            p.volume = 0
            p.allowsExternalPlayback = false
            p.preventsDisplaySleepDuringVideoPlayback = false
            p.actionAtItemEnd = .none
            endObserver = NotificationCenter.default.addObserver(
                forName: .AVPlayerItemDidPlayToEndTime,
                object: item,
                queue: .main
            ) { [weak p] _ in
                p?.seek(to: .zero)
                p?.play()
            }
            hlsPlayer = p
            playerLayer.player = p
        }

        readyObserver = playerLayer.observe(\.isReadyForDisplay, options: [.initial, .new]) { [weak self] layer, _ in
            let ready = layer.isReadyForDisplay
            DispatchQueue.main.async { [weak self] in
                guard let self, self.currentURL == url else { return }
                if ready && !self.isReadyVisible {
                    self.isReadyVisible = true
                    CATransaction.begin()
                    CATransaction.setAnimationDuration(LyricsMotion.isReduced ? 0.0 : 0.35)
                    self.playerLayer.opacity = 1.0
                    CATransaction.commit()
                }
            }
        }

        applyPlaybackState()
    }

    private func applyPlaybackState() {
        if isPlayingDesired {
            queuePlayer?.play()
            hlsPlayer?.play()
        } else {
            queuePlayer?.pause()
            hlsPlayer?.pause()
        }
    }
}

// MARK: - Progressive-Fade Album Artwork (Static + Animated Cover, 100% Opaque Edges)

/// Renders album artwork with a smooth progressive cross-fade on track changes (never a flip
/// transition), seamless hardware-decoded Apple Music animated album cover overlay when available,
/// subtle play/pause scale response, and optional animated bottom melt into the blurred backdrop.
struct ProgressiveFadeArtworkView: View {
    let image: NSImage?
    let videoURL: URL?
    let revision: Int
    let isPlaying: Bool
    let isActive: Bool
    let cornerRadius: CGFloat
    let isHero: Bool
    let heroBottomFade: Double

    @State private var displayedImage: NSImage?
    @State private var outgoingImage: NSImage?
    @State private var incomingOpacity: Double = 1.0
    @State private var clearOutgoingTask: DispatchWorkItem?

    init(
        image: NSImage?,
        videoURL: URL? = nil,
        revision: Int,
        isPlaying: Bool,
        isActive: Bool,
        cornerRadius: CGFloat,
        isHero: Bool,
        heroBottomFade: Double = 0
    ) {
        self.image = image
        self.videoURL = videoURL
        self.revision = revision
        self.isPlaying = isPlaying
        self.isActive = isActive
        self.cornerRadius = cornerRadius
        self.isHero = isHero
        self.heroBottomFade = heroBottomFade
    }

    var body: some View {
        ZStack {
            if let outgoing = outgoingImage {
                artworkLayer(outgoing)
            }

            if let current = displayedImage {
                artworkLayer(current)
                    .opacity(incomingOpacity)
            } else if outgoingImage == nil {
                placeholderArtwork
            }

            if let videoURL, !LyricsMotion.isReduced {
                AnimatedArtworkVideoView(
                    url: videoURL,
                    shouldPlay: isPlaying && isActive
                )
                .allowsHitTesting(false)
            }
        }
        .scaleEffect(
            LyricsMotion.isReduced
                ? 1.0
                : (isHero ? (isPlaying && isActive ? 1.015 : 1.0) : (isPlaying && isActive ? 1.0 : 0.95))
        )
        .animation(MiniPlayerMotion.smooth, value: isPlaying)
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        .mask {
            // Smoothly interpolates between a full opaque rectangle (thumbnail) and a bottom-melted
            // full-bleed hero mask so the single artwork view morphs cleanly without snapping or distortion.
            LinearGradient(
                stops: [
                    .init(color: .white, location: 0.0),
                    .init(color: .white, location: 0.72),
                    .init(color: .white.opacity(1.0 - heroBottomFade * 0.52), location: 0.88),
                    .init(color: .white.opacity(1.0 - heroBottomFade), location: 1.0),
                ],
                startPoint: .top,
                endPoint: .bottom
            )
        }
        .onAppear {
            displayedImage = image
            incomingOpacity = 1.0
        }
        .onChange(of: revision) { _, _ in
            transition(to: image)
        }
        .onChange(of: image != nil) { _, _ in
            if displayedImage !== image {
                transition(to: image)
            }
        }
    }

    @ViewBuilder
    private func artworkLayer(_ nsImage: NSImage) -> some View {
        Image(nsImage: nsImage)
            .resizable()
            .interpolation(.high)
            .aspectRatio(contentMode: .fill)
            .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity)
            .clipped()
    }

    private var placeholderArtwork: some View {
        ZStack {
            LinearGradient(
                colors: [
                    Color(red: 0.24, green: 0.20, blue: 0.30),
                    Color(red: 0.12, green: 0.11, blue: 0.16),
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            Image(systemName: "music.note")
                .font(.system(size: isHero ? 44 : 20, weight: .semibold))
                .foregroundStyle(Color.white.opacity(0.38))
        }
    }

    private func transition(to nextImage: NSImage?) {
        clearOutgoingTask?.cancel()
        if LyricsMotion.isReduced {
            outgoingImage = nil
            displayedImage = nextImage
            incomingOpacity = 1.0
            return
        }
        outgoingImage = displayedImage
        displayedImage = nextImage
        incomingOpacity = 0.0
        withAnimation(.easeOut(duration: 0.28)) {
            incomingOpacity = 1.0
        }
        let work = DispatchWorkItem { [nextImage] in
            if displayedImage === nextImage {
                outgoingImage = nil
            }
        }
        clearOutgoingTask = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.32, execute: work)
    }
}

// MARK: - Explicit "E" Badge

struct ExplicitBadgeView: View {
    let usePlusLighter: Bool
    var usesDarkSurface: Bool = false
    var useGreyOnLightBackdrop: Bool = false
    var scale: CGFloat = 1.0
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let effectivePlusLighter = usePlusLighter && !useGreyOnLightBackdrop
        let onDark = effectivePlusLighter || usesDarkSurface || colorScheme == .dark
        let fg: Color = useGreyOnLightBackdrop
            ? Color(red: 0.28, green: 0.28, blue: 0.31).opacity(0.76)
            : (effectivePlusLighter
                ? Color.white.opacity(0.84)
                : (onDark ? Color.white.opacity(0.92) : Color.black.opacity(0.76)))

        Image(systemName: "e.square.fill")
            .font(.system(size: 12.0 * scale, weight: .semibold))
            .foregroundStyle(fg)
            .blendMode(effectivePlusLighter ? .plusLighter : .normal)
            .accessibilityLabel("Explicit")
    }
}

// MARK: - Isolated Low-CPU Solid-Color Progress Bar & Timestamps

/// Isolated leaf progress bar & tabular timestamps (`1:00` / `-2:00`) using a calm 4 Hz timeline
/// ONLY while playing and visible. Renders a clean SOLID single color (never a gradient), and
/// automatically switches to a crisp non-opaque grey when the backdrop exceeds RGB (230, 230, 230).
struct MiniPlayerProgressBar: View {
    let song: LyricsPlaybackModel
    let isActive: Bool
    let solidFillColor: Color?
    let usePlusLighter: Bool
    var usesDarkSurface: Bool = false
    var useGreyOnLightBackdrop: Bool = false
    var isThinTrack: Bool = false
    var scale: CGFloat = 1.0
    let onSeek: (Double) -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var isScrubbing = false
    @State private var scrubFraction: Double = 0
    @State private var isHovered = false

    private var effectivePlusLighter: Bool {
        usePlusLighter && !useGreyOnLightBackdrop
    }

    var body: some View {
        let _ = song.seekRevision
        let _ = song.isPlaying
        let _ = song.length

        TimelineView(.periodic(from: .now, by: (song.isPlaying && isActive && !isScrubbing) ? 0.25 : 3600)) { timeline in
            let duration = max(0, song.length)
            let livePos = song.position(at: timeline.date)
            let displayPos = isScrubbing ? (scrubFraction * duration) : livePos
            let fraction: Double = duration > 0.1
                ? min(1.0, max(0.0, displayPos / duration))
                : 0.0
            let remaining = max(0, duration - displayPos)

            HStack(spacing: 8 * scale) {
                Text(Self.formatTime(displayPos))
                    .font(.system(size: 10.5 * scale, weight: .medium).monospacedDigit())
                    .foregroundStyle(labelColor)
                    .blendMode(effectivePlusLighter ? .plusLighter : .normal)
                    .frame(minWidth: 28 * scale, alignment: .leading)

                GeometryReader { geo in
                    let trackW = max(1, geo.size.width)
                    let baseH: CGFloat = isThinTrack ? 5.5 : 7.5
                    let activeH: CGFloat = isThinTrack ? 7.0 : 9.0
                    let trackH: CGFloat = ((isHovered || isScrubbing) && song.canSeek ? activeH : baseH) * scale

                    ZStack(alignment: .leading) {
                        Capsule(style: .continuous)
                            .fill(trackBackgroundColor)
                            .blendMode(effectivePlusLighter ? .plusLighter : .normal)
                            .frame(height: trackH)

                        Capsule(style: .continuous)
                            .fill(fillColor)
                            .frame(width: max(trackH, trackW * CGFloat(fraction)), height: trackH)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .contentShape(Rectangle())
                    .gesture(
                        DragGesture(minimumDistance: 0)
                            .onChanged { value in
                                guard song.canSeek, duration > 0.1 else { return }
                                isScrubbing = true
                                scrubFraction = min(1.0, max(0.0, Double(value.location.x / trackW)))
                            }
                            .onEnded { value in
                                guard song.canSeek, duration > 0.1 else {
                                    isScrubbing = false
                                    return
                                }
                                let finalFrac = min(1.0, max(0.0, Double(value.location.x / trackW)))
                                isScrubbing = false
                                onSeek(finalFrac * duration)
                            }
                    )
                    .animation(.easeOut(duration: 0.14), value: isHovered || isScrubbing)
                    .animation(.easeOut(duration: 0.16), value: isThinTrack)
                }
                .frame(height: 18 * scale)
                .onHover { isHovered = $0 }

                Text("-\(Self.formatTime(remaining))")
                    .font(.system(size: 10.5 * scale, weight: .medium).monospacedDigit())
                    .foregroundStyle(labelColor)
                    .blendMode(effectivePlusLighter ? .plusLighter : .normal)
                    .frame(minWidth: 34 * scale, alignment: .trailing)
            }
            .frame(height: 18 * scale)
        }
    }

    private var onDarkSurface: Bool {
        usePlusLighter || usesDarkSurface || colorScheme == .dark
    }

    private var labelColor: Color {
        if useGreyOnLightBackdrop {
            return Color(red: 0.28, green: 0.28, blue: 0.31).opacity(0.72)
        }
        if effectivePlusLighter {
            return Color.white.opacity(0.62)
        }
        return (onDarkSurface ? Color.white : Color.black).opacity(0.54)
    }

    private var trackBackgroundColor: Color {
        if useGreyOnLightBackdrop {
            return Color(red: 0.36, green: 0.36, blue: 0.39).opacity(0.24)
        }
        if effectivePlusLighter {
            return Color.white.opacity(0.24)
        }
        return (onDarkSurface ? Color.white : Color.black).opacity(0.24)
    }

    private var fillColor: Color {
        if useGreyOnLightBackdrop {
            return Color(red: 0.36, green: 0.36, blue: 0.39).opacity(0.68)
        }
        if let solidFillColor {
            return solidFillColor
        }
        return Color.white.opacity(effectivePlusLighter ? 0.96 : 0.90)
    }

    static func formatTime(_ seconds: Double) -> String {
        guard seconds.isFinite && seconds >= 0 else { return "0:00" }
        let total = Int(seconds.rounded(.towardZero))
        let mins = total / 60
        let secs = total % 60
        return String(format: "%d:%02d", mins, secs)
    }
}

// MARK: - Bold Frameless Transport Buttons + Platform-Native Like / Up Next Switcher

struct MiniPlayerGlyphButton: View {
    let systemImage: String
    let fontSize: CGFloat
    let weight: Font.Weight
    let hitSize: CGFloat
    let foreground: Color
    let usePlusLighter: Bool
    var highlightUsesPlusLighter: Bool = false
    var usesDarkSurface: Bool = false
    var useGreyOnLightBackdrop: Bool = false
    let isDisabled: Bool
    let helpText: String
    let action: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var isPressed = false

    private var effectivePlusLighter: Bool {
        usePlusLighter && !useGreyOnLightBackdrop
    }

    private var effectiveHighlightPlusLighter: Bool {
        highlightUsesPlusLighter && !useGreyOnLightBackdrop
    }

    private var highlightBase: Color {
        if useGreyOnLightBackdrop {
            return Color(red: 0.28, green: 0.28, blue: 0.31)
        }
        return (effectiveHighlightPlusLighter || usesDarkSurface || colorScheme == .dark) ? .white : .black
    }

    var body: some View {
        let activePress = isPressed && !isDisabled
        let pressOpacity: Double = useGreyOnLightBackdrop
            ? 0.18
            : (effectiveHighlightPlusLighter ? 0.24 : 0.16)
        ZStack {
            Circle()
                .fill(highlightBase.opacity(activePress ? pressOpacity : 0.0))
                .blendMode(effectiveHighlightPlusLighter ? .plusLighter : .normal)
                .frame(width: hitSize, height: hitSize)
                .scaleEffect(activePress ? 1.0 : 0.78)

            Image(systemName: systemImage)
                .font(.system(size: fontSize, weight: weight))
                .foregroundStyle(isDisabled ? foreground.opacity(0.32) : foreground)
                .blendMode(effectivePlusLighter ? .plusLighter : .normal)
                .contentTransition(.symbolEffect(.replace, options: .speed(2.0)))
        }
        .frame(width: hitSize, height: hitSize)
        .scaleEffect(activePress ? 0.86 : 1.0)
        .animation(.spring(response: 0.22, dampingFraction: 0.72), value: activePress)
        .overlay {
            MiniPlayerClickCatcher(
                helpText: helpText,
                isEnabled: !isDisabled,
                onHoverChanged: { _ in },
                onPressChanged: { isPressed = $0 },
                onClick: action
            )
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(helpText)
        .accessibilityAddTraits(.isButton)
    }
}

/// Universal customizable side-slot button supporting any primary `MiniPlayerSideAction` plus
/// an optional `Option (⌥)` alternate action (automatically displaying the two page dots `• •`
/// underneath whenever an alternate action is assigned).
struct MiniPlayerSideSlotButton: View {
    let primaryAction: MiniPlayerSideAction
    let alternateAction: MiniPlayerSideAction
    let isOptionHeld: Bool
    let song: LyricsPlaybackModel
    let hasAvailableLyrics: Bool
    let isLyricsActive: Bool
    let isUpNextActive: Bool
    let isPopOutOpen: Bool
    let usePlusLighter: Bool
    var usesDarkSurface: Bool = false
    var useGreyOnLightBackdrop: Bool = false
    var horizontalAlignment: HorizontalAlignment = .center
    let scale: CGFloat
    let onTrigger: (MiniPlayerSideAction) -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var isPressed = false

    private var hasAlternate: Bool {
        alternateAction != .none && alternateAction != primaryAction
    }

    /// Shows the alternate action when holding Option, or keeps it pinned if its panel (e.g. Up Next
    /// or Lyrics) is currently open so clicking again exits cleanly without holding Option.
    private var showingAlternate: Bool {
        guard hasAlternate else { return false }
        if isOptionHeld { return true }
        if alternateAction == .upNext && isUpNextActive { return true }
        if alternateAction == .lyrics && isLyricsActive { return true }
        return false
    }

    private var activeAction: MiniPlayerSideAction {
        showingAlternate ? alternateAction : primaryAction
    }

    private var isActiveHighlight: Bool {
        switch activeAction {
        case .favorite: return song.isLiked
        case .upNext: return isUpNextActive
        case .lyrics: return isLyricsActive
        case .shuffle: return song.isShuffling
        case .repeatMode: return song.repeatMode != .off
        case .popOutLyrics: return isPopOutOpen
        case .seekBackward, .seekForward, .openPlayer, .none: return false
        }
    }

    private var isDisabled: Bool {
        switch activeAction {
        case .none: return true
        case .favorite: return !song.hasTrack || !song.canLike
        case .upNext: return !song.hasTrack
        case .lyrics: return !isLyricsActive && !hasAvailableLyrics
        case .shuffle, .repeatMode: return !song.hasTrack || song.sourceApp == nil
        case .popOutLyrics: return false
        case .seekBackward, .seekForward: return !song.hasTrack || !song.canSeek
        case .openPlayer: return song.sourceApp == nil
        }
    }

    private var symbolName: String {
        switch activeAction {
        case .favorite:
            switch song.sourceApp {
            case .music: return song.isLiked ? "star.fill" : "star"
            case .spotify: return song.isLiked ? "heart.fill" : "heart"
            case .kaset, .kasetPlus, .none: return song.isLiked ? "hand.thumbsup.fill" : "hand.thumbsup"
            }
        case .upNext: return "list.bullet"
        case .lyrics: return isLyricsActive ? "quote.bubble.fill" : "quote.bubble"
        case .shuffle: return song.isShuffling ? "shuffle.circle.fill" : "shuffle"
        case .repeatMode:
            switch song.repeatMode {
            case .off: return "repeat"
            case .all: return "repeat.circle.fill"
            case .one: return "repeat.1.circle.fill"
            }
        case .popOutLyrics: return isPopOutOpen ? "macwindow" : "arrow.up.right.square"
        case .seekBackward: return "gobackward.15"
        case .seekForward: return "goforward.15"
        case .openPlayer: return "arrow.up.forward.app"
        case .none: return ""
        }
    }

    private var helpText: String {
        let base: String
        switch activeAction {
        case .favorite:
            base = song.isLiked ? "Remove favorite" : "Favorite"
        case .upNext:
            base = isUpNextActive ? "Back to artwork" : "Up Next"
        case .lyrics:
            base = isDisabled ? "No lyrics available" : (isLyricsActive ? "Hide lyrics" : "Show lyrics")
        case .shuffle:
            base = song.isShuffling ? "Turn off shuffle" : "Shuffle"
        case .repeatMode:
            switch song.repeatMode {
            case .off: base = "Repeat all"
            case .all: base = song.sourceApp == .spotify ? "Turn off repeat" : "Repeat one"
            case .one: base = "Turn off repeat"
            }
        case .popOutLyrics:
            base = isPopOutOpen ? "Close pop-out lyrics" : "Open pop-out lyrics"
        case .seekBackward:
            base = "Back 15 seconds"
        case .seekForward:
            base = "Forward 15 seconds"
        case .openPlayer:
            base = "Open \(song.sourceApp?.displayName ?? "music app")"
        case .none:
            base = ""
        }
        if hasAlternate && !showingAlternate {
            return "\(base) (hold ⌥ for \(alternateAction.displayName))"
        }
        return base
    }

    private var effectivePlusLighter: Bool {
        usePlusLighter && !useGreyOnLightBackdrop
    }

    private var onDarkSurface: Bool {
        effectivePlusLighter || usesDarkSurface || colorScheme == .dark
    }

    private var baseInk: Color {
        if useGreyOnLightBackdrop {
            return Color(red: 0.28, green: 0.28, blue: 0.31)
        }
        return onDarkSurface ? .white : .black
    }

    private var iconColor: Color {
        if useGreyOnLightBackdrop {
            return baseInk.opacity(isDisabled ? 0.24 : 0.72)
        }
        if isDisabled {
            return baseInk.opacity(effectivePlusLighter ? 0.16 : 0.18)
        }
        // Both activated and unactivated side buttons share the same calm translucent ink
        // matching the timer numbers; filled vs outlined symbols distinguish active state.
        return baseInk.opacity(effectivePlusLighter ? 0.64 : (onDarkSurface ? 0.62 : 0.54))
    }

    var body: some View {
        let layoutW: CGFloat = (horizontalAlignment == .center ? 36 : 22) * scale
        if primaryAction == .none && alternateAction == .none {
            Color.clear
                .frame(width: layoutW, height: 36 * scale)
        } else {
            let activePress = isPressed && !isDisabled
            let pressOpacity: Double = useGreyOnLightBackdrop
                ? 0.18
                : (effectivePlusLighter ? 0.24 : 0.16)
            let activeDotAlpha: Double = useGreyOnLightBackdrop ? 0.70 : 0.62
            let inactiveDotAlpha: Double = useGreyOnLightBackdrop ? 0.28 : 0.26
            ZStack {
                Circle()
                    .fill(baseInk.opacity(activePress ? pressOpacity : 0.0))
                    .blendMode(effectivePlusLighter ? .plusLighter : .normal)
                    .frame(width: 36 * scale, height: 36 * scale)
                    .scaleEffect(activePress ? 1.0 : 0.78)

                VStack(spacing: hasAlternate ? 3.0 * scale : 0) {
                    Image(systemName: symbolName)
                        .font(.system(size: 19.5 * scale, weight: .semibold))
                        .foregroundStyle(iconColor)
                        .blendMode(effectivePlusLighter ? .plusLighter : .normal)
                        .contentTransition(.symbolEffect(.replace, options: .speed(2.0)))
                        .frame(height: 22 * scale)

                    if hasAlternate {
                        HStack(spacing: 3.2 * scale) {
                            Circle()
                                .fill(baseInk.opacity(showingAlternate ? inactiveDotAlpha : activeDotAlpha))
                                .frame(width: 3.3 * scale, height: 3.3 * scale)
                            Circle()
                                .fill(baseInk.opacity(showingAlternate ? activeDotAlpha : inactiveDotAlpha))
                                .frame(width: 3.3 * scale, height: 3.3 * scale)
                        }
                        .blendMode(effectivePlusLighter ? .plusLighter : .normal)
                    }
                }
            }
            .frame(width: layoutW, height: 36 * scale, alignment: .center)
            .scaleEffect(activePress ? 0.86 : 1.0)
            .animation(.spring(response: 0.22, dampingFraction: 0.72), value: activePress)
            .animation(.easeOut(duration: 0.07), value: showingAlternate)
            .overlay {
                MiniPlayerClickCatcher(
                    helpText: helpText,
                    isEnabled: !isDisabled,
                    onHoverChanged: { _ in },
                    onPressChanged: { isPressed = $0 },
                    onClick: { onTrigger(activeAction) }
                )
                .frame(width: 36 * scale, height: 36 * scale)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(helpText)
            .accessibilityAddTraits(.isButton)
        }
    }
}

// MARK: - Animated Apple Music AutoMix Icon (Pure-GPU CoreAnimation, 0% CPU)

/// Authentic Apple Music AutoMix icon (two interlocking rings with a live mathematical Venn
/// intersection lens that smoothly glides, breathes, and crossfades between tracks on the GPU
/// at 120 fps with 0% CPU, pausing cleanly whenever inactive or paused).
struct AutoMixIconView: NSViewRepresentable {
    let isPlaying: Bool
    let isActive: Bool
    let leadingColor: Color
    let trailingColor: Color
    var scale: CGFloat = 1.0

    func makeNSView(context: Context) -> AutoMixIconNSView {
        let view = AutoMixIconNSView(frame: .zero)
        view.configure(
            shouldAnimate: isPlaying && isActive && !LyricsMotion.isReduced,
            leading: NSColor(leadingColor),
            trailing: NSColor(trailingColor),
            scale: scale
        )
        return view
    }

    func updateNSView(_ nsView: AutoMixIconNSView, context: Context) {
        nsView.configure(
            shouldAnimate: isPlaying && isActive && !LyricsMotion.isReduced,
            leading: NSColor(leadingColor),
            trailing: NSColor(trailingColor),
            scale: scale
        )
    }

    static func dismantleNSView(_ nsView: AutoMixIconNSView, coordinator: ()) {
        nsView.stopAnimations()
    }
}

final class AutoMixIconNSView: NSView {
    private let swayContainer = CALayer()
    private let lensOuterMaskHolder = CALayer()
    private let lensInnerGradient = CAGradientLayer()
    private let lensLeftMask = CAShapeLayer()
    private let lensRightMask = CAShapeLayer()

    private let ringsGradient = CAGradientLayer()
    private let ringsMaskContainer = CALayer()
    private let leftRing = CAShapeLayer()
    private let rightRing = CAShapeLayer()

    private var shouldAnimate = false
    private var currentScale: CGFloat = 1.0
    private var currentLeadingCG: CGColor?
    private var currentTrailingCG: CGColor?
    private var isAnimating = false
    private var lastLaidOutSize: CGSize = .zero

    override var mouseDownCanMoveWindow: Bool { false }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layerContentsRedrawPolicy = .never
        setupLayers()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private func setupLayers() {
        guard let root = layer else { return }
        root.masksToBounds = false

        swayContainer.anchorPoint = CGPoint(x: 0.5, y: 0.5)
        swayContainer.masksToBounds = false
        root.addSublayer(swayContainer)

        // Exact live mathematical Venn intersection (`leftCircle ∩ rightCircle`) via nested GPU masks:
        // `lensOuterMaskHolder` is masked by `lensRightMask`, and contains `lensInnerGradient` masked by `lensLeftMask`.
        lensInnerGradient.startPoint = CGPoint(x: 0.0, y: 0.5)
        lensInnerGradient.endPoint = CGPoint(x: 1.0, y: 0.5)
        lensInnerGradient.opacity = 0.48
        lensLeftMask.fillColor = CGColor(gray: 1, alpha: 1)
        lensLeftMask.anchorPoint = CGPoint(x: 0.5, y: 0.5)
        lensInnerGradient.mask = lensLeftMask

        lensRightMask.fillColor = CGColor(gray: 1, alpha: 1)
        lensRightMask.anchorPoint = CGPoint(x: 0.5, y: 0.5)
        lensOuterMaskHolder.mask = lensRightMask
        lensOuterMaskHolder.addSublayer(lensInnerGradient)
        swayContainer.addSublayer(lensOuterMaskHolder)

        // Interlocking stroked rings driven by a shared gradient masked by `leftRing` + `rightRing`.
        ringsGradient.startPoint = CGPoint(x: 0.0, y: 0.5)
        ringsGradient.endPoint = CGPoint(x: 1.0, y: 0.5)

        for ring in [leftRing, rightRing] {
            ring.fillColor = nil
            ring.strokeColor = CGColor(gray: 1, alpha: 1)
            ring.anchorPoint = CGPoint(x: 0.5, y: 0.5)
            ring.lineCap = .round
            ringsMaskContainer.addSublayer(ring)
        }
        ringsGradient.mask = ringsMaskContainer
        swayContainer.addSublayer(ringsGradient)
    }

    override var intrinsicContentSize: NSSize {
        let diameter = 11.4 * currentScale
        let maxOffset = 4.0 * currentScale
        return NSSize(width: diameter + maxOffset * 2 + 2, height: diameter + 4)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            stopAnimations()
        } else {
            layoutGeometry()
            syncAnimations()
        }
    }

    override func layout() {
        super.layout()
        let sizeChanged = abs(bounds.width - lastLaidOutSize.width) > 0.25
            || abs(bounds.height - lastLaidOutSize.height) > 0.25
        guard sizeChanged else { return }
        lastLaidOutSize = bounds.size
        layoutGeometry()
        if shouldAnimate && window != nil {
            syncAnimations(forceRestart: true)
        }
    }

    func configure(shouldAnimate: Bool, leading: NSColor, trailing: NSColor, scale: CGFloat) {
        let scaleChanged = abs(currentScale - scale) > 0.005
        currentScale = scale
        if scaleChanged {
            invalidateIntrinsicContentSize()
            layoutGeometry()
        }

        let lCG = leading.usingColorSpace(.sRGB)?.cgColor ?? leading.cgColor
        let tCG = trailing.usingColorSpace(.sRGB)?.cgColor ?? trailing.cgColor
        if currentLeadingCG != lCG || currentTrailingCG != tCG {
            currentLeadingCG = lCG
            currentTrailingCG = tCG
            CATransaction.begin()
            CATransaction.setAnimationDuration(0.24)
            ringsGradient.colors = [lCG, tCG]
            lensInnerGradient.colors = [lCG, tCG]
            CATransaction.commit()
        }

        if self.shouldAnimate != shouldAnimate || scaleChanged {
            self.shouldAnimate = shouldAnimate
            syncAnimations(forceRestart: scaleChanged)
        }
    }

    private func layoutGeometry() {
        let w = bounds.width
        let h = bounds.height
        guard w > 1, h > 1 else { return }

        let diameter = 11.4 * currentScale
        let strokeW = 1.65 * currentScale
        let restOffset = 3.1 * currentScale
        let midX = w * 0.5
        let midY = h * 0.5

        let strokeInset = strokeW * 0.5
        let ringRect = CGRect(x: strokeInset, y: strokeInset, width: diameter - strokeW, height: diameter - strokeW)
        let ringPath = CGPath(ellipseIn: ringRect, transform: nil)
        let fillPath = CGPath(ellipseIn: CGRect(x: 0, y: 0, width: diameter, height: diameter), transform: nil)
        let circleBounds = CGRect(x: 0, y: 0, width: diameter, height: diameter)

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        swayContainer.bounds = bounds
        swayContainer.position = CGPoint(x: midX, y: midY)

        lensOuterMaskHolder.frame = bounds
        lensInnerGradient.frame = bounds
        ringsGradient.frame = bounds
        ringsMaskContainer.frame = bounds

        for fillMask in [lensLeftMask, lensRightMask] {
            fillMask.path = fillPath
            fillMask.bounds = circleBounds
        }
        lensLeftMask.position = CGPoint(x: midX - restOffset, y: midY)
        lensRightMask.position = CGPoint(x: midX + restOffset, y: midY)

        for ring in [leftRing, rightRing] {
            ring.path = ringPath
            ring.lineWidth = strokeW
            ring.bounds = circleBounds
        }
        leftRing.position = CGPoint(x: midX - restOffset, y: midY)
        rightRing.position = CGPoint(x: midX + restOffset, y: midY)
        CATransaction.commit()
    }

    private func syncAnimations(forceRestart: Bool = false) {
        guard shouldAnimate, window != nil, bounds.width > 1 else {
            stopAnimations()
            return
        }
        if isAnimating && !forceRestart { return }
        stopAnimations()
        isAnimating = true

        let midX = bounds.width * 0.5
        let farOffset = 3.85 * currentScale
        let nearOffset = 1.95 * currentScale
        let halfCycle: CFTimeInterval = 1.55
        let ease = CAMediaTimingFunction(name: .easeInEaseOut)
        let now = CACurrentMediaTime()

        // 1. Symmetrical glide toward & away from center (two tracks smoothly blending together)
        func makeGlide(from: CGFloat, to: CGFloat, layer: CALayer) -> CABasicAnimation {
            let anim = CABasicAnimation(keyPath: "position.x")
            anim.fromValue = from
            anim.toValue = to
            anim.duration = halfCycle
            anim.autoreverses = true
            anim.repeatCount = .infinity
            anim.timingFunction = ease
            anim.beginTime = layer.convertTime(now, from: nil)
            return anim
        }

        leftRing.add(makeGlide(from: midX - farOffset, to: midX - nearOffset, layer: leftRing), forKey: "amGlide")
        lensLeftMask.add(makeGlide(from: midX - farOffset, to: midX - nearOffset, layer: lensLeftMask), forKey: "amGlide")
        rightRing.add(makeGlide(from: midX + farOffset, to: midX + nearOffset, layer: rightRing), forKey: "amGlide")
        lensRightMask.add(makeGlide(from: midX + farOffset, to: midX + nearOffset, layer: lensRightMask), forKey: "amGlide")

        // 2. Gentle opposing Deck A / Deck B crossfade opacity breath
        let leftOp = CABasicAnimation(keyPath: "opacity")
        leftOp.fromValue = Float(0.66)
        leftOp.toValue = Float(1.0)
        leftOp.duration = halfCycle
        leftOp.autoreverses = true
        leftOp.repeatCount = .infinity
        leftOp.timingFunction = ease
        leftOp.beginTime = leftRing.convertTime(now, from: nil)
        leftRing.add(leftOp, forKey: "amCrossfade")

        let rightOp = CABasicAnimation(keyPath: "opacity")
        rightOp.fromValue = Float(1.0)
        rightOp.toValue = Float(0.66)
        rightOp.duration = halfCycle
        rightOp.autoreverses = true
        rightOp.repeatCount = .infinity
        rightOp.timingFunction = ease
        rightOp.beginTime = rightRing.convertTime(now, from: nil)
        rightRing.add(rightOp, forKey: "amCrossfade")

        // 3. Luminous overlap lens blooms brighter right as the two rings merge deepest
        let lensOp = CABasicAnimation(keyPath: "opacity")
        lensOp.fromValue = Float(0.28)
        lensOp.toValue = Float(0.68)
        lensOp.duration = halfCycle
        lensOp.autoreverses = true
        lensOp.repeatCount = .infinity
        lensOp.timingFunction = ease
        lensOp.beginTime = lensInnerGradient.convertTime(now, from: nil)
        lensInnerGradient.add(lensOp, forKey: "amLensPulse")

        // 4. Subtle fluid harmonic sway so the pair feels alive like Apple Music's AutoMix indicator
        let sway = CABasicAnimation(keyPath: "transform.rotation.z")
        sway.fromValue = -0.09
        sway.toValue = 0.09
        sway.duration = halfCycle * 2.0
        sway.autoreverses = true
        sway.repeatCount = .infinity
        sway.timingFunction = ease
        sway.beginTime = swayContainer.convertTime(now, from: nil)
        swayContainer.add(sway, forKey: "amSway")
    }

    func stopAnimations() {
        isAnimating = false
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        swayContainer.removeAllAnimations()
        swayContainer.transform = CATransform3DIdentity
        leftRing.removeAllAnimations()
        leftRing.opacity = 1.0
        rightRing.removeAllAnimations()
        rightRing.opacity = 1.0
        lensLeftMask.removeAllAnimations()
        lensRightMask.removeAllAnimations()
        lensInnerGradient.removeAllAnimations()
        lensInnerGradient.opacity = 0.45
        CATransaction.commit()
        layoutGeometry()
    }
}

/// Smoothly morphs between the 6-bar Live Audio Waveform and the animated Apple Music AutoMix
/// icon with synchronized spring blur, scale, and opacity (never popping or leaving a blank frame,
/// while releasing the CoreAudio spectrum tap immediately when AutoMix engages for 0% idle CPU).
struct MiniPlayerActivityIndicatorView: View {
    let isAutoMixing: Bool
    let isPlaying: Bool
    let isActive: Bool
    let leadingColor: Color
    let trailingColor: Color
    let width: CGFloat
    let height: CGFloat
    let scale: CGFloat
    var alignment: Alignment = .trailing

    var body: some View {
        let reduced = LyricsMotion.isReduced
        let morphAnim: Animation = reduced
            ? .easeOut(duration: 0.18)
            : .spring(response: 0.44, dampingFraction: 0.86)

        ZStack(alignment: alignment) {
            LiveWaveformView(
                isPlaying: isPlaying,
                isActive: isActive && !isAutoMixing,
                leadingColor: leadingColor,
                trailingColor: trailingColor,
                barCount: 6,
                barWidth: 2.0 * scale,
                barSpacing: 1.65 * scale,
                maxHeight: 14.5 * scale
            )
            .frame(width: width, height: height)
            .opacity(isAutoMixing ? 0.0 : 1.0)
            .scaleEffect(reduced ? 1.0 : (isAutoMixing ? 0.72 : 1.0))
            .blur(radius: reduced ? 0.0 : (isAutoMixing ? 4.5 : 0.0))

            AutoMixIconView(
                isPlaying: isPlaying,
                isActive: isActive && isAutoMixing,
                leadingColor: leadingColor,
                trailingColor: trailingColor,
                scale: scale
            )
            .frame(width: width, height: height)
            .opacity(isAutoMixing ? 1.0 : 0.0)
            .scaleEffect(reduced ? 1.0 : (isAutoMixing ? 1.0 : 0.72))
            .blur(radius: reduced ? 0.0 : (isAutoMixing ? 0.0 : 4.5))
        }
        .frame(width: width, height: height, alignment: alignment)
        .animation(morphAnim, value: isAutoMixing)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(isAutoMixing ? "AutoMix active" : "Audio visualizer")
    }
}

// MARK: - Live Waveform Color Atmospheric Backdrop (Tunable Saturation & Darkness)

/// Lush multi-stop ambient background built directly from the track's live waveform palette
/// (`artworkAccentColor` & `artworkSecondaryColor`), with live Settings sliders for saturation
/// (`0...180%`) and darkness (`0...90%`).
struct WaveformColorBackdropView: View {
    let primaryColor: Color
    let secondaryColor: Color
    let saturation: Double
    let darkness: Double

    static func adjustedRGB(color: Color, saturation satMult: Double, darkness: Double) -> (r: Double, g: Double, b: Double) {
        let ns = NSColor(color).usingColorSpace(.sRGB) ?? NSColor(srgbRed: 0.5, green: 0.4, blue: 0.6, alpha: 1.0)
        var h: CGFloat = 0, s: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        ns.getHue(&h, saturation: &s, brightness: &b, alpha: &a)
        let newS = min(1.0, max(0.0, Double(s) * satMult))
        let darkFactor = max(0.06, 1.0 - max(0.0, min(0.92, darkness)) * 0.92)
        let newB = min(1.0, max(0.04, Double(b) * darkFactor))
        let out = NSColor(hue: h, saturation: CGFloat(newS), brightness: CGFloat(newB), alpha: 1.0)
            .usingColorSpace(.sRGB) ?? ns
        return (Double(out.redComponent), Double(out.greenComponent), Double(out.blueComponent))
    }

    static func adjustedColor(_ color: Color, saturation satMult: Double, darkness: Double, brightnessOffset: Double = 0) -> Color {
        let rgb = adjustedRGB(color: color, saturation: satMult, darkness: max(0.0, min(0.95, darkness - brightnessOffset)))
        return Color(red: rgb.r, green: rgb.g, blue: rgb.b)
    }

    /// True strictly when the average rendered bottom backdrop exceeds sRGB (230, 230, 230) on all 3 channels.
    static func isBottomAboveRGB230(primary: Color, secondary: Color, saturation: Double, darkness: Double) -> Bool {
        let p = adjustedRGB(color: primary, saturation: saturation, darkness: darkness)
        let s = adjustedRGB(color: secondary, saturation: saturation, darkness: min(0.95, darkness + 0.08))
        let avgR = (p.r * 0.6 + s.r * 0.4) * 255.0
        let avgG = (p.g * 0.6 + s.g * 0.4) * 255.0
        let avgB = (p.b * 0.6 + s.b * 0.4) * 255.0
        return avgR > 230.0 && avgG > 230.0 && avgB > 230.0
    }

    var body: some View {
        let topPrimary = Self.adjustedColor(primaryColor, saturation: saturation, darkness: darkness)
        let botSecondary = Self.adjustedColor(secondaryColor, saturation: saturation, darkness: min(0.94, darkness + 0.08))
        let deepBase = Self.adjustedColor(primaryColor, saturation: saturation * 0.92, darkness: min(0.96, darkness + 0.16))

        ZStack {
            LinearGradient(
                colors: [topPrimary, botSecondary, deepBase],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )

            RadialGradient(
                colors: [topPrimary.opacity(0.75), .clear],
                center: UnitPoint(x: 0.18, y: 0.22),
                startRadius: 10,
                endRadius: 260
            )

            RadialGradient(
                colors: [botSecondary.opacity(0.68), .clear],
                center: UnitPoint(x: 0.84, y: 0.82),
                startRadius: 10,
                endRadius: 250
            )
        }
        .animation(.easeInOut(duration: 0.45), value: topPrimary)
        .animation(.easeInOut(duration: 0.45), value: botSecondary)
    }
}

// MARK: - Subtle Top-Lit Apple Widget Glass Rim (Expanded View)

/// Whisper-clean overhead-lit Apple widget rim (matching Cupertino Weather & World Clock):
/// soft light from the top edge wrapping both top corners, fading quietly along the sides with
/// a gentler bottom bounce—zero artwork distortion, zero haze, 0% CPU, identical focused or unfocused.
struct AppleWidgetGlassRimOverlay: View {
    let cornerRadius: CGFloat
    let isLightBackdrop: Bool
    var intensity: Double = 0.45

    var body: some View {
        let strength = min(1.0, max(0.0, intensity))
        if strength > 0.001 {
            let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)

            ZStack {
                // 1. Subtle overhead glass lip catching soft light along the top curve and gentler bottom bounce
                shape
                    .strokeBorder(
                        LinearGradient(
                            stops: [
                                .init(color: Color.white.opacity((isLightBackdrop ? 0.34 : 0.16) * strength), location: 0.00),
                                .init(color: Color.white.opacity(0.0), location: 0.16),
                                .init(color: Color.white.opacity(0.0), location: 0.86),
                                .init(color: Color.white.opacity((isLightBackdrop ? 0.16 : 0.07) * strength), location: 1.00),
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        ),
                        lineWidth: 2.2
                    )
                    .blur(radius: 1.2)
                    .blendMode(isLightBackdrop ? .normal : .plusLighter)
                    .clipShape(shape)

                // 2. Clean 1pt top-down specular glass rim (light from directly above, quiet mid-sides, soft bottom bounce)
                shape
                    .strokeBorder(
                        LinearGradient(
                            stops: [
                                .init(color: Color.white.opacity((isLightBackdrop ? 0.68 : 0.38) * strength), location: 0.00),
                                .init(color: Color.white.opacity((isLightBackdrop ? 0.24 : 0.14) * strength), location: 0.14),
                                .init(color: Color.white.opacity((isLightBackdrop ? 0.08 : 0.05) * strength), location: 0.48),
                                .init(color: Color.white.opacity((isLightBackdrop ? 0.14 : 0.09) * strength), location: 0.86),
                                .init(color: Color.white.opacity((isLightBackdrop ? 0.38 : 0.22) * strength), location: 1.00),
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        ),
                        lineWidth: 1.0
                    )
                    .blendMode(isLightBackdrop ? .normal : .plusLighter)

                // 3. Delicate outer edge separation only on bright white covers so the edge stays crisp on light wallpapers
                if isLightBackdrop {
                    shape
                        .strokeBorder(Color.black.opacity(0.10 * strength), lineWidth: 0.5)
                }
            }
            .allowsHitTesting(false)
        }
    }
}

struct MiniPlayerClickCatcher: NSViewRepresentable {
    let helpText: String
    let isEnabled: Bool
    let onHoverChanged: (Bool) -> Void
    let onPressChanged: (Bool) -> Void
    let onClick: () -> Void

    func makeNSView(context: Context) -> MiniPlayerClickNSView {
        let view = MiniPlayerClickNSView(frame: .zero)
        view.configure(
            helpText: helpText,
            isEnabled: isEnabled,
            onHoverChanged: onHoverChanged,
            onPressChanged: onPressChanged,
            onClick: onClick
        )
        return view
    }

    func updateNSView(_ nsView: MiniPlayerClickNSView, context: Context) {
        nsView.configure(
            helpText: helpText,
            isEnabled: isEnabled,
            onHoverChanged: onHoverChanged,
            onPressChanged: onPressChanged,
            onClick: onClick
        )
    }
}

final class MiniPlayerClickNSView: NSView {
    private var isEnabled = true
    private var onHoverChanged: ((Bool) -> Void)?
    private var onPressChanged: ((Bool) -> Void)?
    private var onClick: (() -> Void)?
    private var tracking: NSTrackingArea?
    private var isMouseInside = false
    private var isPressed = false

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    func configure(
        helpText: String,
        isEnabled: Bool,
        onHoverChanged: @escaping (Bool) -> Void,
        onPressChanged: @escaping (Bool) -> Void,
        onClick: @escaping () -> Void
    ) {
        self.toolTip = helpText
        self.isEnabled = isEnabled
        self.onHoverChanged = onHoverChanged
        self.onPressChanged = onPressChanged
        self.onClick = onClick
    }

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
        isMouseInside = true
        onHoverChanged?(true)
    }

    override func mouseExited(with event: NSEvent) {
        isMouseInside = false
        if isPressed {
            isPressed = false
            onPressChanged?(false)
        }
        onHoverChanged?(false)
    }

    override func mouseDown(with event: NSEvent) {
        guard isEnabled else { return }
        isPressed = true
        onPressChanged?(true)
    }

    override func mouseUp(with event: NSEvent) {
        guard isPressed else { return }
        isPressed = false
        onPressChanged?(false)
        let local = convert(event.locationInWindow, from: nil)
        if isEnabled && (bounds.contains(local) || isMouseInside) {
            onClick?()
        }
    }
}

// MARK: - Queue Thumbnail Loader

struct QueueThumbnailView: View {
    let url: URL?
    var scale: CGFloat = 1.0
    @State private var image: NSImage?

    var body: some View {
        Group {
            if let image {
                Image(nsImage: image)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fill)
            } else {
                ZStack {
                    Color.white.opacity(0.24)
                    Image(systemName: "music.note")
                        .font(.system(size: 13.5 * scale, weight: .semibold))
                        .foregroundStyle(Color.white.opacity(0.55))
                }
            }
        }
        .frame(width: 36 * scale, height: 36 * scale)
        .clipShape(RoundedRectangle(cornerRadius: 8 * scale, style: .continuous))
        .task(id: url) {
            guard let url else {
                image = nil
                return
            }
            image = await TrackMediaExtras.loadImage(from: url)
        }
    }
}
