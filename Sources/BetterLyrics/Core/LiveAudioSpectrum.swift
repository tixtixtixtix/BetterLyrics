import Accelerate
import CoreAudio
import Foundation

/// Real-time 6-band system audio spectrum tap using macOS 14.2+'s public CoreAudio Process Tap API
/// (`CATapDescription` + `AudioHardwareCreateProcessTap`) and `Accelerate` vDSP 2048-point real FFT.
///
/// - Zero private APIs, zero audio muting (`.unmuted`), private invisible aggregate device.
/// - Reference-counted: automatically creates the tap only while a live waveform is actively playing
///   and visible, and immediately tears down the tap & aggregate device (0% idle CPU) when paused,
///   hidden, stashed, or deactivated.
/// - Zero heap allocations inside the CoreAudio IOProc callback.
final class LiveAudioSpectrumTap: @unchecked Sendable {
    static let shared = LiveAudioSpectrumTap()
    static let bandCount = 6

    private let stateLock = NSLock()
    private let audioQueue = DispatchQueue(label: "better-lyrics.live-audio-spectrum", qos: .userInteractive)

    private var activeTokens: Set<UUID> = []
    private var isTapRunning = false
    private var tapUnavailable = false

    // Shared 6-band normalized spectrum levels (0 = silence/dots, 1 = full peak)
    private var levels = SIMD8<Float>.zero
    private var lastAudioTimestamp: CFTimeInterval = 0

    // Only signal the main queue when a resting waveform needs waking. The
    // audio callback never touches views, allocates closures or waits on main.
    private let audioWake = DispatchSource.makeUserDataAddSource(queue: .main)
    private var wakeArmed = false
    @MainActor private var waiters: [UUID: @MainActor () -> Void] = [:]

    // CoreAudio handles (mutated only under `audioQueue`)
    private var tapID: AudioObjectID = kAudioObjectUnknown
    private var aggregateDeviceID: AudioObjectID = kAudioObjectUnknown
    private var ioProcID: AudioDeviceIOProcID?
    private var sampleRate: Double = 48_000 {
        didSet { updateBandBins() }
    }
    private var bandBins: [Range<Int>] = []
    private var isNonInterleaved: Bool = false

    // Preallocated FFT workspace (touched only on `audioQueue`)
    private let fftSize = 2048
    private let log2n: vDSP_Length = 11
    private let halfN = 1024
    private var fftSetup: FFTSetup?
    private var ringBuffer: [Float]
    private var ringWriteIndex = 0
    private var hannWindow: [Float]
    private var windowed: [Float]
    private var realPart: [Float]
    private var imagPart: [Float]
    private var magnitudes: [Float]
    private var lastFFTTime: CFTimeInterval = 0
    private var runningPeakDB: Float = -24.0
    private var prevBandDB = SIMD8<Float>(repeating: -80)

    // 6 musically balanced logarithmic frequency band edges (Hz)
    private static let bandEdgesHz: [(Double, Double)] = [
        (50, 150),      // Sub-bass / kick punch
        (150, 380),     // Bass / groove
        (380, 950),     // Low-mid / body
        (950, 2300),    // Mid / lead vocals
        (2300, 5400),   // High-mid / snare & presence
        (5400, 13000),  // Treble / hi-hats & air
    ]
    // Pink-noise perceptual tilt compensation + Apple's iconic center-peaked arch silhouette
    private static let bandGains: [Float] = [0.92, 1.18, 1.48, 1.88, 2.38, 2.95]
    private static let archEnvelope: [Float] = [0.60, 0.85, 1.00, 1.00, 0.85, 0.60]

    private init() {
        ringBuffer = [Float](repeating: 0, count: fftSize)
        hannWindow = [Float](repeating: 0, count: fftSize)
        windowed = [Float](repeating: 0, count: fftSize)
        realPart = [Float](repeating: 0, count: halfN)
        imagPart = [Float](repeating: 0, count: halfN)
        magnitudes = [Float](repeating: 0, count: halfN)
        vDSP_hann_window(&hannWindow, vDSP_Length(fftSize), Int32(vDSP_HANN_NORM))
        fftSetup = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2))
        updateBandBins()
        audioWake.setEventHandler { [weak self] in
            MainActor.assumeIsolated { self?.wakeRestingWaveforms() }
        }
        audioWake.activate()
    }

    deinit {
        audioWake.cancel()
        if let fftSetup {
            vDSP_destroy_fftsetup(fftSetup)
        }
    }

    /// Registers a visible, actively playing visualizer consumer. Starts the CoreAudio tap on first consumer.
    func retain(token: UUID) {
        let shouldStart: Bool
        stateLock.lock()
        let wasEmpty = activeTokens.isEmpty
        activeTokens.insert(token)
        shouldStart = wasEmpty
        stateLock.unlock()

        if shouldStart {
            audioQueue.async { [weak self] in
                self?.startTapLocked()
            }
        }
    }

    /// Releases a visualizer consumer. Tears down the CoreAudio tap immediately when no consumers remain.
    func release(token: UUID) {
        let shouldStop: Bool
        stateLock.lock()
        activeTokens.remove(token)
        shouldStop = activeTokens.isEmpty
        if shouldStop {
            for i in 0..<Self.bandCount { levels[i] = 0 }
        }
        stateLock.unlock()

        if shouldStop {
            audioQueue.async { [weak self] in
                self?.stopTapLocked()
            }
        }
    }

    /// Unconditionally stops and cleans up the CoreAudio tap (called on `droplet.deactivate()`).
    func forceStopAll() {
        stateLock.lock()
        activeTokens.removeAll()
        for i in 0..<Self.bandCount { levels[i] = 0 }
        stateLock.unlock()

        audioQueue.sync {
            self.stopTapLocked()
        }
    }

    /// Returns six measured bands. A stopped, denied, or stale tap is silence, not a simulated beat.
    func snapshot() -> SIMD8<Float> {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard !tapUnavailable, CFAbsoluteTimeGetCurrent() - lastAudioTimestamp < 0.15 else { return .zero }
        return levels
    }

    /// Atomically recheck silence and arm the next nonzero frame so an onset
    /// between the last snapshot and pausing the display link cannot be lost.
    @MainActor
    func waitIfSilent(token: UUID, resume: @escaping @MainActor () -> Void) -> Bool {
        stateLock.lock()
        let silent = levels == .zero || tapUnavailable || CFAbsoluteTimeGetCurrent() - lastAudioTimestamp >= 0.15
        if silent { wakeArmed = true }
        stateLock.unlock()
        if silent { waiters[token] = resume }
        return silent
    }

    @MainActor
    func cancelWait(token: UUID) {
        waiters.removeValue(forKey: token)
    }

    @MainActor
    private func wakeRestingWaveforms() {
        let pending = waiters.values
        waiters = [:]
        for resume in pending { resume() }
    }

    // MARK: - CoreAudio Process Tap Lifecycle (always runs on `audioQueue`)

    private func startTapLocked() {
        guard !isTapRunning else { return }

        guard #available(macOS 14.2, *),
              let reason = Bundle.main.object(forInfoDictionaryKey: "NSAudioCaptureUsageDescription") as? String,
              !reason.isEmpty else {
            setTapUnavailable(true)
            return
        }

        // Verify a consumer still wants us before allocating CoreAudio objects.
        stateLock.lock()
        let stillNeeded = !activeTokens.isEmpty
        stateLock.unlock()
        guard stillNeeded else { return }

        let tapDesc = CATapDescription(stereoGlobalTapButExcludeProcesses: [])
        tapDesc.uuid = UUID()
        tapDesc.muteBehavior = .unmuted
        tapDesc.isPrivate = true

        var createdTap: AudioObjectID = kAudioObjectUnknown
        let tapErr = AudioHardwareCreateProcessTap(tapDesc, &createdTap)
        guard tapErr == noErr, createdTap != kAudioObjectUnknown else {
            setTapUnavailable(true)
            return
        }

        // Query stream format (sample rate, channel count, interleaved vs non-interleaved).
        var fmt = AudioStreamBasicDescription()
        var propSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        var fmtAddr = AudioObjectPropertyAddress(
            mSelector: kAudioTapPropertyFormat,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        if AudioObjectGetPropertyData(createdTap, &fmtAddr, 0, nil, &propSize, &fmt) == noErr,
           fmt.mFormatID == kAudioFormatLinearPCM, fmt.mBitsPerChannel == 32,
           fmt.mFormatFlags & kAudioFormatFlagIsFloat != 0,
           fmt.mSampleRate.isFinite, fmt.mSampleRate >= 8000 {
            sampleRate = fmt.mSampleRate
            isNonInterleaved = (fmt.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0
        } else {
            AudioHardwareDestroyProcessTap(createdTap)
            setTapUnavailable(true)
            return
        }

        let aggDesc: [String: Any] = [
            kAudioAggregateDeviceNameKey: "BetterLyrics-LiveSpectrum",
            kAudioAggregateDeviceUIDKey: "better-lyrics.live-spectrum.\(UUID().uuidString)",
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceTapListKey: [
                [
                    kAudioSubTapDriftCompensationKey: true,
                    kAudioSubTapUIDKey: tapDesc.uuid.uuidString,
                ]
            ],
        ]

        var createdAgg: AudioObjectID = kAudioObjectUnknown
        let aggErr = AudioHardwareCreateAggregateDevice(aggDesc as CFDictionary, &createdAgg)
        guard aggErr == noErr, createdAgg != kAudioObjectUnknown else {
            AudioHardwareDestroyProcessTap(createdTap)
            setTapUnavailable(true)
            return
        }

        var createdIOProc: AudioDeviceIOProcID?
        let ioErr = AudioDeviceCreateIOProcIDWithBlock(&createdIOProc, createdAgg, audioQueue) { [weak self] _, inInputData, _, _, _ in
            self?.processAudioBufferList(inInputData)
        }
        guard ioErr == noErr, let validIOProc = createdIOProc else {
            AudioHardwareDestroyAggregateDevice(createdAgg)
            AudioHardwareDestroyProcessTap(createdTap)
            setTapUnavailable(true)
            return
        }

        let startErr = AudioDeviceStart(createdAgg, validIOProc)
        guard startErr == noErr else {
            AudioDeviceDestroyIOProcID(createdAgg, validIOProc)
            AudioHardwareDestroyAggregateDevice(createdAgg)
            AudioHardwareDestroyProcessTap(createdTap)
            setTapUnavailable(true)
            return
        }

        tapID = createdTap
        aggregateDeviceID = createdAgg
        ioProcID = validIOProc
        isTapRunning = true
        ringWriteIndex = 0
        runningPeakDB = -24.0
        lastFFTTime = 0
        prevBandDB = SIMD8<Float>(repeating: -80)
        for i in 0..<fftSize { ringBuffer[i] = 0 }
        setTapUnavailable(false)
    }

    private func stopTapLocked() {
        guard isTapRunning else { return }
        isTapRunning = false

        if aggregateDeviceID != kAudioObjectUnknown {
            if let ioProcID {
                AudioDeviceStop(aggregateDeviceID, ioProcID)
                AudioDeviceDestroyIOProcID(aggregateDeviceID, ioProcID)
                self.ioProcID = nil
            }
            AudioHardwareDestroyAggregateDevice(aggregateDeviceID)
            aggregateDeviceID = kAudioObjectUnknown
        }
        if tapID != kAudioObjectUnknown {
            if #available(macOS 14.2, *) {
                AudioHardwareDestroyProcessTap(tapID)
            }
            tapID = kAudioObjectUnknown
        }
    }

    private func setTapUnavailable(_ unavailable: Bool) {
        stateLock.lock()
        tapUnavailable = unavailable
        stateLock.unlock()
    }

    // MARK: - Real-Time Audio Buffer Ingestion & 6-Band vDSP FFT (runs on `audioQueue`)

    private func processAudioBufferList(_ inputData: UnsafePointer<AudioBufferList>) {
        guard isTapRunning else { return }

        let list = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inputData))
        guard !list.isEmpty else { return }

        var frameCount = 0
        if isNonInterleaved || list.count > 1 {
            // Non-interleaved: average channels per frame
            guard let buf0 = list[0].mData?.assumingMemoryBound(to: Float.self) else { return }
            let n = Int(list[0].mDataByteSize) / MemoryLayout<Float>.size
            guard n > 0 else { return }
            let buf1: UnsafeMutablePointer<Float>? = (list.count > 1)
                ? list[1].mData?.assumingMemoryBound(to: Float.self)
                : nil
            frameCount = buf1 == nil ? n : min(n, Int(list[1].mDataByteSize) / MemoryLayout<Float>.size)
            appendPCM(buf0, right: buf1.map { UnsafePointer($0) }, stride: 1, count: frameCount)
        } else {
            // Interleaved float32 (typical 2-channel stereo `flags == 9`)
            let buf = list[0]
            guard let ptr = buf.mData?.assumingMemoryBound(to: Float.self) else { return }
            let totalFloats = Int(buf.mDataByteSize) / MemoryLayout<Float>.size
            let ch = max(1, Int(buf.mNumberChannels))
            let frames = totalFloats / ch
            guard frames > 0 else { return }
            frameCount = frames
            if ch <= 2 {
                appendPCM(ptr, right: ch == 2 ? UnsafePointer(ptr + 1) : nil, stride: ch, count: frames)
            } else {
                let invCh = 1.0 / Float(ch)
                for f in 0..<frames {
                    var sum: Float = 0
                    let base = f * ch
                    for c in 0..<ch { sum += ptr[base + c] }
                    ringBuffer[ringWriteIndex] = sum * invCh
                    ringWriteIndex = (ringWriteIndex + 1) & (fftSize - 1)
                }
            }
        }

        guard frameCount > 0 else { return }

        // Bound FFT work independently of the hardware callback rate.
        let now = CFAbsoluteTimeGetCurrent()
        let elapsed = now - lastFFTTime
        guard elapsed >= 1.0 / 60.0 else { return }
        lastFFTTime = now

        computeSpectrumBands(at: now, elapsed: Float(min(0.1, elapsed)))
    }

    private func appendPCM(_ left: UnsafePointer<Float>, right: UnsafePointer<Float>?, stride: Int, count: Int) {
        let capacity = fftSize
        let oldestDiscarded = max(0, count - capacity)
        var read = oldestDiscarded
        var write = (ringWriteIndex + oldestDiscarded) & (capacity - 1)
        ringBuffer.withUnsafeMutableBufferPointer { buffer in
            guard let base = buffer.baseAddress else { return }
            var half: Float = 0.5
            while read < count {
                let length = min(count - read, capacity - write)
                if let right {
                    vDSP_vasm(left + read * stride, stride, right + read * stride, stride,
                              &half, base + write, 1, vDSP_Length(length))
                } else {
                    (base + write).update(from: left + read, count: length)
                }
                read += length
                write = (write + length) & (capacity - 1)
            }
        }
        ringWriteIndex = write
    }

    private func updateBandBins() {
        let binHz = sampleRate / Double(fftSize)
        bandBins = Self.bandEdgesHz.map { lowHz, highHz in
            let lower = min(halfN, max(1, Int(ceil(lowHz / binHz))))
            let upper = min(halfN, max(lower, Int(ceil(highHz / binHz))))
            return lower..<upper
        }
    }

    private func computeSpectrumBands(at now: CFTimeInterval, elapsed: Float) {
        guard let fftSetup else { return }

        // Peak magnitude is independent of ring order: skip the copy as well as the FFT for silence.
        var timePeak: Float = 0
        vDSP_maxmgv(ringBuffer, 1, &timePeak, vDSP_Length(fftSize))
        if timePeak < 0.00035 {
            prevBandDB = SIMD8<Float>(repeating: -80)
            runningPeakDB = max(-58, runningPeakDB - 16 * elapsed)
            stateLock.lock()
            levels = .zero
            lastAudioTimestamp = now
            stateLock.unlock()
            return
        }

        // Unroll the ring and apply its Hann window in one pass per contiguous segment.
        let headCount = ringWriteIndex
        let tailCount = fftSize - headCount
        ringBuffer.withUnsafeBufferPointer { src in
            hannWindow.withUnsafeBufferPointer { hann in
                windowed.withUnsafeMutableBufferPointer { dst in
                    guard let src = src.baseAddress, let hann = hann.baseAddress, let dst = dst.baseAddress else { return }
                    vDSP_vmul(src + headCount, 1, hann, 1, dst, 1, vDSP_Length(tailCount))
                    if headCount > 0 {
                        vDSP_vmul(src, 1, hann + tailCount, 1, dst + tailCount, 1, vDSP_Length(headCount))
                    }
                }
            }
        }

        realPart.withUnsafeMutableBufferPointer { rBuf in
            imagPart.withUnsafeMutableBufferPointer { iBuf in
                guard let rPtr = rBuf.baseAddress, let iPtr = iBuf.baseAddress else { return }
                var split = DSPSplitComplex(realp: rPtr, imagp: iPtr)
                windowed.withUnsafeBytes { rawBytes in
                    let complexPtr = rawBytes.bindMemory(to: DSPComplex.self)
                    if let base = complexPtr.baseAddress {
                        vDSP_ctoz(base, 2, &split, 1, vDSP_Length(halfN))
                    }
                }
                vDSP_fft_zrip(fftSetup, &split, 1, log2n, FFTDirection(FFT_FORWARD))
                vDSP_zvmags(&split, 1, &magnitudes, 1, vDSP_Length(halfN))
            }
        }

        // Normalize FFT power (`vDSP_fft_zrip` scales forward amplitudes by 2x, so power by 4 * N^2).
        let invScale: Float = 1.0 / Float(fftSize * fftSize)
        var bandDBs = SIMD8<Float>(repeating: -120)
        var frameMaxDB: Float = -80

        magnitudes.withUnsafeBufferPointer { bins in
            guard let base = bins.baseAddress else { return }
            for (b, range) in bandBins.enumerated() where !range.isEmpty {
                var sumMag: Float = 0
                var maxMag: Float = 0
                let first = base + range.lowerBound
                let length = vDSP_Length(range.count)
                vDSP_sve(first, 1, &sumMag, length)
                vDSP_maxv(first, 1, &maxMag, length)
                let avgPower = (sumMag / Float(range.count)) * invScale
                let peakPower = maxMag * invScale
                let effectivePower = avgPower * 0.55 + peakPower * 0.45
                let rms = sqrt(max(1e-12, effectivePower)) * Self.bandGains[b]
                let db = 20.0 * log10(rms)
                bandDBs[b] = db
                if db > frameMaxDB { frameMaxDB = db }
            }
        }

        // A shared, slowly recovering gain keeps quiet tracks legible without giving silent
        // bands their own artificial baseline. Leave headroom for actual onset energy.
        runningPeakDB = max(-58, frameMaxDB, runningPeakDB - 16 * elapsed)
        let floorDB = runningPeakDB - 38
        var nextLevels = SIMD8<Float>.zero
        for b in 0..<Self.bandCount {
            let db = bandDBs[b]
            let energy = max(0, min(1, (db - floorDB) / 38))
            let onset = max(0, min(1, (db - prevBandDB[b] - 1.5) / 12))
            prevBandDB[b] = db
            let level = energy * (0.78 + 0.22 * onset)
            // Keep the full 2× response until the bar hits its physical height limit.
            nextLevels[b] = min(1, 2 * powf(level, 1.25) * Self.archEnvelope[b])
        }

        stateLock.lock()
        levels = nextLevels
        lastAudioTimestamp = now
        let wake = wakeArmed && nextLevels != .zero
        if wake { wakeArmed = false }
        stateLock.unlock()
        if wake { audioWake.add(data: 1) }
    }
}
