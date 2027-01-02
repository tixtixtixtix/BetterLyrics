// Offline checks: swiftc -parse-as-library Sources/BetterLyrics/Core/{LowPowerOption,PlaybackModel,Lyrics,LyricsTranslator}.swift Tests/Stability.swift -o /tmp/bl-stability && /tmp/bl-stability
import Foundation

@main struct Stability {
    @MainActor static func main() async {
        let timed = LyricsClient.parseLRC("[00:01]first<00:02> second<00:03> third")!
        precondition(timed.lines[0].text == "first second third")
        precondition(timed.lines[0].words.count == 3)
        let gap = LyricsClient.parseLRC("[00:01]first\n[00:15]next")!
        precondition(gap.instrumentalInterlude(at: 8)?.upcomingLineIndex == 1)
        let xml = "<tt><body><p begin='10s' end='20s'><span begin='10s'>one </span><span begin='12s'>two</span></p><p begin='12s' end='14s'>other</p><p begin='25s'>next</p></body></tt>"
        let lines = LyricsClient.parseTTML(xml).0
        precondition(lines[0].spans.map(\.end) == [12,20])
        precondition(LyricsClient.parseTTML(String(xml.dropLast(5))).0.isEmpty)
        let duet = LyricsState.loaded(lines, synced: true)
        precondition(duet.activeIndices(at: 13) == [0,1])
        precondition(duet.activeIndices(at: 16) == [0])
        precondition(duet.instrumentalInterlude(at: 16) == nil)
        precondition(duet.activeIndex(at: 20.4) == 0)
        precondition(abs((duet.nextTransitionTime(after: 20.4) ?? 0) - 20.79) < 0.001)
        precondition(duet.instrumentalInterlude(at: 22)?.start == 20.85)
        let a = LyricsPlaybackModel(), b = LyricsPlaybackModel()
        a.lyrics = duet; b.lyrics = timed
        precondition(a.lyricsRevision != b.lyricsRevision)
        for song in [a,b] {
            let layout = LyricsLayout.cached(for: song.lyrics.lines, revision: song.lyricsRevision, width: 300)
            precondition(layout.lines.count == song.lyrics.lines.count)
        }
        let key = LyricsClient.cacheKey(title: "test", artist: "artist", videoID: nil, duration: 180)
        precondition(key != LyricsClient.cacheKey(title: "test", artist: "artist", videoID: nil, duration: 200))
        precondition(key != LyricsClient.cacheKey(title: "test (live)", artist: "artist", videoID: nil, duration: 180))
        let native = [LyricLine(id: 0, start: 0, end: 1, text: "test", spans: [], embeddedTranslations: ["zh-hant":"測試", "zh-hans":"测试"])]
        let result = await LyricsTranslator.translate(lines: native, trackKey: key, language: .chineseTraditional)
        precondition(result.translations[0] == "測試")
        precondition(LyricsTranslator.cached(trackKey: key, language: .chineseTraditional, lines: lines) == nil)
        a.isPlaying = true; a.playbackRate = 0; a.move(to: 7)
        precondition(a.position(at: .now.addingTimeInterval(2)) == 7 && !a.clockRunning)
        print("Stability checks passed")
    }
}
