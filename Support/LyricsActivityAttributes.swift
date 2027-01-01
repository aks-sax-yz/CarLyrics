import Foundation
import ActivityKit

/// Shared between the app (which pushes updates) and the widget extension (which renders).
/// This file is compiled into BOTH targets — keep it dependency-light.
///
/// The app owns all sync computation (it has the Spotify poller, the full lyrics, and the
/// SyncEngine). It pushes a ready-to-render `ContentState` on each line change. The widget
/// just draws it — this is the only design that survives ActivityKit's push throttling.
struct LyricsActivityAttributes: ActivityAttributes {
    /// The lock screen's line slide (the widget animates it; the app sends each line this much early too).
    static let slideSeconds: TimeInterval = 0.45

    struct ContentState: Codable, Hashable {
        var title: String
        var artist: String
        /// The current lyric line (highlighted). Empty string during instrumental gaps.
        var currentLine: String
        /// The upcoming line, shown dimmed for read-ahead. Nil at end of song.
        var nextLine: String?
        var isPlaying: Bool
        /// Song length; nil when the source doesn't know it — the time row hides.
        var durationMs: Int? = nil
        /// Playing: the wall-clock moment the song started (now − position). The widget's
        /// `Text(timerInterval:)` / `ProgressView(timerInterval:)` then tick live with no push per
        /// second. Held steady by the app, so it only changes on seek / song change.
        var songStart: Date? = nil
        /// Paused: the frozen position (whole seconds), shown statically.
        var pausedPositionMs: Int? = nil
        /// Playing synced lyrics: a window of upcoming lines with wall-clock start times. The widget
        /// switches between them on iOS's own clock (like the song timer), because iOS throttles
        /// per-line pushes to one every 10–30s on CarPlay / screen off. Nil/empty → show `currentLine`.
        /// Optional so content saved by an older build (no `lines` key) still decodes.
        var lines: [TimedLine]? = nil
        /// Lyrics background: the user's solid pick or the album art's average colour, or nil for
        /// the system's glass. The widget picks black or white text to suit it.
        var background: RGB? = .black
        /// How lines switch; nil (older builds) = instant.
        var transition: Transition? = nil
        /// CarPlay progress bar (Settings); nil (older builds) = shown.
        var showsProgress: Bool? = nil
        /// Album background: a small blurred copy of the artwork in the App Group (file name), drawn
        /// over `background` (its average colour, darkened to match), like Apple Music.
        var art: String? = nil
        /// The phone away from CarPlay: `lines` starts at the current line and is pushed once per line,
        /// so the lock screen can slide lines up (only timers animate otherwise). nil = clocked window.
        var slide: Bool? = nil
        /// The safety net tripped (iOS ended the activity right after a heavy update): the widget skips
        /// the extras (halfway frames, glow) for the rest of the drive. nil = full.
        var lite: Bool? = nil
        /// Settings › Diagnostics › CarPlay Update Test: the update number (one every 2s from `songStart`).
        /// The widget shows a test card instead of the lyrics. nil = normal.
        var test: Int? = nil
        /// A test update right after the screen lights up: nothing on screen changes, but the widget's
        /// `RenderStamp` names it, so the app measures this iPhone's draw delay at the first glance.
        var probe: Double? = nil
    }

    /// Line-switch styles. Slide/Wipe/Karaoke switch on iOS's clock (only timer views animate in a
    /// Live Activity: Slide and Karaoke hop the next line up through a halfway frame (LineHop), and
    /// slide for real on the phone from per-line pushes; Wipe sweeps left → right). `instant` is Slide's stored name from before it slid. Morph is SwiftUI's text morph, which iOS
    /// only plays on a pushed update, so it pushes per line and lags wherever iOS throttles those
    /// (CarPlay / screen off: 10–30s on the 2026-11-14 drive). Karaoke 2 is Karaoke slid up by a push per line
    /// everywhere, CarPlay included (Akshat, 2026-11-29: "add scroll inside karaoke"), where pushes can land late.
    enum Transition: String, Codable, CaseIterable, Identifiable {
        case instant, wipe, karaoke, karaoke2, morph
        var id: String { rawValue }
        var label: String {
            switch self {
            case .instant: "Slide"
            case .wipe: "Wipe"
            case .karaoke: "Karaoke"
            case .karaoke2: "Karaoke 2"
            case .morph: "Morph"
            }
        }
        /// How a line is drawn: Karaoke 2 draws like Karaoke (it only adds the slide).
        var lineStyle: Transition { self == .karaoke2 ? .karaoke : self }
    }

    struct TimedLine: Codable, Hashable {
        var text: String
        var at: Date
        /// Word timings for Karaoke (WordSweep's format); nil = sweep the whole line.
        var w: String? = nil

        /// Which line this is, across pushes: views are keyed by it, not by place in the window. The window
        /// moves 4 lines per push, and keyed by index every line's view changed content, so iOS animated
        /// the line being sung into itself mid-line (Akshat's "refresh glitch", 2026-11-26).
        var key: String { "\(at.timeIntervalSinceReferenceDate)|\(text)" }

        /// The decoded words, if they match the text's words (else the line sweeps whole).
        var words: [WordSweep.Word]? {
            guard let w else { return nil }
            let words = WordSweep.decode(w)
            guard !words.isEmpty else { return nil }
            // Count space-separated tokens in UTF-8 without allocating a [Substring] array.
            var count = 0
            var inWord = false
            for byte in text.utf8 {
                if byte == 0x20 {
                    inWord = false
                } else if !inWord {
                    inWord = true
                    count += 1
                }
            }
            return words.count == count ? words : nil
        }
    }

    struct RGB: Codable, Hashable {
        var r, g, b: Double
        static let black = RGB(r: 0, g: 0, b: 0)

        /// True when black text has more contrast than white: WCAG relative luminance above 0.179,
        /// the point where the two contrast ratios are equal.
        var wantsDarkText: Bool {
            func linear(_ c: Double) -> Double { c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4) }
            return 0.2126 * linear(r) + 0.7152 * linear(g) + 0.0722 * linear(b) > 0.179
        }
    }

    /// The song the activity was started for. Informational only: one activity is reused across
    /// songs (ContentState carries the current title), because a backgrounded app can't start one.
    var songId: String
}
