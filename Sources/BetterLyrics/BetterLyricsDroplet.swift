//
//  BetterLyricsDroplet.swift
//  BetterLyrics
//

import Combine
import DroppyKit
import SwiftUI

/// Bundle entry point resolved via `NSPrincipalClass`. Keep empty: it runs before the host is ready.
@objc(BetterLyricsPrincipal)
public final class BetterLyricsPrincipal: NSObject, DropletPrincipal {
    public override init() { super.init() }

    @MainActor public func makeDroplet() -> AnyObject { BetterLyricsDroplet() }
}

/// Settings pane tab identifiers so surfaces can deep-link straight to their own settings section.
public enum BetterLyricsSettingsTab: String, Hashable, CaseIterable, Sendable {
    case general
    case popOut
    case miniPlayer
    case lowPower
    case sources
}

/// Better Lyrics — expanded multi-line word-synced lyrics for Droppy's shelf and a pop-out window.
@MainActor
public final class BetterLyricsDroplet: NSObject, ObservableObject, Droplet {
    public nonisolated static let id: DropletID = "better-lyrics"

    static let widgetID: ShelfWidgetID = "better-lyrics"
    static let togglePopOutShortcutID = "toggle-popout"
    static let toggleMiniPlayerShortcutID = "toggle-miniplayer"

    private static let holdShelfPrefKey = "holdShelfWhilePlaying"
    private static let lyricFontWeightPrefKey = "lyricFontWeight"
    private static let bgLyricFontScalePrefKey = "bgLyricFontScale"
    private static let backingVocalRevealPrefKey = "backingVocalReveal"

    private static let translationsEnabledPrefKey = "translations.enabled"
    private static let translationsLanguagePrefKey = "translations.language"
    private static let translationsFontScalePrefKey = "translations.fontScale"
    private static let translationsFontWeightPrefKey = "translations.fontWeight"
    private static let popOutLyricFontSizePrefKey = "popOutLyricFontSize"
    private static let miniPlayerLyricFontSizePrefKey = "miniPlayerLyricFontSize"
    private static let popOutFloatPrefKey = "popOutAlwaysOnTop"
    static let popOutWasOpenPrefKey = "popout.wasOpen"
    static let popOutFramePrefKey = "popout.frame"
    private static let droppyThinTimelinePrefKey = "mediaWidgetThinTimeline" as CFString
    private static let droppyCircularHoverPrefKey = "mediaControlsCircularHover" as CFString
    private static let droppySkipSecondsPrefKey = "mediaControlsSkipSeconds" as CFString
    private static let droppyMotionArtworkPrefKey = "liquidPlayerMotionArtwork" as CFString
    private static let droppyWordByWordPrefKey = "wordByWordLyrics" as CFString
    private static let droppyLiveAudioVisualizerPrefKey = "liveAudioVisualizer" as CFString
    private static let droppyAppleMusicAutomixPrefKey = "enableAppleMusicAutomixIndicator" as CFString

    private static let dotsDot1SizePrefKey = "instrumentalDots.dot1Size"
    private static let dotsDot2SizePrefKey = "instrumentalDots.dot2Size"
    private static let dotsDot3SizePrefKey = "instrumentalDots.dot3Size"
    private static let dotsSpacingPrefKey = "instrumentalDots.spacing"
    private static let dotsVerticalPaddingPrefKey = "instrumentalDots.verticalPadding"
    private static let dotsLeadingPaddingPrefKey = "instrumentalDots.leadingPadding"
    private static let dotsPulseSpeedPrefKey = "instrumentalDots.pulseSpeed"
    private static let dotsPulseIntensityPrefKey = "instrumentalDots.pulseIntensity"

    private static let wordWaveEnabledPrefKey = "wordWave.enabled"
    private static let wordWaveGlowIntensityPrefKey = "wordWave.glowIntensity"
    private static let wordWaveHeightPrefKey = "wordWave.height"
    private static let wordWaveScalePrefKey = "wordWave.scale"
    private static let wordWaveMinDurationPrefKey = "wordWave.minDuration"

    private static let miniPlayerFloatPrefKey = "miniPlayerAlwaysOnTop"
    private static let miniPlayerScalePrefKey = "miniPlayerScale"
    private static let miniPlayerStashSizePrefKey = "miniPlayer.stashSize"
    private static let miniPlayerBgSaturationPrefKey = "miniPlayer.bgSaturation"
    private static let miniPlayerBgDarknessPrefKey = "miniPlayer.bgDarkness"
    private static let miniPlayerRimIntensityPrefKey = "miniPlayer.rimIntensity"
    private static let miniPlayerLeftActionPrefKey = "miniPlayer.leftAction"
    private static let miniPlayerLeftAltActionPrefKey = "miniPlayer.leftAltAction"
    private static let miniPlayerRightActionPrefKey = "miniPlayer.rightAction"
    private static let miniPlayerRightAltActionPrefKey = "miniPlayer.rightAltAction"
    static let miniPlayerWasOpenPrefKey = "miniplayer.wasOpen"
    static let miniPlayerFramePrefKey = "miniplayer.frame"
    static let miniPlayerModePrefKey = "miniplayer.mode"

    var host: DropletHost?
    public let controller = LyricsController()
    private var popOutController: PopOutLyricsWindowController?
    private var miniPlayerController: MiniPlayerWindowController?
    private var prefObserver: AnyCancellable?
    private var hostDefaultsObserver: NSObjectProtocol?
    private var powerStateObserver: AnyCancellable?
    private static let lowPowerActivationKey = "lowPower.activation"
    private var pendingPlaybackUpdate: Task<Void, Never>?
    private let layoutInvalidationSubject = PassthroughSubject<ShelfWidgetID, Never>()

    /// Manual per-session shelf pin toggled from the widget header or context menu.
    @Published var isShelfPinned = false
    /// Published mirror of pop-out window visibility for SwiftUI header & Settings buttons.
    @Published public private(set) var isPopOutOpen = false
    /// Published mirror of Mini Player enabled state for Settings & shelf controls.
    @Published public private(set) var isMiniPlayerOpen = false
    /// True when the paired shelf widget should collapse to near-zero width (no lyrics available).
    @Published public private(set) var isShelfCollapsed = false
    /// Mirrors Droppy's own "Thinner progress bar" setting (`mediaWidgetThinTimeline`).
    @Published public private(set) var useThinProgressBar = false
    /// Mirrors Droppy's "Round button highlights" setting (`mediaControlsCircularHover`).
    @Published public private(set) var useRoundHighlights = false
    /// Mirrors Droppy's "Skip 10 seconds" setting (`mediaControlsSkipSeconds`).
    @Published public private(set) var skipTenSeconds = false
    /// Mirrors Droppy's "Moving album art" setting (`liquidPlayerMotionArtwork`).
    @Published public private(set) var animatedAlbumArtEnabled = true
    /// Mirrors Droppy's "Word-by-word lyrics" setting (`wordByWordLyrics`).
    @Published public private(set) var wordByWordLyrics = true
    /// Mirrors Droppy's "React to live audio" setting (`liveAudioVisualizer`).
    @Published public private(set) var liveAudioVisualizer = true
    /// Mirrors Droppy's "Apple Music Automix animation" setting (`enableAppleMusicAutomixIndicator`).
    @Published public private(set) var appleMusicAutomixEnabled = true
    /// Active tab in Better Lyrics' Settings pane (supports deep-linking directly from Mini Player).
    @Published var selectedSettingsTab: BetterLyricsSettingsTab? = .general
    @Published private(set) var isLowPowerModeActive = false

    // MARK: - Lifecycle

    public func activate(host: DropletHost) throws {
        self.host = host
        controller.song.lyricFontWeight = lyricFontWeight
        controller.song.bgLyricFontScale = bgLyricFontScale
        controller.song.revealsBackingVocals = revealsBackingVocals
        controller.song.translationConfig = translationConfig
        controller.song.instrumentalDotsConfig = instrumentalDotsConfig
        controller.song.wordWaveConfig = wordWaveConfig
        syncDroppyHostPreferences()
        syncLowPowerOptions()
        let notifications = NotificationCenter.default
        powerStateObserver = notifications.publisher(for: .NSProcessInfoPowerStateDidChange)
            .merge(with: notifications.publisher(for: Notification.Name("LowBatteryModeDidChange")))
            .map { _ in () }
            .receive(on: DispatchQueue.main)
            .sink { [weak self] in self?.syncLowPowerOptions() }

        let popOut = PopOutLyricsWindowController(droplet: self)
        self.popOutController = popOut
        let miniPlayer = MiniPlayerWindowController(droplet: self)
        self.miniPlayerController = miniPlayer

        controller.onDiscreteStateChange = { [weak self] in
            // A cached lookup can finish during onAppear. Do not resize any surface
            // inside the host's current constraint pass, or for intermediate states.
            guard let self, self.pendingPlaybackUpdate == nil else { return }
            self.pendingPlaybackUpdate = Task { @MainActor [weak self] in
                guard !Task.isCancelled, let self, self.host != nil else { return }
                self.pendingPlaybackUpdate = nil
                self.updateShelfCollapseState()
                self.miniPlayerController?.handlePlaybackStateChanged()
            }
        }
        controller.attach(host: host, owner: self)

        hostDefaultsObserver = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.syncDroppyHostPreferences()
                if self.lowPowerActivation == .followDroppy { self.syncLowPowerOptions() }
            }
        }

        prefObserver = host.preferences.didChange.sink { [weak self] key in
            guard let self else { return }
            if key == Self.popOutFramePrefKey
                || key == Self.popOutWasOpenPrefKey
                || key == Self.miniPlayerFramePrefKey
                || key == Self.miniPlayerWasOpenPrefKey
                || key == Self.miniPlayerModePrefKey {
                return
            }
            if key.hasPrefix("lowPower.") {
                self.syncLowPowerOptions()
                self.objectWillChange.send()
                return
            }
            if key == Self.lyricFontWeightPrefKey {
                self.controller.song.lyricFontWeight = self.lyricFontWeight
                self.objectWillChange.send()
                return
            }
            if key == Self.bgLyricFontScalePrefKey {
                self.controller.song.bgLyricFontScale = self.bgLyricFontScale
                self.objectWillChange.send()
                return
            }
            if key == Self.backingVocalRevealPrefKey {
                self.controller.song.revealsBackingVocals = self.revealsBackingVocals
                self.objectWillChange.send()
                return
            }
            if key.hasPrefix("translations.") {
                self.controller.song.translationConfig = self.translationConfig
                if key == Self.translationsEnabledPrefKey || key == Self.translationsLanguagePrefKey {
                    self.controller.translationSettingsDidChange()
                }
                self.objectWillChange.send()
                return
            }
            if key == Self.popOutLyricFontSizePrefKey || key == Self.miniPlayerLyricFontSizePrefKey {
                self.objectWillChange.send()
                return
            }
            if key.hasPrefix("instrumentalDots.") {
                self.controller.song.instrumentalDotsConfig = self.instrumentalDotsConfig
                self.objectWillChange.send()
                return
            }
            if key.hasPrefix("wordWave.") {
                self.controller.song.wordWaveConfig = self.wordWaveConfig
                self.objectWillChange.send()
                return
            }
            if key == Self.popOutFloatPrefKey {
                self.popOutController?.updateFloatingPreference(self.popOutAlwaysOnTop)
                self.objectWillChange.send()
                return
            }
            if key == Self.miniPlayerFloatPrefKey {
                self.miniPlayerController?.updateFloatingPreference(self.miniPlayerAlwaysOnTop)
                self.objectWillChange.send()
                return
            }
            if key == Self.miniPlayerStashSizePrefKey {
                self.miniPlayerController?.updateStashSizePreference(self.miniPlayerStashScale)
                self.objectWillChange.send()
                return
            }
            if key == Self.miniPlayerScalePrefKey {
                self.miniPlayerController?.updateScalePreference(self.miniPlayerScale)
                self.objectWillChange.send()
                return
            }
            if key == Self.miniPlayerLeftActionPrefKey
                || key == Self.miniPlayerLeftAltActionPrefKey
                || key == Self.miniPlayerRightActionPrefKey
                || key == Self.miniPlayerRightAltActionPrefKey
                || key == Self.miniPlayerBgSaturationPrefKey
                || key == Self.miniPlayerBgDarknessPrefKey
                || key == Self.miniPlayerRimIntensityPrefKey {
                self.objectWillChange.send()
                return
            }
            self.controller.preferencesDidChange()
            self.objectWillChange.send()
        }

        host.shortcuts.register(
            id: Self.togglePopOutShortcutID,
            title: "Toggle Better Lyrics window",
            defaultShortcut: nil
        ) { [weak self] in
            self?.togglePopOutWindow()
        }

        host.shortcuts.register(
            id: Self.toggleMiniPlayerShortcutID,
            title: "Toggle Better Lyrics mini player",
            defaultShortcut: nil
        ) { [weak self] in
            self?.toggleMiniPlayer()
        }

        if host.preferences.value(forKey: Self.popOutWasOpenPrefKey, default: false) {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.host != nil else { return }
                self.popOutController?.open(makeKey: false)
            }
        }

        if host.preferences.value(forKey: Self.miniPlayerWasOpenPrefKey, default: false) {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.host != nil else { return }
                self.miniPlayerController?.open(makeKey: false)
            }
        }

        host.log.info("Better Lyrics activated")
    }

    public func deactivate() {
        pendingPlaybackUpdate?.cancel()
        pendingPlaybackUpdate = nil
        prefObserver?.cancel()
        prefObserver = nil
        if let hostDefaultsObserver {
            NotificationCenter.default.removeObserver(hostDefaultsObserver)
            self.hostDefaultsObserver = nil
        }
        powerStateObserver?.cancel()
        powerStateObserver = nil
        // Preserve `popout.wasOpen` & `miniplayer.wasOpen` on shutdown so windows restore on relaunch.
        popOutController?.teardownForDeactivate()
        popOutController = nil
        miniPlayerController?.teardownForDeactivate()
        miniPlayerController = nil
        controller.onDiscreteStateChange = nil
        controller.detach()
        LiveAudioSpectrumTap.shared.forceStopAll()
        isShelfPinned = false
        isPopOutOpen = false
        isMiniPlayerOpen = false
        isShelfCollapsed = false
        isLowPowerModeActive = false
        controller.song.lowPowerOptions = []
        host = nil
    }

    var lowPowerActivation: LowPowerActivation {
        let raw = host?.preferences.value(forKey: Self.lowPowerActivationKey, default: LowPowerActivation.followDroppy.rawValue)
        return raw.flatMap(LowPowerActivation.init(rawValue:)) ?? .followDroppy
    }

    func setLowPowerActivation(_ activation: LowPowerActivation) {
        host?.preferences.setValue(activation.rawValue, forKey: Self.lowPowerActivationKey)
    }

    private func syncLowPowerOptions() {
        guard host != nil else { return }
        let active: Bool = switch lowPowerActivation {
        case .always: true
        case .never: false
        case .followDroppy: LowPowerActivation.isDroppyLowBatteryModeActive(macOSLowPower: ProcessInfo.processInfo.isLowPowerModeEnabled)
        case .followMacOS: ProcessInfo.processInfo.isLowPowerModeEnabled
        }
        let options: Set<LowPowerOption> = active ? Set(LowPowerOption.allCases.filter { isLowPowerOptionEnabled($0) }) : []
        let wasStill = controller.song.lowPowerOptions.contains(.staticArtwork)
        if controller.song.lowPowerOptions != options { controller.song.lowPowerOptions = options }
        if wasStill && !options.contains(.staticArtwork) {
            controller.animatedArtworkPreferenceDidChange(enabled: animatedAlbumArtEnabled)
        }
        if isLowPowerModeActive != active { isLowPowerModeActive = active }
    }

    private func isLowPowerOptionEnabled(_ option: LowPowerOption) -> Bool {
        host?.preferences.value(forKey: option.preferenceKey, default: true) ?? true
    }

    func lowPowerOptionBinding(_ option: LowPowerOption) -> Binding<Bool> {
        Binding(
            get: { self.isLowPowerOptionEnabled(option) },
            set: { value in
                self.host?.preferences.setValue(value, forKey: option.preferenceKey)
            }
        )
    }

    private func updateShelfCollapseState() {
        guard controller.hasCompletedInitialPoll else { return }
        let song = controller.song
        let nextCollapsed: Bool
        if !song.hasTrack {
            nextCollapsed = true
        } else {
            switch song.lyrics {
            case .loaded:
                nextCollapsed = false
            case .unavailable:
                nextCollapsed = true
            case .idle, .loading:
                // Hold the previous collapse state while fetching the next track so switching between
                // two songs with lyrics never bounces closed and open.
                nextCollapsed = isShelfCollapsed
            }
        }
        guard nextCollapsed != isShelfCollapsed else { return }
        isShelfCollapsed = nextCollapsed
        layoutInvalidationSubject.send(Self.widgetID)
    }

    private var currentTraits: ShelfWidgetLayoutTraits {
        if isShelfCollapsed {
            return ShelfWidgetLayoutTraits(
                single: ShelfWidgetModeSize(width: 420, contentHeight: 160),
                // Collapses to Droppy's 1 pt minimum valid split width with near-zero row weight
                // so neighboring widgets (e.g. Now Playing) take full width while Better Lyrics
                // stays mounted and selectable in the shelf editor.
                split: ShelfWidgetModeSize(width: 1, contentHeight: 116),
                splitMinimumWidth: 1,
                pairWeight: 0.001,
                header: .standard
            )
        }
        return ShelfWidgetLayoutTraits(
            // Matches Droppy's Now Playing widget height:
            // - Solo: 160pt content (+ 32pt wrapped shell chrome = 192pt total, matching Solo Now Playing;
            //   34pt wrapped header + 10pt section spacing + 116pt lyrics stage).
            // - Split: 116pt content (+ 59.5pt grouped notch chrome ≈ 176pt total, matching Paired Now Playing;
            //   header hidden via `hidesHeaderWhenPaired: true` so lyrics fill all 116pt).
            single: ShelfWidgetModeSize(width: 420, contentHeight: 160),
            split: ShelfWidgetModeSize(width: 240, contentHeight: 116),
            header: .standard
        )
    }

    // MARK: - Actions

    func closeMiniPlayer() { miniPlayerController?.close() }
    func closePopOut() { popOutController?.close() }

    public func togglePopOutWindow() {
        popOutController?.toggle()
    }

    func popOutVisibilityDidChange() {
        let open = popOutController?.isOpen ?? false
        if isPopOutOpen != open {
            isPopOutOpen = open
        }
        objectWillChange.send()
    }

    public func toggleMiniPlayer() {
        miniPlayerController?.toggle()
    }

    func miniPlayerVisibilityDidChange() {
        let open = miniPlayerController?.isOpen ?? false
        if isMiniPlayerOpen != open {
            isMiniPlayerOpen = open
        }
        objectWillChange.send()
    }

    func toggleShelfPin() {
        isShelfPinned.toggle()
        controller.updatePollingAndShelfHold()
    }

    func shouldHoldShelfOpen(isPlaying: Bool) -> Bool {
        if isShelfPinned { return true }
        return holdShelfWhilePlaying && isPlaying
    }

    func openSettings(tab: BetterLyricsSettingsTab? = nil) {
        selectedSettingsTab = tab ?? .general
        _ = host?.workspace.openSettings()
    }

    func openShortcuts() {
        _ = host?.workspace.openShortcuts()
    }

    func openAutomationSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation") {
            _ = host?.workspace.open(url)
        }
    }

    func openURL(_ url: URL) {
        _ = host?.workspace.open(url)
    }

    // MARK: - Preferences

    private func syncDroppyHostPreferences() {
        let thin = Self.readDroppyBoolPreference(Self.droppyThinTimelinePrefKey, default: false)
        if useThinProgressBar != thin {
            useThinProgressBar = thin
        }

        let roundHighlights = Self.readDroppyBoolPreference(Self.droppyCircularHoverPrefKey, default: false)
        if useRoundHighlights != roundHighlights {
            useRoundHighlights = roundHighlights
        }

        let skip10 = Self.readDroppyBoolPreference(Self.droppySkipSecondsPrefKey, default: false)
        if skipTenSeconds != skip10 {
            skipTenSeconds = skip10
        }

        let motionArt = Self.readDroppyBoolPreference(Self.droppyMotionArtworkPrefKey, default: true)
        let motionArtChanged = animatedAlbumArtEnabled != motionArt || controller.song.animatedArtworkEnabled != motionArt
        if animatedAlbumArtEnabled != motionArt {
            animatedAlbumArtEnabled = motionArt
        }
        if controller.song.animatedArtworkEnabled != motionArt {
            controller.song.animatedArtworkEnabled = motionArt
        }
        if motionArtChanged {
            controller.animatedArtworkPreferenceDidChange(enabled: motionArt)
        }

        let wordByWord = Self.readDroppyBoolPreference(Self.droppyWordByWordPrefKey, default: true)
        if wordByWordLyrics != wordByWord {
            wordByWordLyrics = wordByWord
        }
        if controller.song.wordByWordEnabled != wordByWord {
            controller.song.wordByWordEnabled = wordByWord
        }

        let liveAudio = Self.readDroppyBoolPreference(Self.droppyLiveAudioVisualizerPrefKey, default: true)
        if liveAudioVisualizer != liveAudio {
            liveAudioVisualizer = liveAudio
        }
        if controller.song.liveAudioVisualizerEnabled != liveAudio {
            controller.song.liveAudioVisualizerEnabled = liveAudio
        }

        let automix = Self.readDroppyBoolPreference(Self.droppyAppleMusicAutomixPrefKey, default: true)
        let automixChanged = appleMusicAutomixEnabled != automix || controller.song.appleMusicAutomixEnabled != automix
        if appleMusicAutomixEnabled != automix {
            appleMusicAutomixEnabled = automix
        }
        if controller.song.appleMusicAutomixEnabled != automix {
            controller.song.appleMusicAutomixEnabled = automix
        }
        if automixChanged {
            controller.automixPreferenceDidChange()
        }
    }

    private static func readDroppyBoolPreference(_ key: CFString, default defaultValue: Bool) -> Bool {
        guard let raw = CFPreferencesCopyAppValue(key, kCFPreferencesCurrentApplication) else {
            return defaultValue
        }
        return (raw as? NSNumber)?.boolValue ?? defaultValue
    }

    var lyricFontWeight: LyricFontWeightOption {
        let raw = host?.preferences.value(forKey: Self.lyricFontWeightPrefKey, default: LyricFontWeightOption.bold.rawValue)
            ?? LyricFontWeightOption.bold.rawValue
        return LyricFontWeightOption(rawValue: raw) ?? .bold
    }

    var lyricFontWeightBinding: Binding<LyricFontWeightOption> {
        Binding(
            get: { self.lyricFontWeight },
            set: { self.host?.preferences.setValue($0.rawValue, forKey: Self.lyricFontWeightPrefKey) }
        )
    }

    var translationConfig: LyricsTranslationConfig {
        var cfg = LyricsTranslationConfig()
        cfg.enabled = host?.preferences.value(forKey: Self.translationsEnabledPrefKey, default: true) ?? true
        let langRaw = host?.preferences.value(forKey: Self.translationsLanguagePrefKey, default: LyricsTranslationLanguage.system.rawValue)
            ?? LyricsTranslationLanguage.system.rawValue
        cfg.targetLanguage = LyricsTranslationLanguage(rawValue: langRaw) ?? .system
        let rawScale = host?.preferences.value(forKey: Self.translationsFontScalePrefKey, default: 0.65) ?? 0.65
        cfg.fontScale = CGFloat(min(1.00, max(0.50, rawScale)))
        let weightRaw = host?.preferences.value(forKey: Self.translationsFontWeightPrefKey, default: LyricFontWeightOption.medium.rawValue)
            ?? LyricFontWeightOption.medium.rawValue
        cfg.fontWeight = LyricFontWeightOption(rawValue: weightRaw) ?? .medium
        return cfg
    }

    var translationsEnabledBinding: Binding<Bool> {
        Binding(
            get: { self.translationConfig.enabled },
            set: { self.host?.preferences.setValue($0, forKey: Self.translationsEnabledPrefKey) }
        )
    }

    var translationLanguageBinding: Binding<LyricsTranslationLanguage> {
        Binding(
            get: { self.translationConfig.targetLanguage },
            set: { self.host?.preferences.setValue($0.rawValue, forKey: Self.translationsLanguagePrefKey) }
        )
    }

    var translationFontScalePercentBinding: Binding<Double> {
        Binding(
            get: { Double(self.translationConfig.fontScale * 100.0).rounded() },
            set: { newPct in
                let clamped = min(100.0, max(50.0, newPct.rounded())) / 100.0
                self.host?.preferences.setValue(clamped, forKey: Self.translationsFontScalePrefKey)
            }
        )
    }

    var translationFontWeightBinding: Binding<LyricFontWeightOption> {
        Binding(
            get: { self.translationConfig.fontWeight },
            set: { self.host?.preferences.setValue($0.rawValue, forKey: Self.translationsFontWeightPrefKey) }
        )
    }

    func restoreTranslations() {
        clearPreferences([
            Self.translationsEnabledPrefKey,
            Self.translationsLanguagePrefKey,
            Self.translationsFontScalePrefKey,
            Self.translationsFontWeightPrefKey
        ])
    }

    /// Clear only the selected group so that defaults continue to follow the renderer.
    func restoreWordEffects() {
        clearPreferences([
            Self.wordWaveEnabledPrefKey, Self.wordWaveGlowIntensityPrefKey, Self.wordWaveHeightPrefKey,
            Self.wordWaveScalePrefKey, Self.wordWaveMinDurationPrefKey
        ])
    }

    func restoreInstrumentalDots() {
        clearPreferences([
            Self.dotsDot1SizePrefKey, Self.dotsDot2SizePrefKey, Self.dotsDot3SizePrefKey,
            Self.dotsSpacingPrefKey, Self.dotsVerticalPaddingPrefKey, Self.dotsLeadingPaddingPrefKey,
            Self.dotsPulseSpeedPrefKey, Self.dotsPulseIntensityPrefKey
        ])
    }

    private func clearPreferences(_ keys: [String]) {
        guard let preferences = host?.preferences else { return }
        for key in keys where preferences.hasValue(forKey: key) {
            preferences.setValue(nil as Double?, forKey: key)
        }
    }

    var revealsBackingVocals: Bool {
        host?.preferences.value(forKey: Self.backingVocalRevealPrefKey, default: false) ?? false
    }

    var backingVocalRevealBinding: Binding<Bool> {
        Binding(
            get: { self.revealsBackingVocals },
            set: { self.host?.preferences.setValue($0, forKey: Self.backingVocalRevealPrefKey) }
        )
    }

    /// Relative scale for smaller background vocal lyrics (`0.50 ... 1.00`, default `0.65`).
    var bgLyricFontScale: CGFloat {
        let raw = host?.preferences.value(forKey: Self.bgLyricFontScalePrefKey, default: 0.65) ?? 0.65
        return CGFloat(min(1.00, max(0.50, raw)))
    }

    var bgLyricFontScalePercentBinding: Binding<Double> {
        Binding(
            get: { Double(self.bgLyricFontScale * 100.0).rounded() },
            set: { newPct in
                let clamped = min(100.0, max(50.0, newPct.rounded())) / 100.0
                self.host?.preferences.setValue(clamped, forKey: Self.bgLyricFontScalePrefKey)
            }
        )
    }

    var popOutLyricFontSize: CGFloat {
        let raw = host?.preferences.value(forKey: Self.popOutLyricFontSizePrefKey, default: Double(LyricsLayout.fontSize))
            ?? Double(LyricsLayout.fontSize)
        return CGFloat(min(32.0, max(12.0, raw.rounded())))
    }

    var popOutLyricFontSizeSliderBinding: Binding<Double> {
        Binding(
            get: { Double(self.popOutLyricFontSize) },
            set: { newVal in
                let clamped = min(32.0, max(12.0, newVal.rounded()))
                self.host?.preferences.setValue(clamped, forKey: Self.popOutLyricFontSizePrefKey)
            }
        )
    }

    var miniPlayerLyricFontSize: CGFloat {
        let raw = host?.preferences.value(forKey: Self.miniPlayerLyricFontSizePrefKey, default: 29.0) ?? 29.0
        return CGFloat(min(32.0, max(12.0, raw.rounded())))
    }

    var miniPlayerLyricFontSizeSliderBinding: Binding<Double> {
        Binding(
            get: { Double(self.miniPlayerLyricFontSize) },
            set: { newVal in
                let clamped = min(32.0, max(12.0, newVal.rounded()))
                self.host?.preferences.setValue(clamped, forKey: Self.miniPlayerLyricFontSizePrefKey)
            }
        )
    }

    var instrumentalDotsConfig: InstrumentalDotsConfig {
        var cfg = InstrumentalDotsConfig()
        cfg.dot1Size = CGFloat(min(16.0, max(4.0, host?.preferences.value(forKey: Self.dotsDot1SizePrefKey, default: 13.0) ?? 13.0)))
        cfg.dot2Size = CGFloat(min(16.0, max(4.0, host?.preferences.value(forKey: Self.dotsDot2SizePrefKey, default: 13.0) ?? 13.0)))
        cfg.dot3Size = CGFloat(min(16.0, max(4.0, host?.preferences.value(forKey: Self.dotsDot3SizePrefKey, default: 13.0) ?? 13.0)))
        cfg.spacing = CGFloat(min(18.0, max(2.0, host?.preferences.value(forKey: Self.dotsSpacingPrefKey, default: 7.0) ?? 7.0)))
        cfg.verticalPadding = CGFloat(min(28.0, max(0.0, host?.preferences.value(forKey: Self.dotsVerticalPaddingPrefKey, default: 6.0) ?? 6.0)))
        cfg.leadingPadding = CGFloat(min(24.0, max(0.0, host?.preferences.value(forKey: Self.dotsLeadingPaddingPrefKey, default: 0.0) ?? 0.0)))
        cfg.pulseSpeed = min(3.0, max(0.2, host?.preferences.value(forKey: Self.dotsPulseSpeedPrefKey, default: 0.3) ?? 0.3))
        cfg.pulseIntensity = min(0.50, max(0.0, host?.preferences.value(forKey: Self.dotsPulseIntensityPrefKey, default: 0.10) ?? 0.10))
        return cfg
    }

    var dotsDot1SizeBinding: Binding<Double> {
        Binding(
            get: { Double(self.instrumentalDotsConfig.dot1Size) },
            set: { self.host?.preferences.setValue(min(16.0, max(4.0, ($0 * 2).rounded() / 2)), forKey: Self.dotsDot1SizePrefKey) }
        )
    }

    var dotsDot2SizeBinding: Binding<Double> {
        Binding(
            get: { Double(self.instrumentalDotsConfig.dot2Size) },
            set: { self.host?.preferences.setValue(min(16.0, max(4.0, ($0 * 2).rounded() / 2)), forKey: Self.dotsDot2SizePrefKey) }
        )
    }

    var dotsDot3SizeBinding: Binding<Double> {
        Binding(
            get: { Double(self.instrumentalDotsConfig.dot3Size) },
            set: { self.host?.preferences.setValue(min(16.0, max(4.0, ($0 * 2).rounded() / 2)), forKey: Self.dotsDot3SizePrefKey) }
        )
    }

    var dotsSpacingBinding: Binding<Double> {
        Binding(
            get: { Double(self.instrumentalDotsConfig.spacing) },
            set: { self.host?.preferences.setValue(min(18.0, max(2.0, ($0 * 2).rounded() / 2)), forKey: Self.dotsSpacingPrefKey) }
        )
    }

    var dotsVerticalPaddingBinding: Binding<Double> {
        Binding(
            get: { Double(self.instrumentalDotsConfig.verticalPadding) },
            set: { self.host?.preferences.setValue(min(28.0, max(0.0, $0.rounded())), forKey: Self.dotsVerticalPaddingPrefKey) }
        )
    }

    var dotsLeadingPaddingBinding: Binding<Double> {
        Binding(
            get: { Double(self.instrumentalDotsConfig.leadingPadding) },
            set: { self.host?.preferences.setValue(min(24.0, max(0.0, $0.rounded())), forKey: Self.dotsLeadingPaddingPrefKey) }
        )
    }

    var dotsPulseSpeedBinding: Binding<Double> {
        Binding(
            get: { self.instrumentalDotsConfig.pulseSpeed },
            set: { self.host?.preferences.setValue(min(3.0, max(0.2, ($0 * 10).rounded() / 10)), forKey: Self.dotsPulseSpeedPrefKey) }
        )
    }

    var dotsPulseIntensityPercentBinding: Binding<Double> {
        Binding(
            get: { (self.instrumentalDotsConfig.pulseIntensity * 100.0).rounded() },
            set: { self.host?.preferences.setValue(min(50.0, max(0.0, $0.rounded())) / 100.0, forKey: Self.dotsPulseIntensityPrefKey) }
        )
    }

    var wordWaveConfig: LyricWordWaveConfig {
        var cfg = LyricWordWaveConfig()
        cfg.enabled = host?.preferences.value(forKey: Self.wordWaveEnabledPrefKey, default: true) ?? true
        cfg.glowIntensity = min(LyricWordWaveConfig.maxGlow, max(0.0, host?.preferences.value(forKey: Self.wordWaveGlowIntensityPrefKey, default: 0.55) ?? 0.55))
        cfg.waveHeight = CGFloat(min(8.0, max(0.0, host?.preferences.value(forKey: Self.wordWaveHeightPrefKey, default: 3.0) ?? 3.0)))
        cfg.waveScale = CGFloat(min(0.12, max(0.0, host?.preferences.value(forKey: Self.wordWaveScalePrefKey, default: 0.12) ?? 0.12)))
        cfg.minDuration = min(2.0, max(0.5, host?.preferences.value(forKey: Self.wordWaveMinDurationPrefKey, default: 1.0) ?? 1.0))
        return cfg
    }

    var wordWaveEnabledBinding: Binding<Bool> {
        Binding(
            get: { self.wordWaveConfig.enabled },
            set: { self.host?.preferences.setValue($0, forKey: Self.wordWaveEnabledPrefKey) }
        )
    }

    var wordWaveGlowIntensityPercentBinding: Binding<Double> {
        Binding(
            get: { (self.wordWaveConfig.glowIntensity * 100.0).rounded() },
            set: { self.host?.preferences.setValue(min(LyricWordWaveConfig.maxGlow * 100, max(0.0, $0.rounded())) / 100.0, forKey: Self.wordWaveGlowIntensityPrefKey) }
        )
    }

    var wordWaveHeightBinding: Binding<Double> {
        Binding(
            get: { Double(self.wordWaveConfig.waveHeight) },
            set: { self.host?.preferences.setValue(min(8.0, max(0.0, ($0 * 2).rounded() / 2)), forKey: Self.wordWaveHeightPrefKey) }
        )
    }

    var wordWaveScalePercentBinding: Binding<Double> {
        Binding(
            get: { Double(self.wordWaveConfig.waveScale * 100.0).rounded() },
            set: { self.host?.preferences.setValue(min(12.0, max(0.0, $0.rounded())) / 100.0, forKey: Self.wordWaveScalePrefKey) }
        )
    }

    var wordWaveMinDurationBinding: Binding<Double> {
        Binding(
            get: { self.wordWaveConfig.minDuration },
            set: { self.host?.preferences.setValue(min(2.0, max(0.5, ($0 * 10).rounded() / 10)), forKey: Self.wordWaveMinDurationPrefKey) }
        )
    }

    var holdShelfWhilePlaying: Bool {
        host?.preferences.value(forKey: Self.holdShelfPrefKey, default: false) ?? false
    }

    var holdShelfWhilePlayingBinding: Binding<Bool> {
        Binding(
            get: { self.holdShelfWhilePlaying },
            set: { self.host?.preferences.setValue($0, forKey: Self.holdShelfPrefKey) }
        )
    }

    var popOutAlwaysOnTop: Bool {
        host?.preferences.value(forKey: Self.popOutFloatPrefKey, default: true) ?? true
    }

    var popOutAlwaysOnTopBinding: Binding<Bool> {
        Binding(
            get: { self.popOutAlwaysOnTop },
            set: { self.host?.preferences.setValue($0, forKey: Self.popOutFloatPrefKey) }
        )
    }

    var miniPlayerAlwaysOnTop: Bool {
        host?.preferences.value(forKey: Self.miniPlayerFloatPrefKey, default: true) ?? true
    }

    var miniPlayerAlwaysOnTopBinding: Binding<Bool> {
        Binding(
            get: { self.miniPlayerAlwaysOnTop },
            set: { self.host?.preferences.setValue($0, forKey: Self.miniPlayerFloatPrefKey) }
        )
    }

    /// Overall Mini Player scale multiplier (`0.75 ... 1.35`, default `1.05`).
    var miniPlayerStashScale: CGFloat {
        let size = host?.preferences.value(forKey: Self.miniPlayerStashSizePrefKey, default: 1.0) ?? 1.0
        return min(1.4, max(0.7, size))
    }

    var miniPlayerStashSizePercentBinding: Binding<Double> {
        Binding(
            get: { (self.miniPlayerStashScale * 100).rounded() },
            set: { self.host?.preferences.setValue(min(1.4, max(0.7, $0 / 100)), forKey: Self.miniPlayerStashSizePrefKey) }
        )
    }

    var miniPlayerScale: CGFloat {
        let raw = host?.preferences.value(forKey: Self.miniPlayerScalePrefKey, default: 1.10) ?? 1.10
        return CGFloat(min(1.35, max(0.75, raw)))
    }

    var miniPlayerScalePercentBinding: Binding<Double> {
        Binding(
            get: { Double(self.miniPlayerScale * 100.0).rounded() },
            set: { newPct in
                let clamped = min(135.0, max(75.0, newPct)) / 100.0
                self.host?.preferences.setValue(clamped, forKey: Self.miniPlayerScalePrefKey)
            }
        )
    }

    /// Saturation multiplier for the Mini Player's waveform-color Expanded background (`0.0 ... 1.80`, default `0.75`).
    var miniPlayerBgSaturation: Double {
        let raw = host?.preferences.value(forKey: Self.miniPlayerBgSaturationPrefKey, default: 0.75) ?? 0.75
        return min(1.80, max(0.0, raw))
    }

    var miniPlayerBgSaturationPercentBinding: Binding<Double> {
        Binding(
            get: { (self.miniPlayerBgSaturation * 100.0).rounded() },
            set: { newPct in
                let clamped = min(180.0, max(0.0, newPct.rounded())) / 100.0
                self.host?.preferences.setValue(clamped, forKey: Self.miniPlayerBgSaturationPrefKey)
            }
        )
    }

    /// Darkness factor for the Mini Player's waveform-color Expanded background (`0.0 ... 0.90`, default `0.0`).
    var miniPlayerBgDarkness: Double {
        let raw = host?.preferences.value(forKey: Self.miniPlayerBgDarknessPrefKey, default: 0.0) ?? 0.0
        return min(0.90, max(0.0, raw))
    }

    var miniPlayerBgDarknessPercentBinding: Binding<Double> {
        Binding(
            get: { (self.miniPlayerBgDarkness * 100.0).rounded() },
            set: { newPct in
                let clamped = min(90.0, max(0.0, newPct.rounded())) / 100.0
                self.host?.preferences.setValue(clamped, forKey: Self.miniPlayerBgDarknessPrefKey)
            }
        )
    }

    /// Opacity intensity for the Expanded Mini Player's top-lit rim highlight (`0.0 ... 1.0`, default `0.40`).
    var miniPlayerRimIntensity: Double {
        let raw = host?.preferences.value(forKey: Self.miniPlayerRimIntensityPrefKey, default: 0.40) ?? 0.40
        return min(1.0, max(0.0, raw))
    }

    var miniPlayerRimIntensityPercentBinding: Binding<Double> {
        Binding(
            get: { (self.miniPlayerRimIntensity * 100.0).rounded() },
            set: { newPct in
                let clamped = min(100.0, max(0.0, newPct.rounded())) / 100.0
                self.host?.preferences.setValue(clamped, forKey: Self.miniPlayerRimIntensityPrefKey)
            }
        )
    }

    @MainActor
    private enum MiniPlayerSideSlot {
        case left
        case right
        case leftAlt
        case rightAlt

        var preferenceKey: String {
            switch self {
            case .left: BetterLyricsDroplet.miniPlayerLeftActionPrefKey
            case .right: BetterLyricsDroplet.miniPlayerRightActionPrefKey
            case .leftAlt: BetterLyricsDroplet.miniPlayerLeftAltActionPrefKey
            case .rightAlt: BetterLyricsDroplet.miniPlayerRightAltActionPrefKey
            }
        }

        var defaultAction: MiniPlayerSideAction {
            switch self {
            case .left: .favorite
            case .right: .lyrics
            case .leftAlt: .upNext
            case .rightAlt: .none
            }
        }

        /// Checks the sibling slot in the same row first (left ↔ right), then the same side's
        /// alternate/primary slot, then the remaining slot.
        var swapSearchOrder: [MiniPlayerSideSlot] {
            switch self {
            case .left: [.right, .leftAlt, .rightAlt]
            case .right: [.left, .rightAlt, .leftAlt]
            case .leftAlt: [.rightAlt, .left, .right]
            case .rightAlt: [.leftAlt, .right, .left]
            }
        }
    }

    private func miniPlayerSideAction(for slot: MiniPlayerSideSlot) -> MiniPlayerSideAction {
        let raw = host?.preferences.value(forKey: slot.preferenceKey, default: slot.defaultAction.rawValue)
            ?? slot.defaultAction.rawValue
        return MiniPlayerSideAction(rawValue: raw) ?? slot.defaultAction
    }

    private func setMiniPlayerSideAction(_ newAction: MiniPlayerSideAction, for slot: MiniPlayerSideSlot) {
        let oldAction = miniPlayerSideAction(for: slot)
        guard newAction != oldAction else { return }
        if newAction != .none,
           let conflictingSlot = slot.swapSearchOrder.first(where: { miniPlayerSideAction(for: $0) == newAction }) {
            host?.preferences.setValue(oldAction.rawValue, forKey: conflictingSlot.preferenceKey)
        }
        host?.preferences.setValue(newAction.rawValue, forKey: slot.preferenceKey)
    }

    var miniPlayerLeftAction: MiniPlayerSideAction {
        miniPlayerSideAction(for: .left)
    }

    var miniPlayerLeftActionBinding: Binding<MiniPlayerSideAction> {
        Binding(
            get: { self.miniPlayerLeftAction },
            set: { self.setMiniPlayerSideAction($0, for: .left) }
        )
    }

    var miniPlayerLeftAltAction: MiniPlayerSideAction {
        miniPlayerSideAction(for: .leftAlt)
    }

    var miniPlayerLeftAltActionBinding: Binding<MiniPlayerSideAction> {
        Binding(
            get: { self.miniPlayerLeftAltAction },
            set: { self.setMiniPlayerSideAction($0, for: .leftAlt) }
        )
    }

    var miniPlayerRightAction: MiniPlayerSideAction {
        miniPlayerSideAction(for: .right)
    }

    var miniPlayerRightActionBinding: Binding<MiniPlayerSideAction> {
        Binding(
            get: { self.miniPlayerRightAction },
            set: { self.setMiniPlayerSideAction($0, for: .right) }
        )
    }

    var miniPlayerRightAltAction: MiniPlayerSideAction {
        miniPlayerSideAction(for: .rightAlt)
    }

    var miniPlayerRightAltActionBinding: Binding<MiniPlayerSideAction> {
        Binding(
            get: { self.miniPlayerRightAltAction },
            set: { self.setMiniPlayerSideAction($0, for: .rightAlt) }
        )
    }

    func isSourceEnabled(_ source: MediaSourceApp) -> Bool {
        host?.preferences.value(forKey: source.preferenceKey, default: true) ?? true
    }

    func sourceEnabledBinding(for source: MediaSourceApp) -> Binding<Bool> {
        Binding(
            get: { self.isSourceEnabled(source) },
            set: { self.host?.preferences.setValue($0, forKey: source.preferenceKey) }
        )
    }
}

// MARK: - Shelf Widget

extension BetterLyricsDroplet: ShelfWidgetCompositionProviding, ShelfWidgetDynamicLayoutProviding {
    public var widgetDescriptors: [ShelfWidgetDescriptor] {
        [
            ShelfWidgetDescriptor(
                id: Self.widgetID,
                title: "Better Lyrics",
                systemImage: "quote.bubble",
                layoutTraits: currentTraits,
                searchKeywords: ["lyrics", "synced", "music", "karaoke", "better lyrics"]
            )
        ]
    }

    public func currentLayoutTraits(for id: ShelfWidgetID) -> ShelfWidgetLayoutTraits? {
        guard id == Self.widgetID else { return nil }
        return currentTraits
    }

    public var shelfWidgetLayoutInvalidationPublisher: AnyPublisher<ShelfWidgetID, Never> {
        layoutInvalidationSubject.eraseToAnyPublisher()
    }

    public func makeWidgetContent(_ id: ShelfWidgetID, layout: ShelfWidgetLayout) -> AnyView {
        AnyView(BetterLyricsShelfWidget(droplet: self))
    }
}

// MARK: - Settings Pane

extension BetterLyricsDroplet: SettingsPaneProviding {
    public func makeSettingsPane(context: SettingsPaneContext) -> AnyView {
        let pane = BetterLyricsSettingsPane(droplet: self)
        guard let host else { return AnyView(pane) }
        return AnyView(pane.defaultAppStorage(host.preferences.userDefaults))
    }

    public var settingsSearchEntries: [SettingsSearchEntry] {
        [
            SettingsSearchEntry(title: "Keep shelf open while playing", keywords: ["lyrics", "shelf", "hold", "pin"]),
            SettingsSearchEntry(title: "Lyric font weight", keywords: ["lyrics", "bold", "boldness", "text", "type"]),
            SettingsSearchEntry(title: "Backing vocal size", keywords: ["lyrics", "background", "font", "scale"]),
            SettingsSearchEntry(title: "Reveal backing vocals", keywords: ["lyrics", "ad-libs", "background", "animation"]),
            SettingsSearchEntry(title: "Translate lyrics", keywords: ["lyrics", "translations", "language", "english", "afrikaans", "japanese", "spanish"]),
            SettingsSearchEntry(title: "Held words", keywords: ["lyrics", "wave", "glow", "intensity", "duration", "belted", "effects"]),
            SettingsSearchEntry(title: "Instrumental dots", keywords: ["lyrics", "breaks", "padding", "spacing", "pulse", "speed", "size"]),
            SettingsSearchEntry(title: "Pop-out lyrics", keywords: ["pop out", "window", "size", "font", "float", "always on top", "shortcut"]),
            SettingsSearchEntry(title: "Mini player", keywords: ["window", "scale", "size", "lyrics", "font", "float", "always on top", "shortcut"]),
            SettingsSearchEntry(title: "Mini player background", keywords: ["saturation", "darkness", "color", "rim", "highlight", "waveform"]),
            SettingsSearchEntry(title: "Mini player buttons", keywords: ["controls", "side", "option", "favorite", "up next", "translate", "shuffle", "repeat"]),
            SettingsSearchEntry(title: "Low power", keywords: ["battery", "energy", "waveform", "glow", "animation", "line sync"]),
            SettingsSearchEntry(title: "Sources", keywords: ["apple music", "spotify", "kaset", "kasetplus", "automation", "access", "active player"]),
            SettingsSearchEntry(title: "Reload lyrics", keywords: ["sources", "refresh", "retry", "cache"]),
            SettingsSearchEntry(title: "Lyrics providers", keywords: ["sources", "credits", "unison", "better lyrics", "lyricsplus", "lrclib", "attribution"]),
        ]
    }
}
