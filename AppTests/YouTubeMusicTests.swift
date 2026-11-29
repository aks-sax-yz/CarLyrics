import XCTest
@testable import CarLyrics

/// The YouTube Music clock against the sequences seen on the phone (2026-11-26 tests).
final class YouTubeMusicTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_000_000)
    private func at(_ s: Double) -> Date { t0.addingTimeInterval(s) }
    private func song(_ id: String) -> YTMTimeline.Song { .init(id: id, title: id, artist: "A", durationMs: 200_000) }

    /// A timeline that saw `a` start at t0 and is playing it.
    private func playingA() -> YTMTimeline {
        var tl = YTMTimeline()
        _ = tl.history(song("a"), at: at(-100)) // the first answer after launch: no timing
        tl.signal(at: at(-50), playState: true)
        tl.setPlaying(true, at: at(-50))
        tl.signal(at: at(0), playState: false) // tapped a new song: lock screen signal
        XCTAssertTrue(tl.history(song("a2"), at: at(1.3)))
        _ = tl.history(song("a"), at: at(2)) // a flip back: ignored
        return tl
    }

    func testNewSongIsTimedFromItsSignalAndFlipsBackAreIgnored() {
        let tl = playingA()
        XCTAssertEqual(tl.song?.id, "a2")
        XCTAssertEqual(tl.positionMs(at: at(10)), 10_000)
        XCTAssertTrue(tl.positionKnown)
    }

    /// 18:35 drive log: a late "controls changed" 0.6 s after Janice STFU came in let history's flip back to Panda in.
    func testTheLateSignalAfterAChangeDoesNotLetAFlipBackIn() {
        var tl = playingA() // a2 accepted at 1.3
        tl.signal(at: at(1.9), playState: false) // artwork
        XCTAssertFalse(tl.history(song("a"), at: at(7)))
        XCTAssertEqual(tl.song?.id, "a2")
    }

    func testGoingBackToThePreviousSongNeedsASignal() {
        var tl = playingA()
        tl.signal(at: at(30), playState: false) // "previous"
        XCTAssertTrue(tl.history(song("a"), at: at(31)))
        XCTAssertEqual(tl.positionMs(at: at(35)), 5_000)
    }

    func testPauseAndResumeUseTheSignalMoments() {
        var tl = playingA()
        tl.signal(at: at(20), playState: true)
        tl.setPlaying(false, at: at(20.6)) // the other-audio flag lags the signal
        XCTAssertEqual(tl.positionMs(at: at(25)), 20_000)
        tl.signal(at: at(40), playState: true)
        tl.setPlaying(true, at: at(41))
        tl.settle(at: at(50)) // explained by the resume: still known
        XCTAssertEqual(tl.positionMs(at: at(50)), 30_000)
    }

    func testUnexplainedPlayStateSignalIsADrag() {
        var tl = playingA()
        tl.signal(at: at(20), playState: true) // drag that rebuffers
        tl.settle(at: at(23))
        XCTAssertTrue(tl.positionKnown) // not yet: a skip's history may still come
        tl.settle(at: at(24.1))
        XCTAssertFalse(tl.positionKnown)
        tl.seeked(toMs: 60_000, at: at(30)) // a tapped line
        tl.signal(at: at(30.5), playState: true) // our own jump's signal
        tl.settle(at: at(40))
        XCTAssertEqual(tl.positionMs(at: at(40)), 70_000)
    }

    /// 2026-11-28 log: iOS's other-audio flag stayed on through a YouTube Music pause (DIE TRYING, 02:29),
    /// so the place was lost and the resume asked for a tap.
    func testAPauseTheFlagMissesKeepsThePlaceForTheResume() {
        var tl = playingA()
        tl.signal(at: at(20), playState: true) // paused; the flag stays on
        tl.signal(at: at(20.08), playState: false) // its pair, 80 ms later (a call, 2026-11-28 18:39)
        tl.setPlaying(true, at: at(20.5))
        tl.settle(at: at(24.1))
        XCTAssertFalse(tl.positionKnown) // it may have been a drag: still ask
        XCTAssertEqual(tl.positionMs(at: at(30)), 20_000)
        tl.setPlaying(true, at: at(35)) // the flag alone doesn't resume
        XCTAssertEqual(tl.positionMs(at: at(36)), 20_000)
        tl.signal(at: at(40), playState: true) // play
        tl.setPlaying(true, at: at(40.5))
        XCTAssertTrue(tl.positionKnown)
        XCTAssertEqual(tl.positionMs(at: at(50)), 30_000)
    }

    /// Back and forth with Apple Music (02:40–02:43): it stops YouTube Music, and its own signals don't resume it.
    func testAppleMusicInBetweenKeepsYouTubeMusicsPlace() {
        var tl = playingA() // a2 from t0
        tl.signal(at: at(60), playState: true) // Apple Music starts
        tl.setPlaying(false, at: at(60.4)) // seen playing: YouTube Music stopped
        tl.signal(at: at(90), playState: true) // Apple Music paused
        tl.setPlaying(true, at: at(90.5), otherSourceAt: at(89.8))
        tl.settle(at: at(95))
        XCTAssertEqual(tl.positionMs(at: at(100)), 60_000)
        XCTAssertTrue(tl.positionKnown)
        tl.signal(at: at(120), playState: true) // YouTube Music plays again
        tl.setPlaying(true, at: at(120.5), otherSourceAt: at(89.8))
        XCTAssertEqual(tl.positionMs(at: at(130)), 70_000)
    }

    func testSlowHistoryAfterASkipStillTimesTheSongFromTheSkip() {
        var tl = playingA()
        tl.signal(at: at(20), playState: true)
        tl.settle(at: at(25)) // history is late: unknown for now
        XCTAssertFalse(tl.positionKnown)
        XCTAssertTrue(tl.history(song("b"), at: at(40)))
        XCTAssertEqual(tl.positionMs(at: at(41)), 21_000)
    }

    func testASongThatRunsOutStartsOverOnlyFromASignal() {
        var tl = playingA() // a2 from t0, 200 s long
        XCTAssertEqual(tl.songSince, at(1.3))
        tl.signal(at: at(200.6), playState: false) // repeat
        tl.settle(at: at(201))
        XCTAssertEqual(tl.positionMs(at: at(210.6)), 10_000)
        tl.settle(at: at(401)) // no signal this time: other audio isn't proof, so unknown
        XCTAssertFalse(tl.positionKnown)
        tl.relaunched()
        XCTAssertEqual(tl.songSince, at(1.3)) // Auto still knows how old this song is

        var early = playingA()
        early.signal(at: at(199), playState: true) // the change, a second before our clock's end
        early.settle(at: at(200.2))
        early.settle(at: at(205)) // explained: no drag
        XCTAssertEqual(early.positionMs(at: at(209)), 10_000)
        XCTAssertTrue(early.positionKnown)
    }

    /// Auto's gate, against the 2026-11-27 log and the one-song-in-every-app test.
    func testYouTubeMusicLeadsOnlyAfterSomethingAppleMusicAndSpotifyDidNotCause() {
        let lead = NowPlayingCoordinator.youTubeMayLead
        let lastNight = at(-50_000)
        // Apple Music paused (its own signal 0.5 s after its last reading): last night's song stays out.
        XCTAssertFalse(lead(lastNight, at(0.5), at(0)))
        // The same song played again in YouTube Music: history unchanged, but a play signal 8 s later.
        XCTAssertTrue(lead(lastNight, at(8), at(0)))
        // A new song in YouTube Music's history, before its signal is even seen.
        XCTAssertTrue(lead(at(5), .distantPast, at(0)))
        // Back to Apple Music: its reading moves past both.
        XCTAssertFalse(lead(at(5), at(8), at(20)))
    }

    /// The lock screen's head start: the median draw delay plus half the slide, within 0.2–2 s.
    func testSlideLeadIsTheMedianDrawDelayPlusHalfTheSlide() {
        let lead = NowPlayingCoordinator.slideLead(fromDrawDelays:)
        XCTAssertEqual(lead([0.1, 0.9, 0.2]), 0.425, accuracy: 0.001) // one slow draw doesn't move it
        XCTAssertEqual(lead([0]), 0.225, accuracy: 0.001)
        XCTAssertEqual(lead([2.9, 2.8, 2.7]), 2, accuracy: 0.001)
    }

    func testTimedLyricsParsing() throws {
        let row = { (t: String, at: String, end: String) -> [String: Any] in
            ["lyricLine": t, "cueRange": ["startTimeMilliseconds": at, "endTimeMilliseconds": end, "metadata": ["id": "0"]]]
        }
        let json: [String: Any] = ["contents": ["elementRenderer": ["newElement": ["type": ["componentType": ["model": [
            "timedLyricsModel": ["lyricsData": ["timedLyricsData": [
                row("Emiliana, it's been so long since you texted me", "10", "3140"), row("♪", "3140", "3150"),
                row("I finally took a break", "3150", "6990"), row("You say what my work means", "6990", "10810")]]]]]]]]]]
        let lyrics = try XCTUnwrap(YouTubeMusicSource.timedLyrics(fromBrowse: json))
        XCTAssertEqual(lyrics.lines.map(\.timeMs), [10, 3150, 6990])
        XCTAssertEqual(lyrics.lines.first?.endMs, 3140)
        XCTAssertTrue(lyrics.isSynced)
        XCTAssertEqual(lyrics.source, "youtube")
        XCTAssertNil(YouTubeMusicSource.timedLyrics(fromBrowse: ["contents": ["plain": "lyrics"]]))
    }

    func testRelaunchNeverGuesses() {
        var tl = playingA()
        tl.stopped(at: at(60)) // CarPlay disconnect
        XCTAssertEqual(tl.positionMs(at: at(99)), 60_000)
        tl.relaunched()
        tl.setPlaying(true, at: at(500)) // already playing when Car Lyrics came back: missed the resume
        XCTAssertFalse(tl.positionKnown)

        var seen = playingA()
        seen.stopped(at: at(60))
        seen.relaunched()
        seen.signal(at: at(500), playState: true) // the resume, seen
        seen.setPlaying(true, at: at(500.5))
        XCTAssertEqual(seen.positionMs(at: at(510)), 70_000)
    }

    func testHistoryParsing() throws {
        let item: [String: Any] = [
            "musicResponsiveListItemRenderer": [
                "playlistItemData": ["videoId": "XfEMj-z3TtA"],
                "thumbnail": ["musicThumbnailRenderer": ["thumbnail": ["thumbnails": [
                    ["url": "https://lh3.googleusercontent.com/x=w60-h60-l90-rj"], ["url": "https://lh3.googleusercontent.com/x=w120-h120-l90-rj"]]]]],
                "flexColumns": [
                    ["musicResponsiveListItemFlexColumnRenderer": ["text": ["runs": [["text": "STAY"]]]]],
                    ["musicResponsiveListItemFlexColumnRenderer": ["text": ["runs": [
                        ["text": "The Kid LAROI", "navigationEndpoint": [:]], ["text": " & "],
                        ["text": "Justin Bieber", "navigationEndpoint": [:]]]]]],
                    ["musicResponsiveListItemFlexColumnRenderer": ["text": ["runs": [["text": "STAY"]]]]],
                ],
                "fixedColumns": [["musicResponsiveListItemFixedColumnRenderer": ["text": ["runs": [["text": "2:22"]]]]]],
            ],
        ]
        let json: [String: Any] = ["contents": ["singleColumnBrowseResultsRenderer": ["tabs": [["tabRenderer": ["content": [
            "sectionListRenderer": ["contents": [["musicShelfRenderer": ["title": ["runs": [["text": "Today"]]], "contents": [item]]]]]]]]]]]]
        let s = try XCTUnwrap(YouTubeMusicSource.song(fromHistory: json))
        XCTAssertEqual(s.id, "XfEMj-z3TtA")
        XCTAssertEqual(s.title, "STAY")
        XCTAssertEqual(s.artist, "The Kid LAROI, Justin Bieber")
        XCTAssertEqual(s.album, "STAY")
        XCTAssertEqual(s.durationMs, 142_000)
        XCTAssertEqual(s.artworkURL, "https://lh3.googleusercontent.com/x=w544-h544-l90-rj")
        XCTAssertEqual(YouTubeMusicSource.durationMs("1:02:03"), 3_723_000)
        XCTAssertNil(YouTubeMusicSource.durationMs("3:3x"))
    }
}
