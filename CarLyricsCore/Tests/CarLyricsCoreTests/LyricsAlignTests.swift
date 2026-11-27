import XCTest
@testable import CarLyricsCore

final class LyricsAlignTests: XCTestCase {
    private let texts = ["Emiliana, it's been so long since you texted me", "I finally took a break and now I feel like I'm on fire",
                         "You say what my work means to me will one day be the end", "They tried to kill me once, but darling you just saved me",
                         "Call my phone and say you need me, baby", "I'm so green, you gotta teach me, baby",
                         "From Vancouver, you a B.C. baby", "Reach me, baby"]
    private func lyrics(_ times: [Int], _ texts: [String]) -> TimedLyrics {
        TimedLyrics(lines: zip(times, texts).map { LyricsLine(timeMs: $0, text: $1) }, isSynced: true)
    }

    func testSameCopyIsZeroAndAShiftedCopyIsItsShift() {
        let apple = lyrics([530, 3690, 7400, 11240, 17600, 21300, 25000, 28000], texts)
        // Janice STFU: LyricFind ~0.43s ahead of Apple, the same recording.
        XCTAssertEqual(LyricsAlign.offsetMs(apple: apple, own: lyrics(apple.lines.map { $0.timeMs - 430 }, texts)), 0)
        // A copy with 1.6s more intro, and one line's words written differently.
        var shifted = texts
        shifted[2] = "You say what my work means to me will one day be the end (yeah)"
        XCTAssertEqual(LyricsAlign.offsetMs(apple: apple, own: lyrics(apple.lines.map { $0.timeMs + 1_600 }, shifted)), 1_600)
    }

    func testDisagreeingOrTooFewLinesGiveNothing() {
        let apple = lyrics([530, 3690, 7400, 11240, 17600, 21300, 25000, 28000], texts)
        XCTAssertNil(LyricsAlign.offsetMs(apple: apple, own: lyrics([0, 9000, 1000, 20000, 3000, 40000, 5000, 60000], texts)))
        XCTAssertNil(LyricsAlign.offsetMs(apple: apple, own: lyrics([530, 3690], Array(texts.prefix(2)))))
    }
}
