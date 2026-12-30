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

    private static let holdShelfPrefKey = "holdShelfWhilePlaying"
    private static let popOutFloatPrefKey = "popOutAlwaysOnTop"
    static let popOutWasOpenPrefKey = "popout.wasOpen"
    static let popOutFramePrefKey = "popout.frame"

    var host: DropletHost?
    public let controller = LyricsController()
    private var popOutController: PopOutLyricsWindowController?
    private var prefObserver: AnyCancellable?
    private let layoutInvalidationSubject = PassthroughSubject<ShelfWidgetID, Never>()

    /// Manual per-session shelf pin toggled from the widget header or context menu.
    @Published var isShelfPinned = false
    /// Published mirror of pop-out window visibility for SwiftUI header & Settings buttons.
    @Published public private(set) var isPopOutOpen = false
    /// True when the paired shelf widget should collapse to near-zero width (no lyrics available).
    @Published public private(set) var isShelfCollapsed = false

    // MARK: - Lifecycle

    public func activate(host: DropletHost) throws {
        self.host = host
        let popOut = PopOutLyricsWindowController(droplet: self)
        self.popOutController = popOut

        controller.onDiscreteStateChange = { [weak self] in
            self?.updateShelfCollapseState()
            self?.objectWillChange.send()
        }
        controller.attach(host: host, owner: self)

        prefObserver = host.preferences.didChange.sink { [weak self] key in
            guard let self else { return }
            if key == Self.popOutFramePrefKey || key == Self.popOutWasOpenPrefKey {
                return
            }
            if key == Self.popOutFloatPrefKey {
                self.popOutController?.updateFloatingPreference(self.popOutAlwaysOnTop)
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

        if host.preferences.value(forKey: Self.popOutWasOpenPrefKey, default: false) {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.host != nil else { return }
                self.popOutController?.open(makeKey: false)
            }
        }

        host.log.info("Better Lyrics activated")
    }

    public func deactivate() {
        prefObserver?.cancel()
        prefObserver = nil
        // Preserve `popout.wasOpen` on shutdown/restart so the pop-out restores automatically on relaunch.
        popOutController?.teardownForDeactivate()
        popOutController = nil
        controller.onDiscreteStateChange = nil
        controller.detach()
        isShelfPinned = false
        isPopOutOpen = false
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
            SettingsSearchEntry(title: "Float pop-out window on top", keywords: ["lyrics", "window", "pop out", "float"]),
            SettingsSearchEntry(title: "Sources", keywords: ["apple music", "spotify", "kaset", "kasetplus", "lyrics"]),
            SettingsSearchEntry(title: "Credits", keywords: ["unison", "better lyrics", "lyricsplus", "lrclib", "providers", "attribution"]),
        ]
    }
}
