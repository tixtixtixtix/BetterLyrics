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
/// (`LiveAudioSpectrumTap`). Bars settle to dots when audio is paused or silent.
struct LiveWaveformView: NSViewRepresentable {
    let isPlaying: Bool
    let isActive: Bool
    let ink: Color
    let barCount: Int
    let barWidth: CGFloat
    let barSpacing: CGFloat
    let maxHeight: CGFloat

    init(
        isPlaying: Bool,
        isActive: Bool,
        ink: Color,
        barCount: Int = 6,
        barWidth: CGFloat = 2.0,
        barSpacing: CGFloat = 1.65,
        maxHeight: CGFloat = 14.5
    ) {
        self.isPlaying = isPlaying
        self.isActive = isActive
        self.ink = ink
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
        view.update(shouldAnimate: isPlaying && isActive && !LyricsMotion.isReduced, ink: NSColor(ink))
        return view
    }

    func updateNSView(_ nsView: LiveWaveformNSView, context: Context) {
        nsView.updateGeometry(barWidth: barWidth, barSpacing: barSpacing, maxHeight: maxHeight)
        nsView.update(shouldAnimate: isPlaying && isActive && !LyricsMotion.isReduced, ink: NSColor(ink))
    }

    static func dismantleNSView(_ nsView: LiveWaveformNSView, coordinator: ()) {
        nsView.teardown()
    }
}

final class LiveWaveformNSView: NSView {
    private var barLayers: [CALayer] = []
    private let barCount: Int
    private var barWidth: CGFloat
    private var barSpacing: CGFloat
    private var maxHeight: CGFloat

    private let tapToken = UUID()
    private var isRetainingTap = false
    private var shouldAnimate = false
    private var displayLink: CADisplayLink?
    private var lastFrameTime: CFTimeInterval = 0
    private var smoothedLevels: [CGFloat]
    private var currentInk: CGColor?

    init(barCount: Int, barWidth: CGFloat, barSpacing: CGFloat, maxHeight: CGFloat) {
        self.barCount = max(3, barCount)
        self.barWidth = barWidth
        self.barSpacing = barSpacing
        self.maxHeight = maxHeight
        self.smoothedLevels = [CGFloat](repeating: 0, count: max(3, barCount))
        super.init(frame: .zero)
        wantsLayer = true
        layer?.masksToBounds = false

        for _ in 0..<self.barCount {
            let bar = CALayer()
            bar.allowsEdgeAntialiasing = true
            layer?.addSublayer(bar)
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
        syncPlaybackWork()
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

    func update(shouldAnimate: Bool, ink: NSColor) {
        let color = ink.usingColorSpace(.sRGB)?.cgColor ?? ink.cgColor
        if currentInk != color {
            currentInk = color
            CATransaction.begin()
            CATransaction.setAnimationDuration(0.24)
            for bar in barLayers { bar.backgroundColor = color }
            CATransaction.commit()
        }

        if self.shouldAnimate != shouldAnimate {
            self.shouldAnimate = shouldAnimate
            syncPlaybackWork()
        }
    }

    private func syncPlaybackWork() {
        let needsTap = window != nil && shouldAnimate
        if needsTap != isRetainingTap {
            isRetainingTap = needsTap
            if needsTap {
                LiveAudioSpectrumTap.shared.retain(token: tapToken)
            } else {
                LiveAudioSpectrumTap.shared.release(token: tapToken)
            }
        }
        if window != nil && (needsTap || hasNonZeroBar()) {
            startFrameLoop()
        } else {
            stopFrameLoop()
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
        }
        layoutBars()
    }

    private func hasNonZeroBar() -> Bool {
        for i in 0..<barCount {
            if smoothedLevels[i] > 0 { return true }
        }
        return false
    }

    private func startFrameLoop() {
        guard displayLink == nil, let window else { return }
        lastFrameTime = CACurrentMediaTime()
        let link = window.displayLink(target: self, selector: #selector(handleTick))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 60, preferred: 60)
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    private func stopFrameLoop() {
        if displayLink?.isPaused == true {
            LiveAudioSpectrumTap.shared.cancelWait(token: tapToken)
        }
        displayLink?.invalidate()
        displayLink = nil
    }

    @objc private func handleTick() {
        stepFrame()
    }

    private func stepFrame() {
        let now = CACurrentMediaTime()
        let dt = min(1.0 / 20.0, max(1.0 / 120.0, now - lastFrameTime))
        lastFrameTime = now

        let measured = shouldAnimate ? LiveAudioSpectrumTap.shared.snapshot() : .zero
        if measured == .zero && !hasNonZeroBar() {
            guard shouldAnimate else { stopFrameLoop(); return }
            // No display callbacks for stationary dots, even with a denied or
            // stale tap. The first nonzero spectrum resumes the same 60 Hz link.
            if LiveAudioSpectrumTap.shared.waitIfSilent(token: tapToken, resume: { [weak self] in
                self?.displayLink?.isPaused = false
            }) {
                displayLink?.isPaused = true
            }
            return
        }
        let attack = CGFloat(1 - exp(-dt / 0.018))
        let release = CGFloat(1 - exp(-dt / 0.085))
        var changed = false
        for i in 0..<barCount {
            let band = i * LiveAudioSpectrumTap.bandCount / barCount
            let target = CGFloat(measured[band])
            let current = smoothedLevels[i]
            let next = current + (target - current) * (target > current ? attack : release)
            let level = target == 0 && next < 0.004 ? 0 : next
            if level != current {
                smoothedLevels[i] = level
                changed = true
            }
        }
        if changed { updateBarHeights() }
        if !shouldAnimate && !hasNonZeroBar() { stopFrameLoop() }
    }

    private func layoutBars() {
        let totalW = CGFloat(barCount) * barWidth + CGFloat(max(0, barCount - 1)) * barSpacing
        let startX = (bounds.width - totalW) * 0.5 + barWidth * 0.5
        let midY = bounds.height * 0.5
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (idx, bar) in barLayers.enumerated() {
            let x = startX + CGFloat(idx) * (barWidth + barSpacing)
            bar.position = CGPoint(x: x, y: midY)
            bar.cornerRadius = barWidth * 0.5
        }
        setBarHeightBounds()
        CATransaction.commit()
    }

    private func updateBarHeights() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        setBarHeightBounds()
        CATransaction.commit()
    }

    private func setBarHeightBounds() {
        let travel = max(0, maxHeight - barWidth)
        for (idx, bar) in barLayers.enumerated() {
            let height = barWidth + smoothedLevels[idx] * travel
            if bar.bounds.width != barWidth || bar.bounds.height != height {
                bar.bounds = CGRect(x: 0, y: 0, width: barWidth, height: height)
            }
        }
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
            teardown()
            // Don't allocate a decoder and buffers for a cover that hasn't started playing.
            if effectivePlay { loadVideo(url: url) }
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

    private func loadVideo(url: URL) {
        currentURL = url
        isPlayingDesired = true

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
                forName: AVPlayerItem.didPlayToEndTimeNotification,
                object: item,
                queue: .main
            ) { [weak self, weak p] _ in
                MainActor.assumeIsolated {
                    guard let self, let p, self.hlsPlayer === p else { return }
                    p.seek(to: .zero)
                    if self.isPlayingDesired { p.play() }
                }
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
    let isPlaying: Bool
    let isActive: Bool
    let cornerRadius: CGFloat
    let isHero: Bool
    let heroBottomFade: Double

    @State private var displayedImage: NSImage?
    @State private var outgoingImage: NSImage?
    @State private var incomingOpacity: Double = 1.0
    @State private var fadeRevision = 0

    init(
        image: NSImage?,
        videoURL: URL? = nil,
        isPlaying: Bool,
        isActive: Bool,
        cornerRadius: CGFloat,
        isHero: Bool,
        heroBottomFade: Double = 0
    ) {
        self.image = image
        self.videoURL = videoURL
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

            if let videoURL, isActive, !LyricsMotion.isReduced {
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
        .onChange(of: image.map(ObjectIdentifier.init)) { _, _ in
            transition(to: image)
        }
        .task(id: fadeRevision) {
            guard outgoingImage != nil else { return }
            do {
                try await Task.sleep(for: .milliseconds(320))
                guard !Task.isCancelled else { return }
                outgoingImage = nil
            } catch { /* Replaced by a newer fade or the artwork left the view. */ }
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
        guard displayedImage !== nextImage else { return }
        fadeRevision &+= 1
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

/// Isolated leaf progress bar & tabular timestamps (`1:00` / `-2:00`) using a 4 Hz clock
/// ONLY while playing and visible. Renders a clean SOLID single color (never a gradient), and
/// switches to dark ink where bright artwork would wash out light controls.
struct MiniPlayerProgressBar: View {
    let song: LyricsPlaybackModel
    let isActive: Bool
    let fillColor: Color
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
    @State private var progressTick = 0

    private var effectivePlusLighter: Bool {
        usePlusLighter && !useGreyOnLightBackdrop
    }

    var body: some View {
        let _ = song.seekRevision
        let _ = progressTick
        let isTicking = song.clockRunning && isActive && !isScrubbing
        let interval: Duration? = isTicking
            ? (song.lowPowerOptions.contains(.slowerTimeline) ? .seconds(1) : .milliseconds(250)) : nil
        let duration = max(0, song.length)
        let displayPos = isScrubbing ? scrubFraction * duration : song.position(at: .now)
        let fraction = duration > 0.1 ? min(1.0, max(0.0, displayPos / duration)) : 0
        let remaining = max(0, duration - displayPos)

        // A custom TimelineSchedule can keep NSHostingView laying out between
        // ticks. Sleep between samples and read the real clock after each wake.
        Group {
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
        .task(id: interval) {
            guard let interval else { return }
            while !Task.isCancelled {
                do { try await Task.sleep(for: interval, tolerance: .milliseconds(12)) }
                catch { return }
                progressTick &+= 1
            }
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

    static func formatTime(_ seconds: Double) -> String {
        guard seconds.isFinite && seconds >= 0 && seconds <= Double(Int32.max) else { return "0:00" }
        let total = Int(seconds.rounded(.towardZero))
        let mins = total / 60
        let secs = total % 60
        return String(format: "%d:%02d", mins, secs)
    }
}

// MARK: - Bold Frameless Transport Buttons + Platform-Native Like / Up Next Switcher

struct MediaControlHighlightBackground: View {
    let isCircular: Bool
    let size: CGFloat
    let fill: Color
    let usePlusLighter: Bool
    let isPressed: Bool

    var body: some View {
        Group {
            if isCircular {
                Circle().fill(fill)
            } else {
                RoundedRectangle(cornerRadius: size * 0.28, style: .continuous).fill(fill)
            }
        }
        .blendMode(usePlusLighter ? .plusLighter : .normal)
        .frame(width: size, height: size)
        .scaleEffect(isPressed ? 1.0 : 0.78)
    }
}

enum TransportSymbolAnimation {
    case none
    case rotateClockwise
    case rotateCounterClockwise
    case skipForward
    case skipBackward
}

private struct TrackSkipTriangleTransition: ViewModifier {
    let scale: CGFloat
    let opacity: Double
    let offsetX: CGFloat

    func body(content: Content) -> some View {
        content
            .scaleEffect(scale)
            .opacity(opacity)
            .offset(x: offsetX)
    }
}

/// Apple Music-style two-triangle track skip glyph (`forward.fill` / `backward.fill`):
/// on each tap, the trailing triangle shifts over into the leading slot, the old leading
/// triangle scales/fades out forward, and a fresh triangle blooms into the vacated slot.
private struct TrackSkipSymbolView: View {
    let isForward: Bool
    let trigger: Int
    let fontSize: CGFloat
    let weight: Font.Weight
    let foreground: Color
    let isDisabled: Bool
    let usePlusLighter: Bool

    var body: some View {
        let dir: CGFloat = isForward ? 1.0 : -1.0
        let triangleFontSize = fontSize * 0.88
        let step = fontSize * 0.71
        let halfStep = step * 0.5
        let travel = step * 0.58
        let minScale: CGFloat = 0.08
        // Compensate for `scaleEffect` scaling the inner resting offset so each entering/exiting
        // triangle scales around its own center along a pure horizontal line.
        let edgeCompensatedDX = (1.0 - minScale) * halfStep + travel
        let anim: Animation? = LyricsMotion.isReduced
            ? nil
            : .spring(response: 0.32, dampingFraction: 0.76)

        ZStack {
            ForEach([trigger, trigger + 1], id: \.self) { id in
                let isFrontSlot = (id == trigger)
                let restingX: CGFloat = isFrontSlot ? (dir * halfStep) : (-dir * halfStep)

                Image(systemName: "play.fill")
                    .font(.system(size: triangleFontSize, weight: weight))
                    .foregroundStyle(foreground)
                    .scaleEffect(x: isForward ? 1.0 : -1.0, y: 1.0)
                    .offset(x: restingX)
                    .transition(
                        .asymmetric(
                            insertion: .modifier(
                                active: TrackSkipTriangleTransition(
                                    scale: minScale,
                                    opacity: 0.0,
                                    offsetX: -dir * edgeCompensatedDX
                                ),
                                identity: TrackSkipTriangleTransition(
                                    scale: 1.0,
                                    opacity: 1.0,
                                    offsetX: 0
                                )
                            ),
                            removal: .modifier(
                                active: TrackSkipTriangleTransition(
                                    scale: minScale,
                                    opacity: 0.0,
                                    offsetX: dir * edgeCompensatedDX
                                ),
                                identity: TrackSkipTriangleTransition(
                                    scale: 1.0,
                                    opacity: 1.0,
                                    offsetX: 0
                                )
                            )
                        )
                    )
            }
        }
        .compositingGroup()
        .opacity(isDisabled ? 0.32 : 1.0)
        .blendMode(usePlusLighter ? .plusLighter : .normal)
        .animation(anim, value: trigger)
    }
}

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
    var useRoundHighlights: Bool = false
    var symbolAnimation: TransportSymbolAnimation = .none
    let isDisabled: Bool
    let helpText: String
    let action: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var isPressed = false
    @State private var animationTrigger = 0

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
            MediaControlHighlightBackground(
                isCircular: useRoundHighlights,
                size: hitSize,
                fill: highlightBase.opacity(activePress ? pressOpacity : 0.0),
                usePlusLighter: effectiveHighlightPlusLighter,
                isPressed: activePress
            )

            glyphContent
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
                onClick: {
                    if !LyricsMotion.isReduced {
                        animationTrigger &+= 1
                    }
                    action()
                }
            )
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(helpText)
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { if !isDisabled { action() } }
    }

    @ViewBuilder
    private var glyphContent: some View {
        switch symbolAnimation {
        case .skipForward:
            TrackSkipSymbolView(
                isForward: true,
                trigger: animationTrigger,
                fontSize: fontSize,
                weight: weight,
                foreground: foreground,
                isDisabled: isDisabled,
                usePlusLighter: effectivePlusLighter
            )
        case .skipBackward:
            TrackSkipSymbolView(
                isForward: false,
                trigger: animationTrigger,
                fontSize: fontSize,
                weight: weight,
                foreground: foreground,
                isDisabled: isDisabled,
                usePlusLighter: effectivePlusLighter
            )
        case .rotateClockwise:
            rotatingGlyph(clockwise: true)
        case .rotateCounterClockwise:
            rotatingGlyph(clockwise: false)
        case .none:
            Image(systemName: systemImage)
                .font(.system(size: fontSize, weight: weight))
                .foregroundStyle(isDisabled ? foreground.opacity(0.32) : foreground)
                .blendMode(effectivePlusLighter ? .plusLighter : .normal)
                .contentTransition(.symbolEffect(.replace, options: .speed(2.0)))
        }
    }

    @ViewBuilder
    private func rotatingGlyph(clockwise: Bool) -> some View {
        let base = Image(systemName: systemImage)
            .font(.system(size: fontSize, weight: weight))
            .foregroundStyle(isDisabled ? foreground.opacity(0.32) : foreground)
            .blendMode(effectivePlusLighter ? .plusLighter : .normal)

        if #available(macOS 15.0, *) {
            if clockwise {
                base.symbolEffect(.rotate.clockwise.byLayer, options: .speed(1.35), value: animationTrigger)
            } else {
                base.symbolEffect(.rotate.counterClockwise.byLayer, options: .speed(1.35), value: animationTrigger)
            }
        } else {
            base.symbolEffect(.bounce, value: animationTrigger)
        }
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
    var useRoundHighlights: Bool = false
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
        case .translate: return song.translationConfig.enabled
        case .shuffle: return song.isShuffling
        case .repeatMode: return song.repeatMode != .off
        case .popOutLyrics: return isPopOutOpen
        case .none: return false
        }
    }

    private var isDisabled: Bool {
        switch activeAction {
        case .none: return true
        case .favorite: return !song.hasTrack || !song.canLike
        case .upNext: return !song.hasTrack
        case .lyrics: return !isLyricsActive && !hasAvailableLyrics
        case .translate: return false
        case .shuffle, .repeatMode: return !song.hasTrack || song.sourceApp == nil
        case .popOutLyrics: return false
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
        case .translate:
            if song.translationConfig.enabled,
               NSImage(systemSymbolName: "translate.fill", accessibilityDescription: nil) != nil {
                return "translate.fill"
            }
            return "translate"
        case .shuffle: return song.isShuffling ? "shuffle.circle.fill" : "shuffle"
        case .repeatMode:
            switch song.repeatMode {
            case .off: return "repeat"
            case .all: return "repeat.circle.fill"
            case .one: return "repeat.1.circle.fill"
            }
        case .popOutLyrics: return isPopOutOpen ? "macwindow" : "arrow.up.right.square"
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
        case .translate:
            base = song.translationConfig.enabled ? "Hide translations" : "Translate lyrics"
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
            let iconFontSize: CGFloat = (activeAction == .translate ? 16.5 : 19.5) * scale
            ZStack {
                MediaControlHighlightBackground(
                    isCircular: useRoundHighlights,
                    size: 36 * scale,
                    fill: baseInk.opacity(activePress ? pressOpacity : 0.0),
                    usePlusLighter: effectivePlusLighter,
                    isPressed: activePress
                )

                VStack(spacing: hasAlternate ? 3.0 * scale : 0) {
                    Image(systemName: symbolName)
                        .font(.system(size: iconFontSize, weight: .semibold))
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
            .accessibilityAction { if !isDisabled { onTrigger(activeAction) } }
        }
    }
}

// MARK: - Animated AutoMix Icon

/// Two stationary rings with an alternating inward pulse.
struct AutoMixIconView: NSViewRepresentable {
    let isPlaying: Bool
    let isActive: Bool
    let ink: Color
    var scale: CGFloat = 1.0

    func makeNSView(context: Context) -> AutoMixIconNSView {
        let view = AutoMixIconNSView(frame: .zero)
        view.configure(
            shouldAnimate: isPlaying && isActive && !LyricsMotion.isReduced,
            ink: NSColor(ink),
            scale: scale
        )
        return view
    }

    func updateNSView(_ nsView: AutoMixIconNSView, context: Context) {
        nsView.configure(
            shouldAnimate: isPlaying && isActive && !LyricsMotion.isReduced,
            ink: NSColor(ink),
            scale: scale
        )
    }

    static func dismantleNSView(_ nsView: AutoMixIconNSView, coordinator: ()) {
        nsView.stopAnimations()
    }
}

final class AutoMixIconNSView: NSView {
    private let rings = [CAShapeLayer(), CAShapeLayer()]
    private var shouldAnimate = false
    private var currentScale: CGFloat = 1.0
    private var currentInk: CGColor?
    private var diameter: CGFloat { 10.4 * currentScale }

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
        root.allowsGroupOpacity = true
        for ring in rings {
            ring.fillRule = .evenOdd
            root.addSublayer(ring)
        }
        updateRingPaths()
    }

    override var intrinsicContentSize: NSSize {
        NSSize(width: diameter + 8 * currentScale, height: diameter)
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
        layoutGeometry()
        syncAnimations()
    }

    func configure(shouldAnimate: Bool, ink: NSColor, scale: CGFloat) {
        let scaleChanged = abs(currentScale - scale) > 0.005
        if scaleChanged {
            currentScale = scale
            stopAnimations()
            invalidateIntrinsicContentSize()
            updateRingPaths()
            layoutGeometry()
        }

        let color = ink.usingColorSpace(.sRGB)?.cgColor ?? ink.cgColor
        if currentInk != color {
            currentInk = color
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            let opaqueInk = color.copy(alpha: 1) ?? color
            for ring in rings { ring.fillColor = opaqueInk }
            // Apply translucency once to both rings so the intersection isn't brighter.
            layer?.opacity = Float(color.alpha)
            CATransaction.commit()
        }

        self.shouldAnimate = shouldAnimate
        syncAnimations()
    }

    private var circleBounds: CGRect { CGRect(x: 0, y: 0, width: diameter, height: diameter) }

    private func ringPath(thickness: CGFloat) -> CGPath {
        let outline = circleBounds
        let inset = thickness * currentScale
        let path = CGMutablePath()
        path.addEllipse(in: outline)
        // Keep the same path elements at both ends for Core Animation interpolation.
        let hole = min(inset, diameter * 0.5 - 0.001)
        path.addEllipse(in: outline.insetBy(dx: hole, dy: hole))
        return path
    }

    private func updateRingPaths() {
        let rest = ringPath(thickness: 2.25)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for ring in rings { ring.path = rest }
        CATransaction.commit()
    }

    private func layoutGeometry() {
        let offset = 4 * currentScale
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (i, ring) in rings.enumerated() {
            ring.bounds = circleBounds
            ring.position = CGPoint(x: bounds.midX + (i == 0 ? -offset : offset), y: bounds.midY)
        }
        CATransaction.commit()
    }

    private func syncAnimations() {
        guard shouldAnimate, window != nil, bounds.width > 1, bounds.height > 1 else {
            stopAnimations()
            return
        }
        guard rings[0].animation(forKey: "inwardPulse") == nil else { return }

        // Both endpoints have the exact same outer path. Only the hole changes size.
        let thin = ringPath(thickness: 2.25)
        let thick = ringPath(thickness: 5.2)
        let now = CACurrentMediaTime()
        for (i, ring) in rings.enumerated() {
            let pulse = CABasicAnimation(keyPath: "path")
            pulse.fromValue = i == 0 ? thin : thick
            pulse.toValue = i == 0 ? thick : thin
            pulse.duration = 0.8
            pulse.autoreverses = true
            pulse.repeatCount = .infinity
            pulse.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            pulse.beginTime = ring.convertTime(now, from: nil)
            ring.add(pulse, forKey: "inwardPulse")
        }
    }

    func stopAnimations() {
        for ring in rings { ring.removeAnimation(forKey: "inwardPulse") }
    }
}

/// Smoothly morphs between the 6-bar Live Audio Waveform and the animated Apple Music AutoMix
/// icon with synchronized spring blur, scale, and opacity (never popping or leaving a blank frame,
/// while releasing the CoreAudio spectrum tap immediately when AutoMix engages for 0% idle CPU).
struct MiniPlayerActivityIndicatorView: View {
    let isAutoMixing: Bool
    let usesPresetWaveform: Bool
    var reducesAutoMixMotion: Bool = false
    let isPlaying: Bool
    let isActive: Bool
    let ink: Color
    let width: CGFloat
    let height: CGFloat
    let scale: CGFloat
    var alignment: Alignment = .trailing

    var body: some View {
        let reduced = LyricsMotion.isReduced || reducesAutoMixMotion
        let morphAnim: Animation = reduced
            ? .easeOut(duration: 0.18)
            : .spring(response: 0.44, dampingFraction: 0.86)

        ZStack(alignment: alignment) {
            Group {
                if usesPresetWaveform {
                    PresetMiniPlayerWaveform(isPlaying: isPlaying, ink: ink, scale: scale)
                } else {
                    LiveWaveformView(
                        isPlaying: isPlaying,
                        isActive: isActive && !isAutoMixing,
                        ink: ink,
                        barCount: 6,
                        barWidth: 2.0 * scale,
                        barSpacing: 1.65 * scale,
                        maxHeight: 14.5 * scale
                    )
                }
            }
            .frame(width: width, height: height)
            .opacity(isAutoMixing ? 0.0 : 1.0)
            .scaleEffect(reduced ? 1.0 : (isAutoMixing ? 0.72 : 1.0))
            .blur(radius: reduced ? 0.0 : (isAutoMixing ? 4.5 : 0.0))

            AutoMixIconView(
                isPlaying: isPlaying,
                isActive: isActive && isAutoMixing && !reducesAutoMixMotion,
                ink: ink,
                scale: scale
            )
            .frame(width: width, height: height)
            .opacity(isAutoMixing ? 1.0 : 0.0)
            .blur(radius: reduced ? 0.0 : (isAutoMixing ? 0.0 : 4.5))
        }
        .frame(width: width, height: height, alignment: alignment)
        .animation(morphAnim, value: isAutoMixing)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(isAutoMixing ? "Track transition" : usesPresetWaveform ? (isPlaying ? "Playing" : "Paused") : "Audio visualizer")
    }
}

struct PresetMiniPlayerWaveform: View {
    private static let heights: [CGFloat] = [5, 9.5, 14.5, 11, 7.5, 4.5]
    let isPlaying: Bool
    let ink: Color
    let scale: CGFloat

    var body: some View {
        HStack(spacing: 1.65 * scale) {
            ForEach(Self.heights.indices, id: \.self) { index in
                Capsule()
                    .fill(ink)
                    .frame(width: 2 * scale, height: (isPlaying ? Self.heights[index] : 2) * scale)
            }
        }
    }
}

// MARK: - Live Waveform Color Atmospheric Backdrop (Tunable Saturation & Darkness)

/// Multi-stop ambient background built from the track's artwork palette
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
    let item: QueueTrackItem
    var scale: CGFloat = 1.0
    let load: @MainActor () async -> NSImage?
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
        .task(id: item) {
            image = nil
            let thumbnail = await load()
            guard !Task.isCancelled else { return }
            image = thumbnail
        }
    }
}
