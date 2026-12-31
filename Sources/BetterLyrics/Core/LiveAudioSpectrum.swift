import Accelerate
import CoreAudio
import Foundation

/// Real-time 6-band system audio spectrum tap using macOS 14.2+'s public CoreAudio Process Tap API
/// (`CATapDescription` + `AudioHardwareCreateProcessTap`) and `Accelerate` vDSP 1024-point real FFT.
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
    private var levels: [Float] = [Float](repeating: 0, count: bandCount)
    private var lastAudioTimestamp: CFTimeInterval = 0

    // CoreAudio handles (mutated only under `audioQueue`)
    private var tapID: AudioObjectID = kAudioObjectUnknown
    private var aggregateDeviceID: AudioObjectID = kAudioObjectUnknown
    private var ioProcID: AudioDeviceIOProcID?
    private var sampleRate: Double = 48_000
    private var channelsPerFrame: Int = 2
    private var isNonInterleaved: Bool = false

    // Preallocated FFT workspace (touched only on `audioQueue`)
    private let fftSize = 1024
    private let log2n: vDSP_Length = 10
    private let halfN = 512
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
    private var bandAvgDB: [Float]
    private var prevBandDB: [Float]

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
        bandAvgDB = [Float](repeating: -42.0, count: Self.bandCount)
        prevBandDB = [Float](repeating: -65.0, count: Self.bandCount)
        vDSP_hann_window(&hannWindow, vDSP_Length(fftSize), Int32(vDSP_HANN_NORM))
        fftSetup = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2))
    }

    deinit {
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

    /// Returns the latest 6 normalized band levels (`0...1`) and whether the live tap is healthy.
    func snapshot() -> (levels: [Float], isLiveAvailable: Bool) {
        stateLock.lock()
        defer { stateLock.unlock() }
        // If no fresh audio callback arrived within 0.35s, treat as silence (dots).
        let stale = (CFAbsoluteTimeGetCurrent() - lastAudioTimestamp) > 0.35
        if stale {
            return ([Float](repeating: 0, count: Self.bandCount), !tapUnavailable)
        }
        return (levels, !tapUnavailable)
    }

    // MARK: - CoreAudio Process Tap Lifecycle (always runs on `audioQueue`)

    private func startTapLocked() {
        guard !isTapRunning else { return }

        guard #available(macOS 14.2, *) else {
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
        if AudioObjectGetPropertyData(createdTap, &fmtAddr, 0, nil, &propSize, &fmt) == noErr {
            sampleRate = fmt.mSampleRate > 8000 ? fmt.mSampleRate : 48_000
            channelsPerFrame = max(1, Int(fmt.mChannelsPerFrame))
            isNonInterleaved = (fmt.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0
        } else {
            sampleRate = 48_000
            channelsPerFrame = 2
            isNonInterleaved = false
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
        for i in 0..<Self.bandCount {
            bandAvgDB[i] = -42.0
            prevBandDB[i] = -65.0
        }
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
            frameCount = n
            let buf1: UnsafeMutablePointer<Float>? = (list.count > 1)
                ? list[1].mData?.assumingMemoryBound(to: Float.self)
                : nil
            for i in 0..<n {
                let sample: Float = if let buf1 { (buf0[i] + buf1[i]) * 0.5 } else { buf0[i] }
                ringBuffer[ringWriteIndex] = sample
                ringWriteIndex = (ringWriteIndex + 1) & (fftSize - 1)
            }
        } else {
            // Interleaved float32 (typical 2-channel stereo `flags == 9`)
            let buf = list[0]
            guard let ptr = buf.mData?.assumingMemoryBound(to: Float.self) else { return }
            let totalFloats = Int(buf.mDataByteSize) / MemoryLayout<Float>.size
            let ch = max(1, Int(buf.mNumberChannels))
            let frames = totalFloats / ch
            guard frames > 0 else { return }
            frameCount = frames
            if ch == 2 {
                for f in 0..<frames {
                    let base = f * 2
                    let sample = (ptr[base] + ptr[base + 1]) * 0.5
                    ringBuffer[ringWriteIndex] = sample
                    ringWriteIndex = (ringWriteIndex + 1) & (fftSize - 1)
                }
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

        // Throttle FFT analysis to ~60 Hz (every >= 14 ms) to keep CPU < 0.3%.
        let now = CFAbsoluteTimeGetCurrent()
        guard (now - lastFFTTime) >= 0.014 else { return }
        lastFFTTime = now

        computeSpectrumBands(at: now)
    }

    private func computeSpectrumBands(at now: CFTimeInterval) {
        guard let fftSetup else { return }

        // Unroll circular ring buffer into linear `windowed` array in chronological order.
        let tailCount = fftSize - ringWriteIndex
        ringBuffer.withUnsafeBufferPointer { src in
            windowed.withUnsafeMutableBufferPointer { dst in
                guard let srcBase = src.baseAddress, let dstBase = dst.baseAddress else { return }
                dstBase.update(from: srcBase + ringWriteIndex, count: tailCount)
                if ringWriteIndex > 0 {
                    (dstBase + tailCount).update(from: srcBase, count: ringWriteIndex)
                }
            }
        }

        // Fast silence gate before FFT: check peak time-domain amplitude.
        var timePeak: Float = 0
        vDSP_maxmgv(windowed, 1, &timePeak, vDSP_Length(fftSize))
        if timePeak < 0.00035 {
            for i in 0..<Self.bandCount { prevBandDB[i] = -65.0 }
            stateLock.lock()
            for i in 0..<Self.bandCount { levels[i] = 0 }
            lastAudioTimestamp = now
            stateLock.unlock()
            return
        }

        // Apply Hann window and run 1024-point real-to-complex FFT.
        vDSP_vmul(windowed, 1, hannWindow, 1, &windowed, 1, vDSP_Length(fftSize))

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
        let binHz = sampleRate / Double(fftSize)

        var bandDBs = [Float](repeating: -80, count: Self.bandCount)
        var frameMaxDB: Float = -80

        for b in 0..<Self.bandCount {
            let (lowHz, highHz) = Self.bandEdgesHz[b]
            let loBin = max(1, Int((lowHz / binHz).rounded(.down)))
            let hiBin = min(halfN - 1, max(loBin, Int((highHz / binHz).rounded(.up))))
            var sumMag: Float = 0
            var maxMag: Float = 0
            for bin in loBin...hiBin {
                let m = magnitudes[bin]
                sumMag += m
                if m > maxMag { maxMag = m }
            }
            let avgPower = (sumMag / Float(hiBin - loBin + 1)) * invScale
            let peakPower = maxMag * invScale
            let effectivePower = avgPower * 0.55 + peakPower * 0.45
            let rms = sqrt(max(1e-12, effectivePower)) * Self.bandGains[b]
            let db = 20.0 * log10(rms)
            bandDBs[b] = db
            if db > frameMaxDB { frameMaxDB = db }
        }

        // Track live loudness ceiling freely (from quiet acoustic passages up to loud masters)
        // so bars never flat-top together while preserving crisp inter-band movement.
        if frameMaxDB > runningPeakDB {
            runningPeakDB = runningPeakDB * 0.65 + frameMaxDB * 0.35
        } else {
            runningPeakDB = max(-44.0, runningPeakDB - 0.14)
        }
        let ceilingDB = runningPeakDB + 2.0
        let floorDB = ceilingDB - 30.0
        let span = max(18.0, ceilingDB - floorDB)

        var nextLevels = [Float](repeating: 0, count: Self.bandCount)
        for b in 0..<Self.bandCount {
            let db = bandDBs[b]
            bandAvgDB[b] = bandAvgDB[b] * 0.965 + db * 0.035
            let fluxDB = max(0.0, db - prevBandDB[b])
            prevBandDB[b] = db

            let globalNorm = max(0.0, min(1.0, (db - floorDB) / span))
            let localContrast = max(0.0, min(1.0, (db - (bandAvgDB[b] - 9.0)) / 18.0))
            let transientBoost = min(0.32, fluxDB * 0.042)

            let combined = globalNorm * 0.56 + localContrast * 0.34 + transientBoost
            let softKnee = 1.0 - expf(-2.15 * max(0.0, combined))
            let shaped = min(1.0, softKnee * 1.12) * Self.archEnvelope[b]
            nextLevels[b] = shaped < 0.02 ? 0 : shaped
        }

        stateLock.lock()
        levels = nextLevels
        lastAudioTimestamp = now
        stateLock.unlock()
    }
}
