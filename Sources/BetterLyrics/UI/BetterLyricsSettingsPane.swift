import DroppyKit
import SwiftUI

struct BetterLyricsSettingsPane: View {
    @ObservedObject var droplet: BetterLyricsDroplet
    @State private var showsDotDetails = false
    @State private var sourceWatch = UUID()

    private var tab: BetterLyricsSettingsTab { droplet.selectedSettingsTab ?? .general }
    private var song: LyricsPlaybackModel { droplet.controller.song }
    private var enabledSources: [MediaSourceApp] {
        MediaSourceApp.allCases.filter { droplet.isSourceEnabled($0) }
    }
    private var blockedSources: [MediaSourceApp] {
        enabledSources.filter { song.permissionDeniedSources.contains($0) }
    }

    var body: some View {
        DropletSettingsPane {
            DropletGlassTabBar(
                "Settings section",
                items: [
                    DropletGlassTabBarItem(id: BetterLyricsSettingsTab.general, title: "Lyrics", systemImage: "quote.bubble", showsTitle: true),
                    DropletGlassTabBarItem(id: .popOut, title: "Pop-out", systemImage: "macwindow", showsTitle: true),
                    DropletGlassTabBarItem(id: .miniPlayer, title: "Mini player", systemImage: "play.rectangle", showsTitle: true),
                    DropletGlassTabBarItem(id: .lowPower, title: "Low power", systemImage: "battery.25percent", showsTitle: true),
                    DropletGlassTabBarItem(id: .sources, title: "Sources", systemImage: "music.note.list", showsTitle: true, badge: blockedSources.count),
                ],
                selection: $droplet.selectedSettingsTab
            )
            .frame(maxWidth: .infinity)
            .listRowBackground(Color.clear)

            if tab != .sources && tab != .lowPower {
                SettingsLyricsPreview(droplet: droplet, tab: tab)
                    .listRowInsets(EdgeInsets())
                    .listRowBackground(Color.clear)
            }

            switch tab {
            case .general:
                lyricSettings
            case .popOut:
                windowSettings
            case .miniPlayer:
                windowSettings
                miniPlayerSettings
            case .lowPower:
                lowPowerSettings
            case .sources:
                sourceSettings
            }
        }
    }

    private var lowPowerSettings: some View {
        DropletSettingsSection {
            settingsSectionHeader(droplet.isLowPowerModeActive ? "Low power is active" : "Low power is inactive")
        } content: {
            DropletSettingsCard {
                settingsUnifiedPickerRow(
                    title: "Enable low power", subtitle: "Choose when these adjustments apply.",
                    options: LowPowerActivation.allCases, groupPosition: .middle,
                    isSelected: { $0 == droplet.lowPowerActivation }, action: droplet.setLowPowerActivation
                ) { option, selected, enabled in
                    settingsUnifiedSegmentLabel(icon: option.icon, title: option.title, isSelected: selected, isEnabled: enabled)
                }
                ForEach(LowPowerOption.allCases) { option in
                    DropletToggleRow(title: option.title, subtitle: option.subtitle, isOn: droplet.lowPowerOptionBinding(option))
                }
            }
        }
    }

    // MARK: - Lyrics

    @ViewBuilder private var lyricSettings: some View {
        DropletSettingsCard {
            DropletToggleRow(
                title: "Keep shelf open while playing",
                subtitle: "Keeps the shelf open while the lyrics widget is visible and music is playing.",
                isOn: droplet.holdShelfWhilePlayingBinding
            )
            settingsUnifiedPickerRow(
                title: "Lyric font weight", subtitle: "", options: LyricFontWeightOption.allCases,
                groupPosition: .middle, isSelected: { $0 == droplet.lyricFontWeight },
                action: { droplet.lyricFontWeightBinding.wrappedValue = $0 }
            ) { weight, selected, enabled in
                settingsUnifiedSegmentLabel(
                    icon: "textformat", title: weight.displayName, isSelected: selected, isEnabled: enabled
                )
            }
            slider("Backing vocal size", droplet.bgLyricFontScalePercentBinding, 50...100, step: 5)
            DropletToggleRow(
                title: "Reveal backing vocals",
                subtitle: "In synced lyrics, backing vocals slide into place when sung.",
                isOn: droplet.backingVocalRevealBinding
            )
        }

        let translations = droplet.translationConfig
        DropletSettingsSection {
            EffectHeader("Translations", changed: translations != LyricsTranslationConfig(), restore: droplet.restoreTranslations)
        } content: {
            DropletSettingsCard {
                DropletToggleRow(
                    title: "Translate lyrics",
                    subtitle: "Shows translated lines directly below each lyric, with backing vocals in brackets.",
                    isOn: droplet.translationsEnabledBinding
                )
                if translations.enabled {
                    DropletControlRow(title: "Language", infoTip: "Target language for automatic lyric translations.") {
                        DropletLiquidMenuPicker(
                            "Language",
                            selection: droplet.translationLanguageBinding,
                            options: LyricsTranslationLanguage.allCases.map {
                                SettingsPickerOption(id: $0, title: $0.displayName, icon: $0 == .system ? "globe" : "character.bubble")
                            }
                        )
                    }
                    slider("Translation size", droplet.translationFontScalePercentBinding, 50...100, step: 5)
                    settingsUnifiedPickerRow(
                        title: "Translation font weight", subtitle: "", options: LyricFontWeightOption.allCases,
                        groupPosition: .middle, isSelected: { $0 == translations.fontWeight },
                        action: { droplet.translationFontWeightBinding.wrappedValue = $0 }
                    ) { weight, selected, enabled in
                        settingsUnifiedSegmentLabel(
                            icon: "textformat", title: weight.displayName, isSelected: selected, isEnabled: enabled
                        )
                    }
                }
            }
        }

        let wave = droplet.wordWaveConfig
        DropletSettingsSection {
            EffectHeader("Held words", changed: wave != LyricWordWaveConfig(), restore: droplet.restoreWordEffects)
        } content: {
            DropletSettingsCard {
                DropletToggleRow(
                    title: "Glow and wave",
                    subtitle: "Words lift and glow as the singer holds a note in word-synced lyrics.",
                    isOn: droplet.wordWaveEnabledBinding
                )
                if wave.enabled {
                    slider("Minimum duration", droplet.wordWaveMinDurationBinding, 0.5...2, step: 0.1, unit: " s")
                    slider("Glow intensity", droplet.wordWaveGlowIntensityPercentBinding, 0...(LyricWordWaveConfig.maxGlow * 100), step: 5)
                    slider("Wave height", droplet.wordWaveHeightBinding, 0...8, step: 0.5, unit: " pt")
                    slider("Word enlargement", droplet.wordWaveScalePercentBinding, 0...12)
                }
            }
        }

        let dots = droplet.instrumentalDotsConfig
        DropletSettingsSection {
            EffectHeader("Instrumental breaks", changed: dots != InstrumentalDotsConfig(), restore: droplet.restoreInstrumentalDots)
        } content: {
            DropletSettingsCard {
                DropletControlRow(title: "Instrumental dots", infoTip: "Three dots show how long until the next line.") {
                    HStack(spacing: DroppySpacing.lg) {
                        HStack(spacing: dots.spacing) {
                            ForEach([dots.dot1Size, dots.dot2Size, dots.dot3Size].indices, id: \.self) { index in
                                let size = [dots.dot1Size, dots.dot2Size, dots.dot3Size][index]
                                Circle().frame(width: size, height: size)
                            }
                        }
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                        Button {
                            showsDotDetails.toggle()
                        } label: {
                            Label(showsDotDetails ? "Hide details" : "Show details", systemImage: showsDotDetails ? "chevron.up" : "chevron.down")
                        }
                        .accessibilityLabel(showsDotDetails ? "Hide dot settings" : "Show dot settings")
                    }
                }
                if showsDotDetails {
                    slider("Pulse intensity", droplet.dotsPulseIntensityPercentBinding, 0...50, step: 2)
                    slider("Pulse speed", droplet.dotsPulseSpeedBinding, 0.2...3, step: 0.1, unit: " Hz")
                        .disabled(dots.pulseIntensity == 0)
                    slider("First dot size", droplet.dotsDot1SizeBinding, 4...16, step: 0.5, unit: " pt")
                    slider("Second dot size", droplet.dotsDot2SizeBinding, 4...16, step: 0.5, unit: " pt")
                    slider("Third dot size", droplet.dotsDot3SizeBinding, 4...16, step: 0.5, unit: " pt")
                    slider("Dot spacing", droplet.dotsSpacingBinding, 2...18, step: 0.5, unit: " pt")
                    slider("Vertical padding", droplet.dotsVerticalPaddingBinding, 0...28, unit: " pt")
                    slider("Edge padding", droplet.dotsLeadingPaddingBinding, 0...24, unit: " pt")
                }
            }
        }
    }

    // MARK: - Floating windows

    private var windowSettings: some View {
        let mini = tab == .miniPlayer
        let open = mini ? droplet.isMiniPlayerOpen : droplet.isPopOutOpen
        return DropletSettingsCard {
            DropletControlRow(
                title: mini ? "Mini player" : "Pop-out lyrics",
                infoTip: mini ? "Hides when idle and returns when music resumes." : "Opens synced lyrics in a resizable window."
            ) {
                Button(open ? "Close" : "Open") {
                    if mini { open ? droplet.closeMiniPlayer() : droplet.toggleMiniPlayer() }
                    else { open ? droplet.closePopOut() : droplet.togglePopOutWindow() }
                }
                .dropletSettingsButton(prominent: !open)
            }
            DropletToggleRow(
                title: "Keep above other windows",
                isOn: mini ? droplet.miniPlayerAlwaysOnTopBinding : droplet.popOutAlwaysOnTopBinding
            )
            if mini {
                slider("Player size", droplet.miniPlayerScalePercentBinding, 75...135, step: 5)
                slider("Stash pill size", droplet.miniPlayerStashSizePercentBinding, 70...140, step: 5)
            }
            slider("Lyric font size", mini ? droplet.miniPlayerLyricFontSizeSliderBinding : droplet.popOutLyricFontSizeSliderBinding, 12...32, unit: " pt")
            DropletControlRow(title: "Keyboard shortcut") {
                Button("Set in Shortcuts…") { droplet.openShortcuts() }
            }
        }
    }

    @ViewBuilder private var miniPlayerSettings: some View {
        DropletSettingsSection {
            settingsSectionHeader("Expanded player background")
        } content: {
            DropletSettingsCard {
                slider("Saturation", droplet.miniPlayerBgSaturationPercentBinding, 0...180, step: 5)
                slider("Darkness", droplet.miniPlayerBgDarknessPercentBinding, 0...90, step: 5)
                slider("Edge highlight", droplet.miniPlayerRimIntensityPercentBinding, 0...100, step: 5)
            }
        }

        DropletSettingsSection {
            settingsSectionHeader("Playback buttons")
        } content: {
            DropletSettingsCard {
                actionPicker("Left button", selection: droplet.miniPlayerLeftActionBinding)
                actionPicker("Right button", selection: droplet.miniPlayerRightActionBinding)
            }
        }
        DropletSettingsSection {
            settingsSectionHeader("While holding Option (⌥)")
        } content: {
            DropletSettingsCard {
                actionPicker("Left button", selection: droplet.miniPlayerLeftAltActionBinding, alternate: true)
                actionPicker("Right button", selection: droplet.miniPlayerRightAltActionBinding, alternate: true)
            }
        }
    }

    private func actionPicker(_ title: String, selection: Binding<MiniPlayerSideAction>, alternate: Bool = false) -> some View {
        settingsUnifiedPickerRow(
            title: title, subtitle: "", options: MiniPlayerSideAction.allCases,
            accessibilityLabel: alternate ? "\(title) while holding Option" : title,
            groupPosition: .only, isSelected: { $0 == selection.wrappedValue },
            action: { selection.wrappedValue = $0 }
        ) { action, selected, enabled in
            let useDefault = alternate && action == .none
            settingsUnifiedSegmentLabel(
                icon: useDefault ? "arrow.uturn.backward" : action.settingsIcon,
                title: useDefault ? "Use normal action" : action.displayName,
                isSelected: selected, isEnabled: enabled
            )
        }
    }

    // MARK: - Sources

    @ViewBuilder private var sourceSettings: some View {
        DropletSettingsCard {
            DropletControlRow(title: "Active player") {
                DropletValuePill(text: playerStatus)
            }
            .onAppear { droplet.controller.registerVisibleSurface(sourceWatch, isShelfWidget: false) }
            .onDisappear { droplet.controller.unregisterVisibleSurface(sourceWatch, isShelfWidget: false) }

            if let source = song.sourceApp, enabledSources.contains(source), song.hasTrack {
                DropletControlRow(title: "Current lyrics", infoTip: "Reload clears the saved result for this track and searches again.") {
                    HStack(spacing: DroppySpacing.md) {
                        DropletValuePill(text: lyricsStatus)
                        Button("Reload") { droplet.controller.retryLyrics() }
                            .disabled(song.title.isEmpty || song.lyrics == .loading)
                    }
                }
            }
            if !blockedSources.isEmpty {
                let apps = blockedSources.map(\.displayName).formatted(.list(type: .and))
                DropletControlRow(title: "Allow access to \(apps)") {
                    Button("Open System Settings…") { droplet.openAutomationSettings() }
                }
            }
        }

        DropletSettingsSection {
            settingsSectionHeader("Music apps")
        } content: {
            DropletSettingsCard {
                ForEach(MediaSourceApp.allCases) { source in
                    DropletToggleRow(
                        title: source.displayName, subtitle: sourceSubtitle(for: source),
                        isOn: droplet.sourceEnabledBinding(for: source)
                    )
                }
            }
        }

        DropletSettingsSection {
            settingsSectionHeader("Lyrics providers")
        } content: {
            DropletSettingsCard {
                ForEach(LyricsProvider.allCases) { provider in
                    DropletControlRow(title: provider.displayName, infoTip: provider.subtitle) {
                        HStack(spacing: DroppySpacing.md) {
                            if let url = provider.websiteURL {
                                Button("Website") { droplet.openURL(url) }
                                    .accessibilityLabel("\(provider.displayName) website")
                            }
                            Button("GitHub") { droplet.openURL(provider.repositoryURL) }
                                .accessibilityLabel("\(provider.displayName) on GitHub")
                        }
                        .buttonStyle(.borderless)
                    }
                }
            }
        }
    }

    private var playerStatus: String {
        guard !enabledSources.isEmpty else { return String(dropletLocalized: "Enable a music app below") }
        guard song.hasTrack, let source = song.sourceApp, enabledSources.contains(source) else {
            return String(dropletLocalized: "Nothing playing")
        }
        let state = song.isPlaying ? String(dropletLocalized: "Playing") : String(dropletLocalized: "Paused")
        return "\(source.displayName) · \(state)"
    }

    private var lyricsStatus: String {
        switch song.lyrics {
        case .idle: return String(dropletLocalized: "Waiting")
        case .loading: return String(dropletLocalized: "Searching…")
        case .unavailable: return String(dropletLocalized: "No lyrics found")
        case .loaded(_, let synced, let credit):
            let format = synced ? String(dropletLocalized: "Synced") : String(dropletLocalized: "Plain text")
            guard let credit else { return format }
            return "\(credit.provider.displayName) · \(format)"
        }
    }

    private func sourceSubtitle(for source: MediaSourceApp) -> String {
        switch source {
        case .music: "Supports seeking, favorites and playlist order."
        case .spotify: "Supports tap to seek."
        case .kaset, .kasetPlus: "Shows playback, likes and queue when supported."
        }
    }

    private func slider(
        _ title: String, _ binding: Binding<Double>, _ range: ClosedRange<Double>,
        step: Double = 1, unit: String = "%"
    ) -> some View {
        let digits = step < 1 ? 1 : 0
        let value = binding.wrappedValue.formatted(.number.precision(.fractionLength(digits)))
        return DropletSliderRow(title: title, value: value + unit, binding: binding, range: range, step: step)
    }
}

private struct EffectHeader: View {
    let title: String
    let changed: Bool
    let restore: () -> Void
    @State private var confirming = false

    init(_ title: String, changed: Bool, restore: @escaping () -> Void) {
        self.title = title
        self.changed = changed
        self.restore = restore
    }

    var body: some View {
        HStack {
            settingsSectionHeader(LocalizedStringKey(title))
            Spacer()
            if changed {
                Button("Restore defaults") {
                    confirming = true
                    Task { @MainActor in
                        defer { confirming = false }
                        guard await DropletConfirmationDialog.confirm(
                            title: "Restore defaults for \(title.lowercased())?",
                            message: "Only the settings in this section will change.",
                            confirmTitle: "Restore defaults", symbol: "arrow.counterclockwise"
                        ) else { return }
                        restore()
                    }
                }
                .buttonStyle(.borderless)
                .disabled(confirming)
                .accessibilityLabel("Restore defaults for \(title.lowercased())")
            }
        }
    }
}
