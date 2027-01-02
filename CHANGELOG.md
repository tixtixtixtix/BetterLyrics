# Changelog

## [1.6.1] - 2027-01-02

- Isolated lyric layouts and translations across tracks, corrected overlapping vocal timing, and improved LRC and TTML parsing.
- Added bounded retries for missing lyrics, translations and waveform startup. Kept cancelled requests and incomplete translations out of the cache.
- Separated player polling, queue reads, artwork processing and transport commands. Improved clock correction, buffering behavior and track handoffs.
- Made waveform publication nonblocking on lock contention and added ordered cleanup for partial tap startup and failed teardown.
- Clarified playlist and queue behavior, added confirmation for removing duplicate tracks, and corrected floating-window controls, accessibility and low-power behavior.
- Expanded the privacy disclosure and added offline regression checks.

## [1.3.4] - 2027-01-01

- Improved contrast in the expanded mini player by choosing foreground colours separately for the title, waveform, timeline, and playback controls, including on bright tinted artwork.
- Thickened the AutoMix rings and made them pulse inward to solid circles without brightening at the overlap.

## [1.3.2] - 2026-12-31

- Raised the glow limit to 300% and synced each letter’s lift to the lyric highlight.
- Adapted KasetPlus’s artwork colour sampling for the mini player and settings preview.
- The silent preview uses a short excerpt from the current track when available and falls back to “Amazing Grace”.
- Coalesced shelf and mini player layout changes to reduce repeated window resizing. Guarded the spectrum visualiser against unsupported formats and short buffers.
- Reduced mini player CPU work and idle wakeups, including when the window is covered or the waveform is silent.
- Doubled waveform response without softening peaks, matched mini and compact waveform colours to the progress bar, and added an estimated Apple Music transition cue with alternating inward pulses.
- Added album covers and a three-line actions menu to Up Next. Queue reordering still happens in the source app.
- Prepared timeline and lyric seeking for Kaset and KasetPlus builds that expose an Apple Events seek command. Existing builds without that command remain unsupported for seeking.

## [1.3.1] - 2026-12-31

- Reorganised settings into Lyrics, Pop-out, Mini player and Sources. Added a silent preview and separate resets for word effects and instrumental dots.

## [1.0.1] - 2026-12-30

- Added support for both **Kaset** (`com.sertacozercan.Kaset`) and **KasetPlus** (`com.sertacozercan.KasetPlus`) by targeting each player's main process PID directly (resolving `-1712` Apple Event timeouts), allowing macOS's one-time Automation prompt on first query, reading top-level track duration when `currentTrack.duration` is `0`, skipping ads (`isAd`), and using sub-second clock sync for floating-point positions.
- Preserved the pop-out lyrics window's open state across Droppy restarts so it automatically reopens at its saved position and size on relaunch unless explicitly closed.

## [1.0.0] - 2026-12-30

- Added an expanded multi-line word-synced lyrics widget for Droppy's shelf in both solo and paired layouts, matching Now Playing height and collapsing cleanly on paired shelves when no lyrics are available.
- Added a resizable floating Picture-in-Picture pop-out lyrics window with 3×3 screen snapping, Dock-side compact sizing, `⌘`-drag free placement, off-screen edge stashing with a reveal chevron tab, macOS tiling opt-out, and an optional global shortcut.
- Added GPU-accelerated CoreAnimation word-by-word phrase sweeps, bracket-stripped background vocals, left-and-right duet alignment, overlapping-line unblur, event-driven line transitions, trackpad browsing with auto-return, and click-to-seek for Apple Music, Spotify, and Kaset.
- Added parallel multi-provider TTML lookup across Unison, Better Lyrics API, Boidu, and LyricsPlus with LRCLIB fallback, per-track provider & Unison submitter credits, and Settings controls with provider attribution links.
