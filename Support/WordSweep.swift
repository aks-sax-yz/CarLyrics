import UIKit
import CoreText

/// Word-by-word karaoke for CarPlay, made of the only thing a Live Activity animates: timer
/// ProgressViews. One bar per word would be dozens of timers per window (the 2026-11-16 CPU kill),
/// so words sung at an even pace share one straight sweep: a bar runs from the first word's start
/// to the last one's end across their whole width. Pace changes, held words and gaps start a new
/// piece. Typical rows need 1–2 pieces, never more than 4.
///
/// Payload (`TimedLine.w`): "chars.startMs.endMs" per word, space-separated, times relative to the
/// line's `at`. The line's text is the words joined by single spaces.
enum WordSweep {
    struct Word: Equatable {
        var chars: Int
        var start: Double // seconds after the line's `at`
        var end: Double
    }

    struct Segment: Equatable {
        var x0, x1: CGFloat
        var t0, t1: Double
    }

    static let tolerance = 0.1 // s: how far a word may be off the shared sweep
    static let maxGap = 0.15   // s: a longer pause between words starts a new piece
    static let maxSegments = 4

    static func encode(_ words: [Word]) -> String {
        guard !words.isEmpty else { return "" }
        var out = ""
        out.reserveCapacity(words.count * 12)
        for (i, w) in words.enumerated() {
            if i > 0 { out.append(" ") }
            out.append(String(w.chars))
            out.append(".")
            out.append(String(Int((max(w.start, 0) * 1000).rounded())))
            out.append(".")
            out.append(String(Int((max(w.end, 0) * 1000).rounded())))
        }
        return out
    }

    /// Single-pass zero-Substring-allocation ASCII decoder for "chars.startMs.endMs" tokens.
    /// Ends default to the next word's start (the last word: +0.3s).
    static func decode(_ w: String) -> [Word] {
        var raw: [(chars: Int, start: Double, end: Double?)] = []
        raw.reserveCapacity(8)
        let bytes = Array(w.utf8)
        var i = 0
        let count = bytes.count

        @inline(__always)
        func parseInt() -> Int? {
            var sign = 1
            if i < count, bytes[i] == 0x2D { // '-'
                sign = -1
                i += 1
            }
            let start = i
            var val = 0
            while i < count {
                let b = bytes[i]
                guard b >= 0x30 && b <= 0x39 else { break }
                val = val * 10 + Int(b - 0x30)
                i += 1
            }
            return i > start ? val * sign : nil
        }

        while i < count {
            while i < count && bytes[i] == 0x20 { i += 1 }
            guard i < count else { break }
            let tokenStart = i
            var valid = true
            let chars = parseInt()
            var startMs: Int?
            var endMs: Int?
            if chars != nil, i < count, bytes[i] == 0x2E { // '.'
                i += 1
                startMs = parseInt()
                if startMs != nil, i < count, bytes[i] == 0x2E {
                    i += 1
                    endMs = parseInt()
                }
            } else {
                valid = false
            }
            // Advance to end of token; reject if garbage remained inside token.
            if i < count && bytes[i] != 0x20 {
                valid = false
                while i < count && bytes[i] != 0x20 { i += 1 }
            }
            if valid, i > tokenStart, let c = chars, let s = startMs {
                raw.append((c, Double(s) / 1000, endMs.map { Double($0) / 1000 }))
            }
        }

        var out: [Word] = []
        out.reserveCapacity(raw.count)
        for idx in raw.indices {
            let next = idx + 1 < raw.count ? raw[idx + 1].start : raw[idx].start + 0.3
            let end = max(raw[idx].end ?? next, raw[idx].start + 0.05)
            out.append(Word(chars: raw[idx].chars, start: raw[idx].start, end: end))
        }
        return out
    }

    /// Each word's place and time in the row: `text` is the words joined by spaces, measured in `font`.
    /// Uses a single `CTLine` layout pass + O(1) `CTLineGetOffsetForStringIndex` lookups instead of
    /// 2×N prefix `NSString.size(withAttributes:)` measurements.
    static func spans(_ words: [Word], text: String, font: UIFont) -> [Segment] {
        guard !words.isEmpty else { return [] }
        let attributed = NSAttributedString(string: text, attributes: [.font: font])
        let ctLine = CTLineCreateWithAttributedString(attributed)
        let utf16 = text.utf16

        var out: [Segment] = []
        out.reserveCapacity(words.count)
        var startIdx = text.startIndex
        var utf16Offset = 0

        for w in words {
            let x0: CGFloat = utf16Offset == 0
                ? 0
                : CTLineGetOffsetForStringIndex(ctLine, utf16Offset, nil)
            let endIdx = text.index(startIdx, offsetBy: w.chars, limitedBy: text.endIndex) ?? text.endIndex
            let endUTF16 = utf16Offset + utf16.distance(from: startIdx, to: endIdx)
            let x1: CGFloat = endUTF16 == 0
                ? 0
                : CTLineGetOffsetForStringIndex(ctLine, endUTF16, nil)
            out.append(Segment(x0: x0, x1: x1, t0: w.start, t1: w.end))

            if endIdx < text.endIndex {
                let nextIdx = text.index(after: endIdx)
                utf16Offset = endUTF16 + utf16.distance(from: endIdx, to: nextIdx)
                startIdx = nextIdx
            } else {
                utf16Offset = endUTF16
                startIdx = text.endIndex
            }
        }
        return out
    }

    /// Held words (sung 1s+, 2–7 letters): they get Apple Music's glow (the swell can't be drawn here).
    static func held(_ words: [Word], text: String, font: UIFont) -> [Segment] {
        held(words, spans: spans(words, text: text, font: font))
    }

    /// Compute both sweep segments and (optionally) held-word segments in a single text-measurement pass.
    static func layout(_ words: [Word], text: String, font: UIFont, includeHeld: Bool) -> (segments: [Segment], held: [Segment]) {
        guard !words.isEmpty else { return ([], []) }
        let wordSpans = spans(words, text: text, font: font)
        return (segments(from: wordSpans), includeHeld ? held(words, spans: wordSpans) : [])
    }

    /// The pieces for one row: `text` is the words joined by spaces, measured in `font`.
    static func segments(_ words: [Word], text: String, font: UIFont) -> [Segment] {
        guard !words.isEmpty else { return [] }
        return segments(from: spans(words, text: text, font: font))
    }

    private static func held(_ words: [Word], spans: [Segment]) -> [Segment] {
        var out: [Segment] = []
        for i in 0..<min(words.count, spans.count) {
            let w = words[i]
            if w.end - w.start >= 1 && (2...7).contains(w.chars) {
                out.append(spans[i])
            }
        }
        return out
    }

    private struct Group {
        var start: Int
        var end: Int
    }

    private static func segments(from spans: [Segment]) -> [Segment] {
        // Greedy: extend the current contiguous range while every word stays on its straight line.
        // Zero nested `[Int]` heap allocations.
        var groups: [Group] = []
        groups.reserveCapacity(min(spans.count, 8))
        for k in spans.indices {
            if let last = groups.last,
               spans[k].t0 - spans[last.end].t1 <= maxGap,
               error(start: last.start, end: k, spans: spans) <= tolerance {
                groups[groups.count - 1].end = k
            } else {
                groups.append(Group(start: k, end: k))
            }
        }
        while groups.count > maxSegments {
            var bestIdx = 0
            var bestErr = Double.greatestFiniteMagnitude
            for j in 0..<(groups.count - 1) {
                let err = error(start: groups[j].start, end: groups[j + 1].end, spans: spans)
                if err < bestErr {
                    bestErr = err
                    bestIdx = j
                }
            }
            groups[bestIdx].end = groups[bestIdx + 1].end
            groups.remove(at: bestIdx + 1)
        }
        return groups.map { g in
            Segment(x0: spans[g.start].x0, x1: spans[g.end].x1, t0: spans[g.start].t0, t1: spans[g.end].t1)
        }
    }

    /// The worst time error (s) of the words' edges in `start...end` against one straight sweep.
    @inline(__always)
    private static func error(start: Int, end: Int, spans s: [Segment]) -> Double {
        let x0 = s[start].x0, x1 = s[end].x1
        let t0 = s[start].t0, t1 = s[end].t1
        let dx = x1 - x0
        guard dx > 0 else { return 0 }
        let dtOverDx = (t1 - t0) / Double(dx)
        var worst = 0.0
        for idx in start...end {
            let e0 = abs(t0 + Double(s[idx].x0 - x0) * dtOverDx - s[idx].t0)
            let e1 = abs(t0 + Double(s[idx].x1 - x0) * dtOverDx - s[idx].t1)
            let m = max(e0, e1)
            if m > worst { worst = m }
        }
        return worst
    }
}
