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
- **Trackpad browsing and tap-to-seek.** Browse with two-finger scrolling, click a synced lyric, or drag the mini player’s timeline to jump to a timestamp. Seeking works with Apple Music and Spotify, and requires a Kaset or KasetPlus build that exposes seeking over Apple Events.
- **Multi-provider word-sync waterfall.** Races **Unison**, **Better Lyrics API**, **Boidu**, and **LyricsPlus** in parallel for word-timed TTML lyrics with **LRCLIB** synced/plain fallback, showing per-track provider (and Unison submitter) attribution at the end of the lyrics.
- **Low-CPU GPU rendering.** Pre-rasterizes lyric blocks once and animates word sweeps directly on CoreAnimation / WindowServer GPU layers with event-driven line transitions and zero idle CPU when hidden or stashed.

## Install

1. Download `BetterLyrics.droplet.zip` from [Releases](https://github.com/tixtixtixtix/BetterLyrics/releases/latest) and unzip it.
2. Drop `BetterLyrics.droplet` into **Droppy Settings → Droplet Store → Local droplets** (requires Droppy 17.0 or later).
3. Add **Better Lyrics** to your shelf from the widget picker, start playing a track in **Apple Music**, **Spotify**, **Kaset**, or **KasetPlus**, and grant Automation access when macOS prompts.

## Settings

- **Lyrics** controls shelf behaviour, font weight, backing vocals and held words. Glow ranges from 0% to 300%. Expand Instrumental dots to change their size, spacing and pulse.
- **Pop-out** controls the floating lyrics window, its font size, pinning and shortcut.
- **Mini player** controls the player size, expanded background, pinning, shortcut and playback buttons. Hold Option to use the alternate buttons.
- **Low power** lets you choose which effects to simplify and when: always, never, with Droppy’s Low Battery Mode, or with macOS Low Power Mode. The defaults use a preset waveform, line-by-line highlights, no lyric blur or glow, still cover art and instrumental dots, and a slower progress refresh. Held lines can still lift.
- **Sources** shows the active app and lyrics provider. Reload retries the current track. You can choose which apps to follow and open the providers’ websites and repositories.

Preview plays a silent sample using the current song’s lyrics when available. The timing is illustrative and does not affect playback. If no lyrics are available, the sample uses “Amazing Grace”.

## Privacy

- **Network (`network-client`).** Sends the active song title, artist, album, duration, and (for Kaset / KasetPlus) YouTube video ID to `unison.betterlyrics.org`, `api.betterlyrics.org`, `lyrics-api.boidu.dev`, `lyricsplus.binimum.org`, and `lrclib.net` to look up lyrics.
- **Translations.** Translations are enabled by default. When embedded translations are missing, lyric text and language information may be sent to Google Translate or MyMemory. Turn off translations in Lyrics settings to disable these requests.
- **Artwork.** Track metadata may be sent to iTunes Search for artwork and explicit labels. Artwork and motion previews may be retrieved from Apple Music and player-provided URLs.
- **Live waveform.** The waveform analyzes system audio locally, including audio from other apps. Audio samples are not uploaded. Select the preset waveform in Low power and set activation to Always to avoid live analysis.
- **Automation (`apple-events`).** Reads metadata, playback state and supported track lists, and sends player controls. Apple Music shows playlist order, not the shuffled or edited Up Next queue. Kaset queue support depends on the build. Removing a track by video ID can remove every queued copy except the current entry.
- **Shelf (`shelf-read`, `shelf-write`).** Tracks shelf visibility and optionally holds the shelf open while watching lyrics. Floating players and background monitoring can keep playback checks active when the shelf is closed.
- **Shortcuts (`global-shortcuts`).** Registers an optional shortcut to toggle the pop-out lyrics window.
- Better Lyrics does not collect telemetry or analytics. External services have their own privacy policies.

## Credits

- [Unison](https://unison.betterlyrics.org) ([GitHub](https://github.com/better-lyrics/unison)) — community-submitted word-synced TTML lyrics (individual submitters are credited at the end of each track's lyrics).
- [Better Lyrics](https://betterlyrics.org) ([GitHub](https://github.com/better-lyrics/api)) — synchronized TTML lyrics API.
- [LyricsPlus](https://github.com/ibratabian17/LyricsPlus) — multi-source word-synced TTML lyrics backend.
- [LRCLIB](https://lrclib.net) ([GitHub](https://github.com/tranxuanthang/lrclib)) — open synced and plain lyrics catalog.

## License

MIT.
