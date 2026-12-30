# Changelog

## [1.0.1] - 2026-12-30

- Added support for both **Kaset** (`com.sertacozercan.Kaset`) and **KasetPlus** (`com.sertacozercan.KasetPlus`) by targeting each player's main process PID directly (resolving `-1712` Apple Event timeouts), allowing macOS's one-time Automation prompt on first query, reading top-level track duration when `currentTrack.duration` is `0`, skipping ads (`isAd`), and using sub-second clock sync for floating-point positions.
- Preserved the pop-out lyrics window's open state across Droppy restarts so it automatically reopens at its saved position and size on relaunch unless explicitly closed.

## [1.0.0] - 2026-12-30

- Added an expanded multi-line word-synced lyrics widget for Droppy's shelf in both solo and paired layouts, matching Now Playing height and collapsing cleanly on paired shelves when no lyrics are available.
- Added a resizable floating Picture-in-Picture pop-out lyrics window with 3×3 screen snapping, Dock-side compact sizing, `⌘`-drag free placement, off-screen edge stashing with a reveal chevron tab, macOS tiling opt-out, and an optional global shortcut.
- Added GPU-accelerated CoreAnimation word-by-word phrase sweeps, bracket-stripped background vocals, left-and-right duet alignment, overlapping-line unblur, event-driven line transitions, trackpad browsing with auto-return, and click-to-seek for Apple Music, Spotify, and Kaset.
- Added parallel multi-provider TTML lookup across Unison, Better Lyrics API, Boidu, and LyricsPlus with LRCLIB fallback, per-track provider & Unison submitter credits, and Settings controls with provider attribution links.
