import DroppyKit
import SwiftUI

/// Native Droppy Settings pane for Better Lyrics with a sliding Liquid Glass tab bar switching
/// cleanly between General lyrics settings, Lyrics pop-out window settings, and Mini player settings.
struct BetterLyricsSettingsPane: View {
    enum SettingsTab: String, Hashable, CaseIterable {
        case general
        case popOut
        case miniPlayer
    }

    @ObservedObject var droplet: BetterLyricsDroplet
    @State private var selectedTab: SettingsTab? = .general

    private var activeTab: SettingsTab {
        selectedTab ?? .general
    }

    var body: some View {
        DropletSettingsPane {
            HStack {
                Spacer(minLength: 0)
                DropletGlassTabBar(
                    "Settings section",
                    items: [
                        DropletGlassTabBarItem(
                            id: SettingsTab.general,
                            title: "General",
                            systemImage: "quote.bubble",
                            showsTitle: true
                        ),
                        DropletGlassTabBarItem(
                            id: SettingsTab.popOut,
                            title: "Pop-out",
                            systemImage: "rectangle.on.rectangle",
                            showsTitle: true
                        ),
                        DropletGlassTabBarItem(
                            id: SettingsTab.miniPlayer,
                            title: "Mini player",
                            systemImage: "play.rectangle.fill",
                            showsTitle: true
                        ),
                    ],
                    selection: $selectedTab,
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
