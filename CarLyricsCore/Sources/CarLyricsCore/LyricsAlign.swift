import Foundation

/// How far a service's own copy of a song sits from Apple's, read off the two sets of lyrics: Apple's are
/// word-timed to Apple's master, the service's line-timed to its own copy (Spotify: Musixmatch; YouTube
/// Music: LyricFind). Apple's lyrics shifted by this play in time with the service (Akshat's plan,
/// 2026-11-28: Apple's word timing, the service's clock).
public enum LyricsAlign {
    /// The median of (service − Apple) over lines with the same words, in ms; nil with under 5 such lines
    /// or a spread over 0.8s (they don't agree). Within ±0.7s it's 0: line-timed sources mark a line a
    /// little before its first syllable (LyricFind ran 0.43s ahead of Apple on Janice STFU, the same copy).
    /// ponytail: a fixed dead zone; learn each source's own lead if real copies turn out closer than 0.7s.
    public static func offsetMs(apple: TimedLyrics, own: TimedLyrics) -> Int? {
        guard apple.isSynced, own.isSynced, apple.lines.count >= 5, own.lines.count >= 5 else { return nil }
        let ownSets = own.lines.map { Set(Self.words($0.text)) }
        var diffs: [Int] = []
        var next = 0
        for line in apple.lines {
            let words = Self.words(line.text)
            guard words.count >= 3 else { continue } // "Ooh", "Yeah": too common to pair safely
            let appleSet = Set(words)
            for k in next..<min(next + 6, own.lines.count) where similar(appleSet, ownSets[k]) {
                diffs.append(own.lines[k].timeMs - line.timeMs)
                next = k + 1
                break
            }
        }
        guard diffs.count >= 5 else { return nil }
        diffs.sort()
        let median = diffs[diffs.count / 2]
        guard diffs[diffs.count * 9 / 10] - diffs[diffs.count / 10] <= 800 else { return nil }
        return abs(median) < 700 ? 0 : median
    }

    private static func words(_ text: String) -> [String] {
        let latin = Transliterator.needsRomanization(text) ? Transliterator.romanize(text) : text
        return latin.lowercased().split { !$0.isLetter && !$0.isNumber && $0 != "'" }.map { token in
            token.contains("'") ? token.replacingOccurrences(of: "'", with: "") : String(token)
        }
    }

    /// Mostly the same words (Jaccard ≥ 0.8): sources differ in a comma, a "(yeah)" or a spelling.
    private static func similar(_ x: Set<String>, _ y: Set<String>) -> Bool {
        guard !y.isEmpty else { return false }
        let inter = x.intersection(y).count
        let union = x.count + y.count - inter
        return union > 0 && Double(inter) / Double(union) >= 0.8
    }
}
