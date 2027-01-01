import UIKit

/// Keeps lyric text at one size: instead of shrinking a long line to fit, it's cut into parts that
/// each fit `rows` rows of the real width at the real font, shown one after another on the clock.
/// Done in the widget, where the width is known (each place fits its own: CarPlay, lock screen,
/// the CarPlay widget page).
enum LyricFit {
    typealias Line = LyricsActivityAttributes.TimedLine

    /// Cached bold UIFonts for common widget sizes so GeometryReaders and ForEach loops don't
    /// re-fetch font descriptors repeatedly.
    private static let font14 = UIFont.systemFont(ofSize: 14, weight: .bold)
    private static let font16 = UIFont.systemFont(ofSize: 16, weight: .bold)
    private static let font18 = UIFont.systemFont(ofSize: 18, weight: .bold)
    private static let font20 = UIFont.systemFont(ofSize: 20, weight: .bold)

    /// The lyric font everywhere the widget fits lines. A fixed size (not a text style) so the
    /// measurement here is exactly what SwiftUI draws.
    static func font(_ size: CGFloat) -> UIFont {
        switch size {
        case 14: font14
        case 16: font16
        case 18: font18
        case 20: font20
        default: .systemFont(ofSize: size, weight: .bold)
        }
    }

    /// Part k of a line shows at the line's start plus its share (by characters) of the time to the
    /// next line. A line with no next one (the song's last) is given ~12 characters a second.
    static func split(_ lines: [Line], width: CGFloat, font: UIFont, rows: Int) -> [Line] {
        guard width > 0 else { return lines }
        let attrs: [NSAttributedString.Key: Any] = [.font: font]
        var out: [Line] = []
        out.reserveCapacity(lines.count)
        for (i, line) in lines.enumerated() {
            let parts = parts(of: line.text, width: width, attrs: attrs, rows: rows)
            guard parts.count > 1 else { out.append(line); continue }
            if let words = line.words {
                // Word-timed: each part starts with its first word and keeps its words' times.
                var k = 0
                for part in parts {
                    let mine = words[min(k, words.count)..<min(k + part.split(separator: " ").count, words.count)]
                    k += mine.count
                    let base = mine.first?.start ?? 0
                    out.append(.init(text: part, at: line.at.addingTimeInterval(base),
                                     w: WordSweep.encode(mine.map { .init(chars: $0.chars, start: $0.start - base, end: $0.end - base) })))
                }
                continue
            }
            let end = i + 1 < lines.count ? lines[i + 1].at : line.at.addingTimeInterval(Double(line.text.count) / 12)
            let span = end.timeIntervalSince(line.at)
            var before = 0
            for part in parts {
                out.append(.init(text: part, at: line.at.addingTimeInterval(span * Double(before) / Double(line.text.count))))
                before += part.count + 1
            }
        }
        return out
    }

    /// Word-wraps the way Text does (greedy, at spaces), then takes `rows` rows per part.
    /// ponytail: a single word wider than the row still wraps mid-word in Text; lyrics don't have those.
    static func parts(of text: String, width: CGFloat, font: UIFont, rows: Int) -> [String] {
        parts(of: text, width: width, attrs: [.font: font], rows: rows)
    }

    private static func parts(of text: String, width: CGFloat, attrs: [NSAttributedString.Key: Any], rows: Int) -> [String] {
        guard !text.isEmpty else { return [] }
        let room = width * 0.95 // NSString's measure and SwiftUI's wrap differ by a point or two
        // Fast path: most lyric lines fit on a single row without splitting or per-word measurements.
        if !text.contains("  "), (text as NSString).size(withAttributes: attrs).width <= room {
            return [text]
        }
        var wrapped: [String] = []
        let spaceWidth = (" " as NSString).size(withAttributes: attrs).width
        var currentLineWidth: CGFloat = 0
        for word in text.split(separator: " ") {
            let wordStr = String(word)
            let wordWidth = (wordStr as NSString).size(withAttributes: attrs).width
            if let last = wrapped.last {
                // Fast accept/reject via accumulated width before falling back to full-line measurement
                // near the wrap edge (kerning can narrow a line by ~1-2pt).
                let est = currentLineWidth + spaceWidth + wordWidth
                if est <= room {
                    wrapped[wrapped.count - 1] = last + " " + wordStr
                    currentLineWidth = est
                    continue
                }
                if est <= room + 6 {
                    let candidate = last + " " + wordStr
                    let exact = (candidate as NSString).size(withAttributes: attrs).width
                    if exact <= room {
                        wrapped[wrapped.count - 1] = candidate
                        currentLineWidth = exact
                        continue
                    }
                }
            }
            wrapped.append(wordStr)
            currentLineWidth = wordWidth
        }
        let rows = max(rows, 1)
        guard wrapped.count > rows else {
            return wrapped.isEmpty ? [] : [wrapped.joined(separator: " ")]
        }
        return stride(from: 0, to: wrapped.count, by: rows).map {
            wrapped[$0..<min($0 + rows, wrapped.count)].joined(separator: " ")
        }
    }

    /// Rows of `font` that fit in `height`.
    static func rows(in height: CGFloat, font: UIFont) -> Int { max(1, Int(height / font.lineHeight)) }

    /// During line i, the line `offset` places ahead ("" past the end): the read-ahead rows.
    static func ahead(_ lines: [Line], by offset: Int) -> [Line] {
        lines.indices.map { .init(text: $0 + offset < lines.count ? lines[$0 + offset].text : "", at: lines[$0].at) }
    }
}
