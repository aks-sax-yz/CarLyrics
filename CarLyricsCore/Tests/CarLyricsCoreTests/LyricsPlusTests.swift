import XCTest
@testable import CarLyricsCore

final class LyricsPlusTests: XCTestCase {
    func testParsesWordSyllablesMergesMultiSyllableWordsAndDropsBackground() throws {
        let json = """
        {
          "type": "Word",
          "metadata": {
            "source": "Apple",
            "title": "Blinding Lights",
            "artist": "The Weeknd",
            "totalDuration": "3:21.570"
          },
          "lyrics": [
            {
              "time": 30189,
              "duration": 2340,
              "text": "for long enough",
              "syllabus": [
                {"time": 30189, "duration": 200, "text": "for "},
                {"time": 30389, "duration": 300, "text": "long "},
                {"time": 31839, "duration": 157, "text": "e"},
                {"time": 31996, "duration": 533, "text": "nough"}
              ]
            },
            {
              "time": 139610,
              "duration": 4199,
              "text": "let you know (Back to let you know)",
              "syllabus": [
                {"time": 140906, "duration": 322, "text": "let "},
                {"time": 141228, "duration": 217, "text": "you "},
                {"time": 141445, "duration": 816, "text": "know "},
                {"time": 141720, "duration": 434, "text": "(Back ", "isBackground": true},
                {"time": 142889, "duration": 920, "text": "know)", "isBackground": true}
              ]
            },
            {
              "time": 150000,
              "duration": 1000,
              "text": "(Ooh)",
              "syllabus": [
                {"time": 150000, "duration": 1000, "text": "(Ooh)", "isBackground": true}
              ]
            }
          ]
        }
        """

        let parsed = try XCTUnwrap(LyricsPlusClient.parse(Data(json.utf8), expectedDurationMs: 200_040, wordsOnly: true))
        XCTAssertTrue(parsed.isSynced)
        XCTAssertEqual(parsed.source, "lyricsplus(apple)")
        XCTAssertEqual(parsed.lines.count, 2) // pure background line dropped

        // Multi-syllable word "e" + "nough" merged with start of first and end of last
        let line0 = parsed.lines[0]
        XCTAssertEqual(line0.text, "for long enough")
        XCTAssertEqual(line0.words?.map(\.text), ["for", "long", "enough"])
        XCTAssertEqual(line0.words?[2].timeMs, 31_839)
        XCTAssertEqual(line0.words?[2].endMs, 32_529)
        XCTAssertEqual(line0.endMs, 32_529)

        // Background vocal syllables dropped from foreground line
        let line1 = parsed.lines[1]
        XCTAssertEqual(line1.text, "let you know")
        XCTAssertEqual(line1.words?.map(\.text), ["let", "you", "know"])
        XCTAssertEqual(line1.endMs, 142_261)
    }

    func testRejectsWrongVersionByDurationDelta() {
        let json = """
        {
          "type": "Word",
          "metadata": { "source": "Apple", "totalDuration": "4:10.000" },
          "lyrics": [
            {"time": 1000, "duration": 1000, "text": "Hello", "syllabus": [{"time": 1000, "duration": 1000, "text": "Hello"}]}
          ]
        }
        """
        // 250s vs 200s (50s off): rejected
        XCTAssertNil(LyricsPlusClient.parse(Data(json.utf8), expectedDurationMs: 200_000, wordsOnly: true))
        // 250s vs 246s (4s off): accepted
        XCTAssertNotNil(LyricsPlusClient.parse(Data(json.utf8), expectedDurationMs: 246_000, wordsOnly: true))
    }

    func testWordsOnlyRejectsLineSyncedPayload() {
        let json = """
        {
          "type": "Line",
          "metadata": { "source": "Musixmatch", "totalDuration": "3:20.000" },
          "lyrics": [
            {"time": 1000, "duration": 2000, "text": "Only line timing", "syllabus": []}
          ]
        }
        """
        XCTAssertNil(LyricsPlusClient.parse(Data(json.utf8), expectedDurationMs: 200_000, wordsOnly: true))
        let lineOnly = LyricsPlusClient.parse(Data(json.utf8), expectedDurationMs: 200_000, wordsOnly: false)
        XCTAssertEqual(lineOnly?.lines.map(\.text), ["Only line timing"])
        XCTAssertNil(lineOnly?.lines.first?.words)
    }

    func testRequestBuildsQueryParameters() {
        let client = LyricsPlusClient()
        let track = NowPlayingTrack(
            title: "Blinding Lights",
            artist: "The Weeknd",
            album: "After Hours",
            durationMs: 200_400,
            source: .spotify,
            catalogID: "0VjIjW4GlUZAMYd2vXMi3b",
            isrc: "USUG11904206"
        )
        let req = client.request(baseURL: URL(string: "https://lyricsplus.binimum.org")!, for: track, includeISRC: true)
        let comps = URLComponents(url: req.url!, resolvingAgainstBaseURL: false)
        let map = Dictionary(uniqueKeysWithValues: (comps?.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        XCTAssertEqual(comps?.path, "/v2/lyrics/get")
        XCTAssertEqual(map["title"], "Blinding Lights")
        XCTAssertEqual(map["artist"], "The Weeknd")
        XCTAssertEqual(map["album"], "After Hours")
        XCTAssertEqual(map["duration"], "200")
        XCTAssertEqual(map["isrc"], "USUG11904206")
        XCTAssertEqual(map["source"], LyricsPlusClient.defaultSourceOrder)

        let noISRC = client.request(baseURL: URL(string: "https://lyricsplus.binimum.org")!, for: track, includeISRC: false)
        XCTAssertFalse(noISRC.url!.absoluteString.contains("isrc="))
    }

    func testKPoeErrorPayloadDistinguishesGenuine404FromWorkerError() {
        XCTAssertTrue(LyricsPlusClient.isKPoeErrorPayload(Data(#"{"error":{"status":404,"message":"Lyrics not found"}}"#.utf8)))
        XCTAssertFalse(LyricsPlusClient.isKPoeErrorPayload(Data("error code: 1042".utf8)))
        XCTAssertFalse(LyricsPlusClient.isKPoeErrorPayload(Data("Payment required".utf8)))
    }

    func testCrossScriptAlignmentWorksBetweenRomanizedAndDevanagari() {
        let romanized = TimedLyrics(lines: [
            .init(timeMs: 10_000, text: "tum hi ho ab tum hi ho"),
            .init(timeMs: 16_000, text: "zindagi ab tum hi ho"),
            .init(timeMs: 22_000, text: "chhote mote mein ji rahe hain"),
            .init(timeMs: 28_000, text: "dhadkan aur mohabbat samajhna nahi"),
            .init(timeMs: 34_000, text: "accha bhai kitne rehti hain"),
        ], isSynced: true)
        let devanagariShifted = TimedLyrics(lines: [
            .init(timeMs: 11_500, text: "तुम ही हो अब तुम ही हो"),
            .init(timeMs: 17_500, text: "ज़िंदगी अब तुम ही हो"),
            .init(timeMs: 23_500, text: "छोटे मोटे में जी रहे हैं"),
            .init(timeMs: 29_500, text: "धड़कन और मोहब्बत समझना नहीं"),
            .init(timeMs: 35_500, text: "अच्छा भाई कितने रहती हैं"),
        ], isSynced: true)
        // Verify Hinglish romanization lets LyricsAlign measure the +1500ms master shift across scripts
        let offset = LyricsAlign.offsetMs(apple: romanized, own: devanagariShifted)
        XCTAssertEqual(offset, 1_500)
    }
}
