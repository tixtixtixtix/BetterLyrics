import DroppyKit
import SwiftUI

/// Native Droppy Settings pane for Better Lyrics with a sliding Liquid Glass tab bar switching
/// cleanly between General lyrics settings, Lyrics pop-out window settings, and Mini player settings.
struct BetterLyricsSettingsPane: View {
    @ObservedObject var droplet: BetterLyricsDroplet

    private var activeTab: BetterLyricsSettingsTab {
        droplet.selectedSettingsTab ?? .general
    }

    var body: some View {
        DropletSettingsPane {
            HStack {
                Spacer(minLength: 0)
                DropletGlassTabBar(
                    "Settings section",
                    items: [
                        DropletGlassTabBarItem(
                            id: BetterLyricsSettingsTab.general,
                            title: "General",
                            systemImage: "quote.bubble",
                            showsTitle: true
                        ),
                        DropletGlassTabBarItem(
                            id: BetterLyricsSettingsTab.popOut,
                            title: "Pop-out",
                            systemImage: "rectangle.on.rectangle",
                            showsTitle: true
                        ),
                        DropletGlassTabBarItem(
                            id: BetterLyricsSettingsTab.miniPlayer,
                            title: "Mini player",
                            systemImage: "play.rectangle.fill",
                            showsTitle: true
                        ),
                    ],
                    selection: $droplet.selectedSettingsTab,
                    size: .toolbar
                )
                Spacer(minLength: 0)
            }
            .padding(.bottom, 4)

            switch activeTab {
            case .general:
                generalTabContent
            case .popOut:
                popOutTabContent
            case .miniPlayer:
                miniPlayerTabContent
            }
        }
    }

    // MARK: - General Lyrics Settings

    @ViewBuilder
    private var generalTabContent: some View {
        DropletSettingsCard {
            DropletToggleRow(
                title: "Keep shelf open while playing",
                subtitle: "Holds Droppy's shelf open while Better Lyrics is visible and music is playing.",
                isOn: droplet.holdShelfWhilePlayingBinding
            )
            DropletSliderRow(
                title: "Lyric font boldness",
                value: droplet.lyricFontWeight.displayName,
                binding: droplet.lyricFontWeightSliderBinding,
                range: 0...4,
                step: 1
            )
            DropletSliderRow(
                title: "Background lyric size",
                value: "\(Int((droplet.bgLyricFontScale * 100).rounded()))%",
                binding: droplet.bgLyricFontScalePercentBinding,
                range: 50...100,
                step: 5
            )
            DropletControlRow(title: "Active player") {
                DropletValuePill(text: activePlayerStatus)
            }
            if !droplet.controller.song.permissionDeniedSources.isEmpty {
                DropletControlRow(
                    title: "Automation access",
                    infoTip: "Allow Droppy to read playback state in System Settings."
                ) {
                    Button("Open System Settings") {
                        droplet.openAutomationSettings()
                    }
                }
            }
            DropletControlRow(
                title: "Reload lyrics",
                infoTip: "Clear the cached lookup for the current track and fetch again."
            ) {
                Button("Refresh") {
                    droplet.controller.retryLyrics()
                }
                .disabled(!droplet.controller.song.hasTrack)
            }
        }

        DropletSettingsSection {
            settingsSectionHeader("Word glow & wave")
        } content: {
            let wave = droplet.wordWaveConfig
            DropletSettingsCard {
                DropletToggleRow(
                    title: "Belted word glow & wave",
                    subtitle: "Lifts sustained words in a flowing wave with a glow that builds as notes are held longer.",
                    isOn: droplet.wordWaveEnabledBinding
                )
                if wave.enabled {
                    DropletSliderRow(
                        title: "Glow intensity",
                        value: "\(Int((wave.glowIntensity * 100).rounded()))%",
                        binding: droplet.wordWaveGlowIntensityPercentBinding,
                        range: 0...100,
                        step: 5
                    )
                    DropletSliderRow(
                        title: "Wave height",
                        value: String(format: "%.1f pt", Double(wave.waveHeight)),
                        binding: droplet.wordWaveHeightBinding,
                        range: 0...8,
                        step: 0.5
                    )
                    DropletSliderRow(
                        title: "Wave scale",
                        value: "\(Int((wave.waveScale * 100).rounded()))%",
                        binding: droplet.wordWaveScalePercentBinding,
                        range: 0...12,
                        step: 1
                    )
                    DropletSliderRow(
                        title: "Trigger length",
                        value: String(format: "%.1f s", wave.minDuration),
                        binding: droplet.wordWaveMinDurationBinding,
                        range: 0.5...2.0,
                        step: 0.1
                    )
                }
            }
        }

        DropletSettingsSection {
            settingsSectionHeader("Instrumental dots")
        } content: {
            let dots = droplet.instrumentalDotsConfig
            DropletSettingsCard {
                DropletSliderRow(
                    title: "Dot 1 size",
                    value: String(format: "%.1f pt", Double(dots.dot1Size)),
                    binding: droplet.dotsDot1SizeBinding,
                    range: 4...16,
                    step: 0.5
                )
                DropletSliderRow(
                    title: "Dot 2 size",
                    value: String(format: "%.1f pt", Double(dots.dot2Size)),
                    binding: droplet.dotsDot2SizeBinding,
                    range: 4...16,
                    step: 0.5
                )
                DropletSliderRow(
                    title: "Dot 3 size",
                    value: String(format: "%.1f pt", Double(dots.dot3Size)),
                    binding: droplet.dotsDot3SizeBinding,
                    range: 4...16,
                    step: 0.5
                )
                DropletSliderRow(
                    title: "Dot spacing",
                    value: String(format: "%.1f pt", Double(dots.spacing)),
                    binding: droplet.dotsSpacingBinding,
                    range: 2...18,
                    step: 0.5
                )
                DropletSliderRow(
                    title: "Vertical padding",
                    value: "\(Int(dots.verticalPadding.rounded())) pt",
                    binding: droplet.dotsVerticalPaddingBinding,
                    range: 0...28,
                    step: 1
                )
                DropletSliderRow(
                    title: "Edge padding",
                    value: "\(Int(dots.leadingPadding.rounded())) pt",
                    binding: droplet.dotsLeadingPaddingBinding,
                    range: 0...24,
                    step: 1
                )
                DropletSliderRow(
                    title: "Pulse speed",
                    value: String(format: "%.1f×", dots.pulseSpeed),
                    binding: droplet.dotsPulseSpeedBinding,
                    range: 0.2...3.0,
                    step: 0.1
                )
                DropletSliderRow(
                    title: "Pulse intensity",
                    value: "\(Int((dots.pulseIntensity * 100).rounded()))%",
                    binding: droplet.dotsPulseIntensityPercentBinding,
                    range: 0...50,
                    step: 2
                )
            }
        }

        DropletSettingsSection {
            settingsSectionHeader("Sources")
        } content: {
            DropletSettingsCard {
                ForEach(MediaSourceApp.allCases) { source in
                    DropletToggleRow(
                        title: source.displayName,
                        subtitle: sourceSubtitle(for: source),
                        isOn: droplet.sourceEnabledBinding(for: source)
                    )
                }
            }
        }

        DropletSettingsSection {
            settingsSectionHeader("Credits")
        } content: {
            DropletSettingsCard {
                ForEach(LyricsProvider.allCases) { provider in
                    DropletControlRow(
                        title: provider.displayName,
                        infoTip: provider.subtitle
                    ) {
                        HStack(spacing: 6) {
                            if let websiteURL = provider.websiteURL {
                                Button("Website") {
                                    droplet.openURL(websiteURL)
                                }
                            }
                            Button("GitHub") {
                                droplet.openURL(provider.repositoryURL)
                            }
                        }
                    }
                }
            }
        }
    }

    // MARK: - Pop-Out Window Settings

    @ViewBuilder
    private var popOutTabContent: some View {
        DropletSettingsCard {
            DropletControlRow(
                title: "Pop-out window",
                infoTip: "Show expanded synced lyrics in a resizable floating window."
            ) {
                Button(droplet.isPopOutOpen ? "Close" : "Open") {
                    droplet.togglePopOutWindow()
                }
            }
            DropletToggleRow(
                title: "Float pop-out window on top",
                subtitle: "Keeps the pop-out lyrics window above other apps.",
                isOn: droplet.popOutAlwaysOnTopBinding
            )
            DropletSliderRow(
                title: "Lyric font size",
                value: "\(Int(droplet.popOutLyricFontSize.rounded())) pt",
                binding: droplet.popOutLyricFontSizeSliderBinding,
                range: 12...32,
                step: 1
            )
            DropletControlRow(
                title: "Keyboard shortcut",
                infoTip: "Toggle the pop-out lyrics window from anywhere."
            ) {
                Button("Configure") {
                    droplet.openShortcuts()
                }
            }
        }
    }

    // MARK: - Mini Player Settings

    private var sideButtonOptions: [SettingsPickerOption<MiniPlayerSideAction>] {
        MiniPlayerSideAction.allCases.map { action in
            SettingsPickerOption(id: action, title: action.displayName, icon: action.settingsIcon)
        }
    }

    @ViewBuilder
    private var miniPlayerTabContent: some View {
        DropletSettingsCard {
            DropletControlRow(
                title: "Mini player",
                infoTip: "Floating player with Mini, Compact, Expanded, Lyrics, and Up Next views. Automatically collapses when nothing is playing and reappears when music resumes."
            ) {
                Button(droplet.isMiniPlayerOpen ? "Close" : "Open") {
                    droplet.toggleMiniPlayer()
                }
            }
            DropletToggleRow(
                title: "Float mini player on top",
                subtitle: "Keeps the mini player above other apps like the pinned lyrics window.",
                isOn: droplet.miniPlayerAlwaysOnTopBinding
            )
            DropletSliderRow(
                title: "Size",
                value: "\(Int((droplet.miniPlayerScale * 100).rounded()))%",
                binding: droplet.miniPlayerScalePercentBinding,
                range: 75...135,
                step: 5
            )
            DropletSliderRow(
                title: "Lyric font size",
                value: "\(Int(droplet.miniPlayerLyricFontSize.rounded())) pt",
                binding: droplet.miniPlayerLyricFontSizeSliderBinding,
                range: 12...32,
                step: 1
            )
            DropletSliderRow(
                title: "Background saturation",
                value: "\(Int((droplet.miniPlayerBgSaturation * 100).rounded()))%",
                binding: droplet.miniPlayerBgSaturationPercentBinding,
                range: 0...180,
                step: 5
            )
            DropletSliderRow(
                title: "Background darkness",
                value: "\(Int((droplet.miniPlayerBgDarkness * 100).rounded()))%",
                binding: droplet.miniPlayerBgDarknessPercentBinding,
                range: 0...90,
                step: 5
            )
            DropletSliderRow(
                title: "Rim highlight",
                value: "\(Int((droplet.miniPlayerRimIntensity * 100).rounded()))%",
                binding: droplet.miniPlayerRimIntensityPercentBinding,
                range: 0...100,
                step: 5
            )
            DropletControlRow(
                title: "Keyboard shortcut",
                infoTip: "Toggle the mini player from anywhere."
            ) {
                Button("Configure") {
                    droplet.openShortcuts()
                }
            }
        }

        DropletSettingsSection {
            settingsSectionHeader("Buttons")
        } content: {
            DropletSettingsCard {
                DropletControlRow(
                    title: "Left button",
                    infoTip: "Primary action on the leading side of the playback controls."
                ) {
                    DropletLiquidMenuPicker(
                        "Left button",
                        selection: droplet.miniPlayerLeftActionBinding,
                        options: sideButtonOptions
                    )
                }
                DropletControlRow(
                    title: "Left button (Option)",
                    infoTip: "Alternate action shown when holding the Option key."
                ) {
                    DropletLiquidMenuPicker(
                        "Left button (Option)",
                        selection: droplet.miniPlayerLeftAltActionBinding,
                        options: sideButtonOptions
                    )
                }
                DropletControlRow(
                    title: "Right button",
                    infoTip: "Primary action on the trailing side of the playback controls."
                ) {
                    DropletLiquidMenuPicker(
                        "Right button",
                        selection: droplet.miniPlayerRightActionBinding,
                        options: sideButtonOptions
                    )
                }
                DropletControlRow(
                    title: "Right button (Option)",
                    infoTip: "Alternate action shown when holding the Option key."
                ) {
                    DropletLiquidMenuPicker(
                        "Right button (Option)",
                        selection: droplet.miniPlayerRightAltActionBinding,
                        options: sideButtonOptions
                    )
                }
            }
        }
    }

    private func sourceSubtitle(for source: MediaSourceApp) -> String {
        switch source {
        case .music:
            return "Reads live playback position, artwork, queue, and supports tap-to-seek."
        case .spotify:
            return "Reads live playback position, artwork, and supports tap-to-seek."
        case .kaset, .kasetPlus:
            return "Reads YouTube Music playback, artwork, likes, and Up Next queue."
        }
    }

    private var activePlayerStatus: String {
        let song = droplet.controller.song
        guard song.hasTrack, let source = song.sourceApp else {
            return "None"
        }
        return song.isPlaying ? "\(source.displayName) · Playing" : "\(source.displayName) · Paused"
    }
}
