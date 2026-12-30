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
        barWidth: CGFloat = 2.6,
        barSpacing: CGFloat = 2.2,
        maxHeight: CGFloat = 20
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
    private var currentLeadingCG: CGColor?
    private var currentTrailingCG: CGColor?

    init(barCount: Int, barWidth: CGFloat, barSpacing: CGFloat, maxHeight: CGFloat) {
        self.barCount = max(3, barCount)
        self.barWidth = barWidth
        self.barSpacing = barSpacing
        self.maxHeight = maxHeight
        self.smoothedLevels = [CGFloat](repeating: 0, count: max(3, barCount))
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
        for i in 0..<smoothedLevels.count { smoothedLevels[i] = 0 }
        layoutBars()
    }

    private func hasNonZeroBar() -> Bool {
        smoothedLevels.contains { $0 > 0.004 }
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

        // Frame-rate-independent fast attack / silky Apple decay toward target (or circular dots).
        let attackRate = CGFloat(1.0 - exp(-dt * 28.0))
        let decayRate = CGFloat(1.0 - exp(-dt * 11.5))
        var anyActive = false

        for i in 0..<barCount {
            let target = targets[i]
            let cur = smoothedLevels[i]
            let factor = target > cur ? attackRate : decayRate
            var next = cur + (target - cur) * factor
            if next < 0.003 && target == 0 {
                next = 0
            }
            smoothedLevels[i] = next
            if next > 0.003 { anyActive = true }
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
            // full-bleed hero mask so the single artwork view morphs cleanly without snapping!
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
    var scale: CGFloat = 1.0
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let onDark = usePlusLighter || usesDarkSurface || colorScheme == .dark
        let fg: Color = usePlusLighter
            ? Color.white.opacity(0.84)
            : (onDark ? Color.white.opacity(0.92) : Color.black.opacity(0.76))

        Image(systemName: "e.square.fill")
            .font(.system(size: 13.5 * scale, weight: .semibold))
            .foregroundStyle(fg)
            .blendMode(usePlusLighter ? .plusLighter : .normal)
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
    let isDisabled: Bool
    let helpText: String
    let action: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var isPressed = false

    private var highlightBase: Color {
        (highlightUsesPlusLighter || usesDarkSurface || colorScheme == .dark) ? .white : .black
    }

    var body: some View {
        let activePress = isPressed && !isDisabled
        ZStack {
            Circle()
                .fill(highlightBase.opacity(activePress ? (highlightUsesPlusLighter ? 0.24 : 0.16) : 0.0))
                .blendMode(highlightUsesPlusLighter ? .plusLighter : .normal)
                .frame(width: hitSize, height: hitSize)
                .scaleEffect(activePress ? 1.0 : 0.78)

            Image(systemName: systemImage)
                .font(.system(size: fontSize, weight: weight))
                .foregroundStyle(isDisabled ? foreground.opacity(0.32) : foreground)
                .blendMode(usePlusLighter ? .plusLighter : .normal)
                .contentTransition(.symbolEffect(.replace))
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

    private var onDarkSurface: Bool {
        usePlusLighter || usesDarkSurface || colorScheme == .dark
    }

    private var baseInk: Color {
        onDarkSurface ? .white : .black
    }

    private var iconColor: Color {
        if isDisabled {
            return baseInk.opacity(usePlusLighter ? 0.16 : 0.18)
        }
        // Both activated and unactivated side buttons share the same calm translucent ink
        // matching the timer numbers; filled vs outlined symbols distinguish active state.
        return baseInk.opacity(usePlusLighter ? 0.64 : (onDarkSurface ? 0.62 : 0.54))
    }

    var body: some View {
        if primaryAction == .none && alternateAction == .none {
            Color.clear
                .frame(width: 36 * scale, height: 36 * scale)
        } else {
            let activePress = isPressed && !isDisabled
            ZStack {
                Circle()
                    .fill(baseInk.opacity(activePress ? (usePlusLighter ? 0.24 : 0.16) : 0.0))
                    .blendMode(usePlusLighter ? .plusLighter : .normal)
                    .frame(width: 36 * scale, height: 36 * scale)
                    .scaleEffect(activePress ? 1.0 : 0.78)

                VStack(spacing: hasAlternate ? 3.2 * scale : 0) {
                    Image(systemName: symbolName)
                        .font(.system(size: 19.5 * scale, weight: .semibold))
                        .foregroundStyle(iconColor)
                        .blendMode(usePlusLighter ? .plusLighter : .normal)
                        .contentTransition(.symbolEffect(.replace))
                        .frame(height: 23 * scale)

                    if hasAlternate {
                        HStack(spacing: 3.2 * scale) {
                            Circle()
                                .fill(baseInk.opacity(showingAlternate ? 0.26 : 0.62))
                                .frame(width: 3.3 * scale, height: 3.3 * scale)
                            Circle()
                                .fill(baseInk.opacity(showingAlternate ? 0.62 : 0.26))
                                .frame(width: 3.3 * scale, height: 3.3 * scale)
                        }
                        .blendMode(usePlusLighter ? .plusLighter : .normal)
                    }
                }
            }
            .frame(width: 38 * scale, height: 36 * scale)
            .scaleEffect(activePress ? 0.86 : 1.0)
            .animation(.spring(response: 0.22, dampingFraction: 0.72), value: activePress)
            .animation(.easeOut(duration: 0.14), value: showingAlternate)
            .overlay {
                MiniPlayerClickCatcher(
                    helpText: helpText,
                    isEnabled: !isDisabled,
                    onHoverChanged: { _ in },
                    onPressChanged: { isPressed = $0 },
                    onClick: { onTrigger(activeAction) }
                )
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(helpText)
            .accessibilityAddTraits(.isButton)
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
