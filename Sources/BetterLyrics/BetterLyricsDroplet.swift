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

/// Better Lyrics — expanded multi-line word-synced lyrics for Droppy's shelf and a pop-out window.
@MainActor
public final class BetterLyricsDroplet: NSObject, ObservableObject, Droplet {
    public nonisolated static let id: DropletID = "better-lyrics"

    static let widgetID: ShelfWidgetID = "better-lyrics"
    static let togglePopOutShortcutID = "toggle-popout"
    static let toggleMiniPlayerShortcutID = "toggle-miniplayer"

    private static let holdShelfPrefKey = "holdShelfWhilePlaying"
    private static let lyricFontWeightPrefKey = "lyricFontWeight"
    private static let popOutFloatPrefKey = "popOutAlwaysOnTop"
    static let popOutWasOpenPrefKey = "popout.wasOpen"
    static let popOutFramePrefKey = "popout.frame"
    private static let droppyThinTimelinePrefKey = "mediaWidgetThinTimeline" as CFString

    private static let miniPlayerFloatPrefKey = "miniPlayerAlwaysOnTop"
    private static let miniPlayerScalePrefKey = "miniPlayerScale"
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

    // MARK: - Lifecycle

    public func activate(host: DropletHost) throws {
        self.host = host
        controller.song.lyricFontWeight = lyricFontWeight
        syncDroppyHostPreferences()

        let popOut = PopOutLyricsWindowController(droplet: self)
        self.popOutController = popOut
        let miniPlayer = MiniPlayerWindowController(droplet: self)
        self.miniPlayerController = miniPlayer

        controller.onDiscreteStateChange = { [weak self] in
            self?.updateShelfCollapseState()
            self?.miniPlayerController?.handlePlaybackStateChanged()
            self?.objectWillChange.send()
        }
        controller.attach(host: host, owner: self)

        hostDefaultsObserver = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.syncDroppyHostPreferences()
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
            if key == Self.lyricFontWeightPrefKey {
                self.controller.song.lyricFontWeight = self.lyricFontWeight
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
            if key == Self.miniPlayerScalePrefKey {
                self.miniPlayerController?.updateScalePreference(self.miniPlayerScale)
                self.objectWillChange.send()
                return
            }
            if key == Self.miniPlayerLeftActionPrefKey
                || key == Self.miniPlayerLeftAltActionPrefKey
                || key == Self.miniPlayerRightActionPrefKey
                || key == Self.miniPlayerRightAltActionPrefKey {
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
        prefObserver?.cancel()
        prefObserver = nil
        if let hostDefaultsObserver {
            NotificationCenter.default.removeObserver(hostDefaultsObserver)
            self.hostDefaultsObserver = nil
        }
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
        host = nil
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
        host?.shelf.invalidateLayout(for: Self.widgetID)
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

    func openSettings() {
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
        let thin = Self.readDroppyThinTimelinePreference()
        if useThinProgressBar != thin {
            useThinProgressBar = thin
        }
    }

    private static func readDroppyThinTimelinePreference() -> Bool {
        guard let raw = CFPreferencesCopyAppValue(droppyThinTimelinePrefKey, kCFPreferencesCurrentApplication) else {
            return false
        }
        return (raw as? NSNumber)?.boolValue ?? false
    }

    var lyricFontWeight: LyricFontWeightOption {
        let raw = host?.preferences.value(forKey: Self.lyricFontWeightPrefKey, default: LyricFontWeightOption.semibold.rawValue)
            ?? LyricFontWeightOption.semibold.rawValue
        return LyricFontWeightOption(rawValue: raw) ?? .semibold
    }

    var lyricFontWeightSliderBinding: Binding<Double> {
        Binding(
            get: { Double(self.lyricFontWeight.rawValue) },
            set: { newVal in
                let raw = max(0, min(LyricFontWeightOption.allCases.count - 1, Int(newVal.rounded())))
                self.host?.preferences.setValue(raw, forKey: Self.lyricFontWeightPrefKey)
            }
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
    var miniPlayerScale: CGFloat {
        let raw = host?.preferences.value(forKey: Self.miniPlayerScalePrefKey, default: 1.05) ?? 1.05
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

    var miniPlayerLeftAction: MiniPlayerSideAction {
        let raw = host?.preferences.value(forKey: Self.miniPlayerLeftActionPrefKey, default: MiniPlayerSideAction.favorite.rawValue)
            ?? MiniPlayerSideAction.favorite.rawValue
        return MiniPlayerSideAction(rawValue: raw) ?? .favorite
    }

    var miniPlayerLeftActionBinding: Binding<MiniPlayerSideAction> {
        Binding(
            get: { self.miniPlayerLeftAction },
            set: { self.host?.preferences.setValue($0.rawValue, forKey: Self.miniPlayerLeftActionPrefKey) }
        )
    }

    var miniPlayerLeftAltAction: MiniPlayerSideAction {
        let raw = host?.preferences.value(forKey: Self.miniPlayerLeftAltActionPrefKey, default: MiniPlayerSideAction.upNext.rawValue)
            ?? MiniPlayerSideAction.upNext.rawValue
        return MiniPlayerSideAction(rawValue: raw) ?? .upNext
    }

    var miniPlayerLeftAltActionBinding: Binding<MiniPlayerSideAction> {
        Binding(
            get: { self.miniPlayerLeftAltAction },
            set: { self.host?.preferences.setValue($0.rawValue, forKey: Self.miniPlayerLeftAltActionPrefKey) }
        )
    }

    var miniPlayerRightAction: MiniPlayerSideAction {
        let raw = host?.preferences.value(forKey: Self.miniPlayerRightActionPrefKey, default: MiniPlayerSideAction.lyrics.rawValue)
            ?? MiniPlayerSideAction.lyrics.rawValue
        return MiniPlayerSideAction(rawValue: raw) ?? .lyrics
    }

    var miniPlayerRightActionBinding: Binding<MiniPlayerSideAction> {
        Binding(
            get: { self.miniPlayerRightAction },
            set: { self.host?.preferences.setValue($0.rawValue, forKey: Self.miniPlayerRightActionPrefKey) }
        )
    }

    var miniPlayerRightAltAction: MiniPlayerSideAction {
        let raw = host?.preferences.value(forKey: Self.miniPlayerRightAltActionPrefKey, default: MiniPlayerSideAction.none.rawValue)
            ?? MiniPlayerSideAction.none.rawValue
        return MiniPlayerSideAction(rawValue: raw) ?? .none
    }

    var miniPlayerRightAltActionBinding: Binding<MiniPlayerSideAction> {
        Binding(
            get: { self.miniPlayerRightAltAction },
            set: { self.host?.preferences.setValue($0.rawValue, forKey: Self.miniPlayerRightAltActionPrefKey) }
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
        AnyView(BetterLyricsSettingsPane(droplet: self))
    }

    public var settingsSearchEntries: [SettingsSearchEntry] {
        [
            SettingsSearchEntry(title: "Keep shelf open while playing", keywords: ["lyrics", "shelf", "hold", "pin"]),
            SettingsSearchEntry(title: "Lyric font boldness", keywords: ["lyrics", "font", "bold", "weight", "thickness", "slider"]),
            SettingsSearchEntry(title: "Float pop-out window on top", keywords: ["lyrics", "window", "pop out", "float"]),
            SettingsSearchEntry(title: "Mini player", keywords: ["mini player", "player", "artwork", "controls", "up next", "waveform"]),
            SettingsSearchEntry(title: "Float mini player on top", keywords: ["mini player", "float", "pin", "always on top"]),
            SettingsSearchEntry(title: "Mini player size", keywords: ["mini player", "size", "scale", "slider"]),
            SettingsSearchEntry(title: "Mini player buttons", keywords: ["mini player", "buttons", "side", "favorite", "up next", "lyrics", "customize"]),
            SettingsSearchEntry(title: "Sources", keywords: ["apple music", "spotify", "kaset", "kasetplus", "lyrics"]),
            SettingsSearchEntry(title: "Credits", keywords: ["unison", "better lyrics", "lyricsplus", "lrclib", "providers", "attribution"]),
        ]
    }
}
