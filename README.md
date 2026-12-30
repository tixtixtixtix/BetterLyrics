# Better Lyrics

> [!NOTE]
> **AI Disclosure:** This project is built with AI assistance. Code and documentation are developed using AI tools under human direction and testing.

![Better Lyrics for Droppy](Assets/bento.png)

Expanded multi-line word-synced lyrics for Droppy's shelf and a resizable floating Picture-in-Picture pop-out window.

A Droplet for [Droppy](https://getdroppy.app), built with [DroppyKit](https://getdroppy.app/docs/droppykit).

## What it does

- **Expanded word-synced lyrics on the shelf.** Displays smooth continuous word-by-word phrase sweeps, smaller bracket-stripped background vocals, left-and-right multi-singer duet alignment, and true overlapping-line unblur directly inside Droppy's shelf widget—and collapses cleanly on paired shelves when no lyrics are available.
- **Picture-in-Picture pop-out window.** Detach the lyrics stage into a resizable floating window styled with Droppy's panel surface:
  - Snaps smoothly across a 3×3 screen grid (corners, edges, and center) plus the empty space beside the Dock (resize down to a compact strip; hold `⌘` while dragging to place freely anywhere).
  - Drag past the left or right screen edge to stash it into a sleek clickable/draggable chevron tab.
  - Toggle from anywhere with a configurable global keyboard shortcut.
- **Trackpad browsing and tap-to-seek.** Scroll through lyrics freely with two-finger trackpad scrolling (clearing line blur while browsing and returning smoothly to live playback after 2.5 seconds), or click any synced line to jump straight to that timestamp in Apple Music or Spotify.
- **Multi-provider word-sync waterfall.** Races **Unison**, **Better Lyrics API**, **Boidu**, and **LyricsPlus** in parallel for word-timed TTML lyrics with **LRCLIB** synced/plain fallback, showing per-track provider (and Unison submitter) attribution at the end of the lyrics.
- **Low-CPU GPU rendering.** Pre-rasterizes lyric blocks once and animates word sweeps directly on CoreAnimation / WindowServer GPU layers with event-driven line transitions and zero idle CPU when hidden or stashed.

## Install

1. Download `BetterLyrics.droplet.zip` from [Releases](https://github.com/tixtixtixtix/BetterLyrics/releases/latest) and unzip it.
2. Drop `BetterLyrics.droplet` into **Droppy Settings → Droplet Store → Local droplets** (requires Droppy 17.0 or later).
3. Add **Better Lyrics** to your shelf from the widget picker, start playing a track in **Apple Music**, **Spotify**, **Kaset**, or **KasetPlus**, and grant Automation access when macOS prompts.

## Settings

- **Keep shelf open while playing.** Holds Droppy's shelf open while Better Lyrics is visible and music is actively playing.
- **Float pop-out window on top.** Keeps the pop-out lyrics window above other application windows.
- **Sources.** Choose whether Better Lyrics observes Apple Music, Spotify, Kaset, and KasetPlus.
- **Credits.** Direct links to every lyrics provider's website and repository.

## Privacy

- **Network (`network-client`).** Sends only the active song title, artist, album, duration, and (for Kaset / KasetPlus) YouTube video ID to `unison.betterlyrics.org`, `api.betterlyrics.org`, `lyrics-api.boidu.dev`, `lyricsplus.binimum.org`, and `lrclib.net` to look up lyrics.
- **Automation (`apple-events`).** Queries running music players (Apple Music, Spotify, Kaset, and KasetPlus) for active track metadata and playback position, and sends seek commands when you click a lyric line.
- **Shelf (`shelf-read`, `shelf-write`).** Pauses polling and animations whenever the shelf is closed, and optionally holds the shelf open while watching lyrics.
- **Shortcuts (`global-shortcuts`).** Registers an optional shortcut to toggle the pop-out lyrics window.
- No personal data is stored outside Droppy's droplet preferences, and no telemetry or analytics are collected.

## Credits

- [Unison](https://unison.betterlyrics.org) ([GitHub](https://github.com/better-lyrics/unison)) — community-submitted word-synced TTML lyrics (individual submitters are credited at the end of each track's lyrics).
- [Better Lyrics](https://betterlyrics.org) ([GitHub](https://github.com/better-lyrics/api)) — synchronized TTML lyrics API.
- [LyricsPlus](https://github.com/ibratabian17/LyricsPlus) — multi-source word-synced TTML lyrics backend.
- [LRCLIB](https://lrclib.net) ([GitHub](https://github.com/tranxuanthang/lrclib)) — open synced and plain lyrics catalog.

## License

MIT.
