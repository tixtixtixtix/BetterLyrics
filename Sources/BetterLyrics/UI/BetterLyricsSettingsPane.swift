import DroppyKit
import SwiftUI

/// Native Droppy Settings pane for Better Lyrics.
/// Built straight inside `DropletSettingsPane` with sentence-case rows, no repeated page header,
/// no row icons, and native Droppy settings buttons.
struct BetterLyricsSettingsPane: View {
    @ObservedObject var droplet: BetterLyricsDroplet

    var body: some View {
        DropletSettingsPane {
            DropletSettingsCard {
                DropletToggleRow(
                    title: "Keep shelf open while playing",
                    subtitle: "Holds Droppy's shelf open while Better Lyrics is visible and music is playing.",
                    isOn: droplet.holdShelfWhilePlayingBinding
                )
                DropletToggleRow(
                    title: "Float pop-out window on top",
                    subtitle: "Keeps the pop-out lyrics window above other apps.",
                    isOn: droplet.popOutAlwaysOnTopBinding
                )
                DropletControlRow(
                    title: "Pop-out window",
                    infoTip: "Show expanded synced lyrics in a resizable floating window."
                ) {
                    Button(droplet.isPopOutOpen ? "Close" : "Open") {
                        droplet.togglePopOutWindow()
                    }
                }
                DropletControlRow(
                    title: "Keyboard shortcut",
                    infoTip: "Toggle the pop-out lyrics window from anywhere."
                ) {
                    Button("Configure") {
                        droplet.openShortcuts()
                    }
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
    }

    private func sourceSubtitle(for source: MediaSourceApp) -> String {
        switch source {
        case .music:
            return "Reads live playback position and supports tap-to-seek."
        case .spotify:
            return "Reads live playback position and supports tap-to-seek."
        case .kaset, .kasetPlus:
            return "Reads YouTube Music playback with exact video ID matching."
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
