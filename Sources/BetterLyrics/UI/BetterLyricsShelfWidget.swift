import DroppyKit
import SwiftUI

/// Shelf widget presenting ONLY the expanded multi-line lyrics stage inside Droppy's host-owned
/// widget box: no static top-left heading, trailing Pin/Pop-out controls wrapped beside the camera
/// when solo, and full-height lyrics with right-click menu in paired rows.
struct BetterLyricsShelfWidget: View {
    @ObservedObject var droplet: BetterLyricsDroplet

    @State private var browseState = LyricsBrowseState()
    @State private var surfaceToken = UUID()
    @State private var isRegisteredVisible = false

    @Environment(\.dropletWidgetLayout) private var layout
    @Environment(\.dropletWidgetIsVisible) private var envIsVisible
    @Environment(\.dropletShelfWidgetTextColor) private var textColor

    private var isPreview: Bool { layout?.isPreview ?? false }
    private var isVisibleOnScreen: Bool {
        !isPreview && (layout?.isVisible ?? true) && envIsVisible
    }
    private var isStageOpen: Bool {
        isVisibleOnScreen && (layout?.isInteractive ?? true)
    }
    private var inkBase: Color {
        textColor ?? layout?.foreground ?? AdaptiveColors.notchSurfacePrimaryText
    }

    var body: some View {
        let metrics = layout?.metrics ?? .single
        let hidesHeader = layout?.isSplit ?? false
        let notchWrap = layout?.notchWrap
        let isCollapsedPaired = hidesHeader && !isPreview && droplet.isShelfCollapsed

        VStack(alignment: .leading, spacing: 0) {
            if isCollapsedPaired {
                Color.clear
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                if hidesHeader {
                    if let wrap = notchWrap {
                        Color.clear
                            .frame(maxWidth: .infinity)
                            .frame(height: wrap.headerHeight)
                            .preference(key: ShelfWidgetHeaderPresenceKey.self, value: true)
                    }
                } else {
                    topActionRow(notchWrap: notchWrap, metrics: metrics)
                }

                LyricsViewportHost(
                    song: droplet.controller.song,
                    browseState: browseState,
                    isOpen: isStageOpen,
                    inkBase: inkBase,
                    onRetry: { droplet.controller.retryLyrics() },
                    onSeek: { droplet.controller.seek(to: $0) }
                )
                .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity, alignment: .topLeading)
                .padding(.top, hidesHeader ? 0 : metrics.sectionSpacing)
            }
        }
        .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity, alignment: .topLeading)
        .dropletContextMenu("Better Lyrics") { contextMenuItems }
        .onAppear { syncVisibility(isVisibleOnScreen) }
        .onChange(of: isVisibleOnScreen) { _, visible in syncVisibility(visible) }
        .onDisappear {
            syncVisibility(false)
            browseState.cancelTimers()
        }
    }

    @ViewBuilder
    private func topActionRow(notchWrap: ShelfWidgetNotchWrap?, metrics: DroppyWidgetMetrics) -> some View {
        Group {
            if let wrap = notchWrap {
                HStack(alignment: .center, spacing: 0) {
                    Color.clear
                        .frame(maxWidth: wrap.bandWidth, alignment: .leading)
                    Spacer(minLength: 0)
                    HStack(spacing: metrics.controlSpacing) {
                        headerControls
                    }
                    .environment(\.droppyWashControlSize, metrics.headerControlSize)
                    .frame(maxWidth: wrap.bandWidth, alignment: .trailing)
                }
                .frame(maxWidth: .infinity)
                .frame(height: wrap.headerHeight, alignment: .top)
            } else {
                HStack(spacing: metrics.controlSpacing) {
                    Spacer(minLength: 0)
                    headerControls
                }
                .environment(\.droppyWashControlSize, metrics.headerControlSize)
                .frame(maxWidth: .infinity)
                .frame(height: metrics.headerHeight)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .preference(key: ShelfWidgetHeaderPresenceKey.self, value: true)
    }

    @ViewBuilder
    private var headerControls: some View {
        Button {
            droplet.toggleShelfPin()
        } label: {
            Image(systemName: droplet.isShelfPinned ? "pin.fill" : "pin")
        }
        .buttonStyle(DroppyWashButtonStyle(tone: droplet.isShelfPinned ? .accent(.accentColor) : .neutral))
        .help(droplet.isShelfPinned ? "Unpin shelf" : "Keep shelf open")
        .accessibilityLabel(droplet.isShelfPinned ? "Unpin shelf" : "Keep shelf open")

        Button {
            droplet.togglePopOutWindow()
        } label: {
            Image(systemName: droplet.isPopOutOpen ? "macwindow" : "arrow.up.right.square")
        }
        .buttonStyle(DroppyWashButtonStyle(tone: droplet.isPopOutOpen ? .accent(.accentColor) : .neutral))
        .help(droplet.isPopOutOpen ? "Close pop-out window" : "Pop out lyrics window")
        .accessibilityLabel(droplet.isPopOutOpen ? "Close pop-out window" : "Pop out lyrics window")
    }

    private var contextMenuItems: [DropletLiquidMenuItem] {
        [
            DropletLiquidMenuItem(
                title: droplet.isMiniPlayerOpen ? "Close mini player" : "Open mini player",
                systemImage: "play.rectangle.fill"
            ) {
                droplet.toggleMiniPlayer()
            },
            DropletLiquidMenuItem(
                title: droplet.isPopOutOpen ? "Close pop-out window" : "Open pop-out window",
                systemImage: "arrow.up.right.square"
            ) {
                droplet.togglePopOutWindow()
            },
            DropletLiquidMenuItem(
                title: droplet.isShelfPinned ? "Unpin shelf" : "Keep shelf open",
                systemImage: droplet.isShelfPinned ? "pin.slash" : "pin",
                isSelected: droplet.isShelfPinned
            ) {
                droplet.toggleShelfPin()
            },
            DropletLiquidMenuItem(
                title: "Refresh lyrics",
                systemImage: "arrow.clockwise",
                beginsGroup: true
            ) {
                droplet.controller.retryLyrics()
            },
            DropletLiquidMenuItem(
                title: "Settings…",
                systemImage: "gearshape"
            ) {
                droplet.openSettings()
            },
        ]
    }

    private func syncVisibility(_ visible: Bool) {
        guard visible != isRegisteredVisible else { return }
        isRegisteredVisible = visible
        if visible {
            droplet.controller.registerVisibleSurface(surfaceToken, isShelfWidget: true)
        } else {
            droplet.controller.unregisterVisibleSurface(surfaceToken, isShelfWidget: true)
            browseState.resetLyricsBrowse(animated: false)
        }
    }
}
