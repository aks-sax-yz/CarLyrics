import WidgetKit
import SwiftUI
import ActivityKit

/// The Live Activity that renders lyrics. On iOS 26 this automatically appears on the
/// CarPlay widgets page (Settings › General › CarPlay › [car] › Widgets) with no CarPlay
/// entitlement — that is the whole trick behind this app category.
struct LyricsLiveActivityWidget: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: LyricsActivityAttributes.self) { context in
            // Presentation is family-aware: the full lock-screen layout on the phone, a
            // tighter one-line layout in CarPlay / Watch Smart Stack (the `.small` family).
            LyricsActivityView(state: context.state)
                .foregroundStyle(context.state.ink)
                .activityBackgroundTint(context.state.background?.color ?? .clear) // clear → the system glass shows
                .activitySystemActionForegroundColor(context.state.ink)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.center) {
                    IslandExpandedView(state: context.state)
                }
            } compactLeading: {
                Image(systemName: "music.note")
            } compactTrailing: {
                Image(systemName: context.state.isPlaying ? "waveform" : "pause.fill")
            } minimal: {
                Image(systemName: "music.note")
            }
        }
        // iOS 26: `.small` is the size class CarPlay (and the Watch Smart Stack) render.
        // Without this, CarPlay falls back to the Dynamic Island compact views (just an icon).
        .supplementalActivityFamilies([.small])
    }
}

/// The Dynamic Island, expanded (a long press while the phone is unlocked). No karaoke here: it's small,
/// and every sweep costs the extension CPU.
struct IslandExpandedView: View {
    let state: LyricsActivityAttributes.ContentState

    var body: some View {
        let lines = state.lines ?? []
        if state.slide == true, let current = lines.first {
            // Away from CarPlay the app pushes each line (each part of a long one): they slide up as on the
            // lock screen. Plain text, no timers: the timed reveal cut the first letter off here ("'sn't",
            // 2026-11-28), and the lock screen's parts fit two rows of this smaller font.
            // Centred: the island's rounded sides cut a left-aligned next line (2026-11-28).
            VStack(spacing: 4) {
                Text(current.text.isEmpty ? "♪ ♪ ♪" : current.text)
                    .font(.headline)
                    .lineLimit(2)
                Text(lines.count > 1 ? lines[1].text : "")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity)
            .id(current.at)
            .transition(.push(from: .bottom))
            .animation(.smooth(duration: LyricsActivityAttributes.slideSeconds), value: current.at)
        } else {
            VStack(spacing: 4) {
                ClockedText(lines: lines, fallback: state.currentLine,
                            style: state.transition?.lineStyle == .karaoke ? .instant : state.transition?.lineStyle ?? .instant)
                    .font(.headline)
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
                    .minimumScaleFactor(0.6)
                NextLine(lines: lines, fallback: state.nextLine, style: state.transition?.lineStyle ?? .instant)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .minimumScaleFactor(0.7)
            }
        }
    }
}

/// Picks the presentation for the current context. CarPlay and the Watch Smart Stack report
/// the `.small` family; the phone lock screen reports `.medium`.
struct LyricsActivityView: View {
    @Environment(\.activityFamily) private var family
    let state: LyricsActivityAttributes.ContentState

    var body: some View {
        if let n = state.test {
            UpdateTestCard(state: state, n: n)
        } else {
            switch family {
            case .small: LyricsSmallView(state: state)      // CarPlay / Watch
            default: LyricsLockScreenView(state: state)     // phone lock screen (.medium)
            }
        }
    }
}

/// CarPlay layout, Apple Music style: the current line, the next one smaller and dimmed below it
/// (lines slide up from one to the other, see ClockedText), then the progress bar and the song + time.
/// iOS gave it a 227 × 90 pt box in Akshat's car (2026-11-20 sysdiagnose); other cars can differ, so rows
/// drop out when they don't fit (see `body`). It's
/// the only lyrics surface that keeps time there: CarPlay draws plain widgets as still images.
struct LyricsSmallView: View {
    let state: LyricsActivityAttributes.ContentState
    static let barHeight: CGFloat = 6

    var body: some View {
        // The bar (a Settings switch, on by default) costs a row, so the lyrics drop a size with it.
        let wantBar = state.showsProgress ?? true
        let (big, small): (CGFloat, CGFloat) = wantBar ? (18, 14) : (20, 16)
        // iOS sizes this box per car (227 × 90 in Akshat's): what doesn't fit goes, bar first, then the
        // next line, so the current line and the song row always show.
        GeometryReader { box in
            let room = box.size.height - 16 // the vertical padding below
            let line = LyricFit.font(big).lineHeight, nextLine = LyricFit.font(small).lineHeight + 2
            let songRow = UIFont.preferredFont(forTextStyle: .caption2).lineHeight
            let showNext = room >= line + nextLine + 4 + songRow
            let bar = wantBar && room >= line + (showNext ? nextLine : 0) + 4 + Self.barHeight + 4 + songRow
            VStack(alignment: .leading, spacing: 4) {
                // One row each at a fixed size: a line wider than the box is cut into parts shown in
                // turn (LyricFit), never shrunk.
                GeometryReader { geo in
                    let _ = RenderStamp.noteCar(width: geo.size.width) // Karaoke 2 cuts lines to this in the car
                    let style = state.transition?.lineStyle ?? .instant
                    let lines = state.lines ?? []
                    let glow = state.lite != true && !(state.background?.wantsDarkText ?? false)
                    if state.slide == true, !lines.isEmpty {
                        // Karaoke 2: the app pushes each line and the next one moves up into place, as on the
                        // lock screen. Lines are already pre-split by the app, so skip `LyricFit.split` here.
                        SlideColumn(state: state, currentFont: .lyric(big), nextFont: .lyric(small),
                                    size: big, currentRows: 1, nextRows: 1, showNext: showNext, spacing: 2, glow: glow)
                    } else {
                        let parts = LyricFit.split(lines, width: geo.size.width, font: LyricFit.font(big), rows: 1)
                        VStack(alignment: .leading, spacing: 2) {
                            ClockedText(lines: parts, fallback: state.currentLine, style: style, wordFontSize: big, glow: glow, ink: state.ink, unsung: state.ink.opacity(0.4))
                                .font(.lyric(big))
                                .lineLimit(1)
                            if showNext {
                                NextLine(lines: parts, fallback: state.nextLine, style: style)
                                    .font(.lyric(small))
                                    .opacity(NextLine.opacity)
                                    .lineLimit(1)
                            }
                        }
                    }
                }
                if bar { SongProgress(state: state) }
                SongRow(state: state)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
        }
        // CarPlay ignores `activityBackgroundTint` and always draws its glass (Akshat, 2026-11-25:
        // Album showed on the phone, never in the car), so paint Solid/Album here. The ShapeStyle
        // overload fills under any system margins too. Glass (nil) leaves CarPlay's own.
        .background { ArtBackdrop(state: state) }
    }
}

/// Behind the lyrics on CarPlay and the lock screen: the Album background's blurred artwork when the
/// app saved one, else the picked colour (CarPlay ignores `activityBackgroundTint`, so it's painted
/// here); nothing on Glass. A still image: no timers, no CPU after the first draw.
/// Caches the current song's 96px image in memory so per-line updates don't re-read/re-decode JPEG.
struct ArtBackdrop: View {
    let state: LyricsActivityAttributes.ContentState

    @MainActor private static var cachedName: String?
    @MainActor private static var cachedImage: UIImage?

    @MainActor
    private static func image(named name: String) -> UIImage? {
        if cachedName == name, let cachedImage { return cachedImage }
        guard let path = AppGroup.url?.appendingPathComponent(name).path,
              let image = UIImage(contentsOfFile: path) else { return nil }
        cachedName = name
        cachedImage = image
        return image
    }

    var body: some View {
        if let name = state.art, let image = Self.image(named: name) {
            Image(uiImage: image).resizable().scaledToFill()
        } else if let color = state.background?.color {
            color
        }
    }
}

/// The large presentation used on the lock screen and CarPlay. Kept to 2–3 lines with a
/// large highlighted current line, per CarPlay's readability guidance.
struct LyricsLockScreenView: View {
    let state: LyricsActivityAttributes.ContentState

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: state.isPlaying ? "waveform" : "pause.fill")
                    .font(.caption)
                SongTitle(state: state)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            // Fixed sizes: lines too long for two rows are cut into parts shown in turn (LyricFit).
            let style = state.transition?.lineStyle ?? .instant
            let rows = style == .karaoke ? 1 : 2
            GeometryReader { geo in
                let lines = state.lines ?? []
                let words: CGFloat? = style == .karaoke ? 20 : nil
                if state.slide == true, let current = lines.first {
                    // The app pushes each line (each part of a long one) and the next one moves up into place,
                    // like Apple Music's lyrics: on the phone, and in the car with Karaoke 2.
                    let _ = RenderStamp.note(key: state.probe ?? current.at.timeIntervalSinceReferenceDate, width: geo.size.width) // the app learns this iPhone's delay and the width
                    SlideColumn(state: state, currentFont: .lyric(20), nextFont: .system(size: 17),
                                size: 20, currentRows: rows, nextRows: 2, glow: !(state.background?.wantsDarkText ?? false))
                } else {
                    // On CarPlay the lock screen is a second copy nobody reads while driving, and iOS ended
                    // the activity ~1s after the lock screen lit up in 8 of 12 recent kills: draw only the
                    // next few lines here (the window moves every 4).
                    let near = LyricFit.split(Array(lines.prefix(5)), width: geo.size.width, font: LyricFit.font(20), rows: rows)
                    VStack(alignment: .leading, spacing: 8) {
                        ClockedText(lines: near, fallback: state.currentLine, style: style, wordFontSize: words,
                                    glow: state.lite != true && !(state.background?.wantsDarkText ?? false), ink: state.ink, unsung: state.ink.opacity(0.4))
                            .font(.lyric(20))
                            .lineLimit(rows)
                        NextLine(lines: near, fallback: state.nextLine, style: style)
                            .font(.system(size: 17))
                            .opacity(NextLine.opacity)
                            .lineLimit(2)
                    }
                }
            }
            .clipped()
            .frame(height: (LyricFit.font(20).lineHeight * CGFloat(rows) + 8 + UIFont.systemFont(ofSize: 17).lineHeight * 2).rounded(.up))
            if state.durationMs != nil {
                HStack(spacing: 8) {
                    SongProgress(state: state)
                    SongTime(state: state)
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background { ArtBackdrop(state: state) }
    }
}

/// "1:23 / 3:54". While playing, the elapsed part is a SwiftUI timer that ticks on its own —
/// the app pushes only on line changes, never once a second. Hidden when the length is unknown.
/// CarPlay's song row: title — artist and the time, giving up the least first when the box is narrow:
/// the total time, then the artist, then the title's size; the time always shows whole.
struct SongRow: View {
    let state: LyricsActivityAttributes.ContentState

    var body: some View {
        let both = Text("\(state.title) — \(state.artist)"), title = Text(state.title)
        ViewThatFits(in: .horizontal) {
            row(both, compact: false)
            row(both, compact: true)
            row(title, compact: false)
            row(title, compact: true)
            row(title, compact: true, shrink: true)
        }
    }

    private func row(_ text: Text, compact: Bool, shrink: Bool = false) -> some View {
        HStack(spacing: 6) {
            text.lineLimit(1).minimumScaleFactor(shrink ? 0.6 : 1).layoutPriority(shrink ? 0 : 1)
            Spacer(minLength: 0)
            SongTime(state: state, compact: compact).fixedSize()
        }
    }
}

struct SongTime: View {
    let state: LyricsActivityAttributes.ContentState
    /// Just the elapsed time, no "/ total".
    var compact = false

    var body: some View {
        if let durationMs = state.durationMs, durationMs > 0 {
            let total = Self.clock(durationMs)
            // A live timer Text takes all the width it's offered in a Live Activity: on CarPlay it pushed
            // the song and artist off the row (Akshat, 2026-11-27). So the row sees a hidden copy of the
            // widest it gets ("4:29 / 4:29", digits monospaced) and the live time sits on top of it.
            let tail = compact ? "" : " / \(total)"
            Text("\(total)\(tail)")
                .monospacedDigit()
                .hidden()
                .overlay(alignment: .trailing) {
                    Group {
                        if let start = state.songStart {
                            Text("\(Text(timerInterval: start...start.addingTimeInterval(Double(durationMs) / 1000), countsDown: false))\(tail)")
                        } else {
                            Text("\(Self.clock(state.pausedPositionMs ?? 0))\(tail)")
                        }
                    }
                    .monospacedDigit()
                    .lineLimit(1)
                    .multilineTextAlignment(.trailing)
                }
        }
    }

    static func clock(_ ms: Int) -> String {
        Duration.milliseconds(ms).formatted(.time(pattern: .minuteSecond))
    }
}

/// Song progress bar; runs live from `songStart` like `SongTime`, static while paused.
struct SongProgress: View {
    let state: LyricsActivityAttributes.ContentState

    var body: some View {
        if let durationMs = state.durationMs, durationMs > 0 {
            Group {
                if let start = state.songStart {
                    ProgressView(timerInterval: start...start.addingTimeInterval(Double(durationMs) / 1000),
                                 countsDown: false) { EmptyView() } currentValueLabel: { EmptyView() }
                } else {
                    ProgressView(value: Double(min(state.pausedPositionMs ?? 0, durationMs)), total: Double(durationMs))
                }
            }
            .tint(state.ink)
        }
    }
}

/// The current lyric. While playing synced lyrics, `lines` holds the upcoming lines with start
/// times and every one is drawn in the same spot, each masked to [its start, the next start) by
/// timer ProgressViews. iOS animates those on its own clock like the song timer, so lines switch on
/// time with no push per line. ponytail: masking with timer views isn't a documented use; if a future
/// iOS stops animating them, lines freeze until the next window push (every 8 lines).
///
/// `style` is built from the same sweep, since nothing else animates in a Live Activity (no fades or
/// moves): lines change by a 0.3s bottom → top sweep, the new line rising in under the old one as
/// both rows scroll up (Apple Music style; a real move would need a push per line, which CarPlay
/// throttles). `wipe` reveals the new line left → right instead; `karaoke` also draws the line dim
/// and lights it left → right over its own duration.
struct ClockedText: View {
    let lines: [LyricsActivityAttributes.TimedLine]
    let fallback: String
    var placeholder = "♪ ♪ ♪" // for instrumental gaps
    var style: LyricsActivityAttributes.Transition = .instant
    /// The lyric font size, given where Karaoke sweeps word by word (CarPlay, lock screen); nil = one
    /// sweep per line, from the first word's start to the last word's end when the words are known.
    var wordFontSize: CGFloat? = nil
    /// The first line is already on screen (the phone's per-line slide brought it in): no reveal sweep.
    var revealFirst = true
    /// Held words glow (white): off on light backgrounds, where the text is black.
    var glow = true
    /// The text colour, and Karaoke's unsung words (SlideColumn's pinned layer draws only the sung ones: clear).
    var ink: Color = .primary
    var unsung: Color = .primary.opacity(0.4)

    var body: some View {
        if lines.isEmpty {
            // Pushed per line (Morph, paused): iOS morphs the old text into the new.
            // Paused / Morph only. ponytail: may still shrink; the clocked path below never does.
            Text(fallback.isEmpty ? placeholder : fallback)
                .minimumScaleFactor(0.6)
                .contentTransition(.interpolate)
        } else {
            // Wipe sweeps the new line in left → right. Slide and Karaoke cut at the change. (A stop-motion
            // slide between the rows didn't draw on CarPlay, which showed only the blank between the lines,
            // and its ~60 extra timers may have fed the freezes: removed 2026-11-27.)
            let wipe = style == .wipe
            ZStack(alignment: .leading) {
                ForEach(Keyed.slots(lines)) { slot in
                    let i = slot.i
                    line(i)
                        .mask {
                            if i == 0 && !revealFirst { Color.black }
                            else if wipe { Step(at: lines[i].at, duration: 0.4) }
                            else { Step(at: lines[i].at, duration: 0.005) }
                        }
                        .mask {
                            // Hidden once the next line has come in. A cut takes 5ms: at 20ms a 60fps frame
                            // often caught it half done. The last line gets one an hour on, not a plain
                            // mask: a push adding its next line then changes no view, where a new mask
                            // blurred the line being sung for 0.4 s (simulator, 2026-11-29).
                            let end = i + 1 < lines.count ? lines[i + 1].at : lines[i].at.addingTimeInterval(3600)
                            Step(at: end, duration: wipe ? 0.4 : 0.005, inverted: true)
                        }
                        // iOS fades views a push adds or removes, and a fading line's timer masks start over,
                        // so the sung lines leaving the window flashed back over the current one on every
                        // window push (Akshat's 2026-11-28 CarPlay video). In and out at once instead.
                        .transition(.identity)
                        .contentTransition(.identity)
                }
            }
        }
    }

    @ViewBuilder private func line(_ i: Int) -> some View {
        let text = Text(lines[i].text.isEmpty ? placeholder : lines[i].text)
        if style == .karaoke {
            // One row: a left → right sweep can't follow text onto a second row (it lit both rows at
            // once). Callers cut lines to one row's worth (LyricFit, rows: 1) for karaoke.
            let dim = text.foregroundStyle(unsung).lineLimit(1), lit = text.foregroundStyle(ink).lineLimit(1)
            let words = lines[i].words
            if let size = wordFontSize, let words {
                let font = LyricFit.font(size)
                let layout = WordSweep.layout(words, text: lines[i].text, font: font, includeHeld: glow)
                let pieces = layout.segments
                let held = layout.held
                dim
                    .overlay { lit.mask { WordMask(at: lines[i].at, segments: pieces) } }
                    .overlay {
                        // Held words glow while sung (Apple Music's swell can't be drawn here: only
                        // timers animate). The glow follows the sweep in, and wipes off when the word ends.
                        // Drawn with 2× its radius of room all round, so the mask's edges fall where the
                        // glow has already faded (a tight mask showed as a box). Only the word itself
                        // casts it: the whole row's glow, cut to that room, still showed a box with the
                        // neighbours' glow and letters in it (2026-11-27).
                        if glow, !held.isEmpty {
                            let g = size * 0.22
                            ForEach(held.indices, id: \.self) { h in
                                let w = held[h]
                                let span = WordSweep.Segment(x0: w.x0, x1: w.x1 + 4 * g, t0: w.t0, t1: w.t1)
                                lit.mask { // white whatever colour is around it (it glowed grey, 2026-11-29)
                                    HStack(spacing: 0) {
                                        Color.clear.frame(width: max(w.x0 - 1, 0))
                                        Color.black.frame(width: max(w.x1 - w.x0 + 2, 1))
                                        Color.clear
                                    }
                                }
                                .shadow(color: .white.opacity(0.85), radius: g)
                                    .padding(2 * g)
                                    // Timer masks have hard edges; blurred, the glow fades in and out softly.
                                    .mask { WordMask(at: lines[i].at, segments: [span]).blur(radius: g) }
                                    .mask {
                                        HStack(spacing: 0) {
                                            Color.black.frame(width: w.x0)
                                            Step(at: lines[i].at.addingTimeInterval(w.t1), duration: 0.35, inverted: true)
                                                .frame(width: max(span.x1 - span.x0, 1))
                                            Color.black
                                        }
                                        .blur(radius: g)
                                    }
                                    .padding(-2 * g)
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                let start = words?.first?.start ?? 0
                let sung = words.map { $0.last!.end - start }
                    ?? (i + 1 < lines.count ? lines[i + 1].at.timeIntervalSince(lines[i].at) : 3)
                dim
                    .overlay { lit.mask { Step(at: lines[i].at.addingTimeInterval(start), duration: max(sung, 0.2)) } }
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        } else {
            text.frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// The pushed lines (the phone's slide; Karaoke 2 on CarPlay too), moving like the CarPlay Update Test card:
/// plain rows keyed by line, so each push grows the next line up into the current spot, drops the old one out
/// the top and brings the new next line in from below. Karaoke's sweep and glow are a separate layer pinned
/// over the current spot, which never moves. iOS drew a moving view that held the sweep's timer masks all in
/// the activity's colour (both lines flashed white after every slide, 2026-11-29), and a staying view with them
/// didn't move at all; plain text does both properly (simulator frames).
struct SlideColumn: View {
    let state: LyricsActivityAttributes.ContentState
    let currentFont: Font, nextFont: Font
    /// The current line's size: Karaoke sweeps at it, and the app cuts lines to fit it.
    let size: CGFloat
    let currentRows: Int, nextRows: Int
    var showNext = true
    var spacing: CGFloat = 8
    let glow: Bool

    var body: some View {
        let style = state.transition?.lineStyle ?? .instant
        let karaoke = style == .karaoke
        let lines = state.lines ?? []
        if let current = lines.first {
            ZStack(alignment: .topLeading) {
                VStack(alignment: .leading, spacing: spacing) {
                    ForEach(Array(lines.prefix(showNext ? 2 : 1).enumerated()), id: \.element.key) { k, line in
                        Text(line.text.isEmpty ? "♪ ♪ ♪" : line.text)
                            .font(k == 0 ? currentFont : nextFont)
                            // Karaoke's line waits in its unsung grey; the pinned layer lights its words.
                            .opacity(k == 0 ? (karaoke ? 0.4 : 1) : NextLine.opacity)
                            .lineLimit(k == 0 ? currentRows : nextRows)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .transition(.asymmetric(insertion: .move(edge: .bottom).combined(with: .opacity),
                                                    removal: .move(edge: .top).combined(with: .opacity)))
                    }
                }
                .animation(.smooth(duration: LyricsActivityAttributes.slideSeconds), value: current.key)
                if karaoke {
                    // Sung words in white over the grey row (and the glow), on iOS's clock. Its line changes
                    // with each push but it stays put, so it neither moves nor flashes. Exactly the row's text,
                    // never cut here: cut, it showed a later part over the whole line (2026-11-29). The app cuts
                    // lines to fit before pushing them.
                    ClockedText(lines: [current], fallback: "", style: .karaoke, wordFontSize: size, revealFirst: false,
                                glow: glow, ink: state.ink, unsung: .clear)
                        .font(currentFont)
                        .lineLimit(1)
                        // Not before the line has slid into place: lit words sat above the grey line still coming
                        // up (2026-11-29). The app sends each line a whole slide early (`slideLead`), so it has
                        // landed as it starts; 50 ms covers a late draw.
                        .mask { Step(at: current.at.addingTimeInterval(0.05), duration: 0.005) }
                }
            }
        }
    }
}

/// The dimmed read-ahead line: during line i it shows line i+1 (nothing after the last). Same
/// transition as the current line, except karaoke, which only makes sense on the line being sung.
struct NextLine: View {
    /// Darker than the system's secondary grey (~60%), so the line being sung stands out (Akshat, 2026-11-26).
    static let opacity = 0.45
    let lines: [LyricsActivityAttributes.TimedLine]
    let fallback: String?
    let style: LyricsActivityAttributes.Transition

    var body: some View {
        if lines.isEmpty {
            if let fallback, !fallback.isEmpty { Text(fallback).contentTransition(.interpolate) }
        } else {
            ClockedText(lines: LyricFit.ahead(lines, by: 1), fallback: "", placeholder: "",
                        style: style == .wipe ? .wipe : .instant)
        }
    }
}

/// Settings › Diagnostics › CarPlay Update Test: a numbered update every 2s that slides up the way Apple
/// Music's lyrics do, beside a live clock. On the car it shows whether a pushed animation plays, and how
/// late updates land: update N was sent at 2N seconds, the clock shows the time now.
struct UpdateTestCard: View {
    let state: LyricsActivityAttributes.ContentState
    let n: Int

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            // The lyrics scroll, tried on numbers: three rows keyed by number, so each update moves every
            // row up one place (the next one growing into the current spot), drops the top one and brings
            // a new one in at the bottom. A lone `.push` transition only drifted a few points (2026-11-27).
            VStack(alignment: .leading, spacing: 2) {
                ForEach([n, n + 1, n + 2], id: \.self) { k in
                    Text("Update \(k)")
                        .font(.lyric(k == n ? 20 : 15))
                        .opacity(k == n ? 1 : NextLine.opacity)
                        .transition(.asymmetric(insertion: .move(edge: .bottom).combined(with: .opacity),
                                                removal: .move(edge: .top).combined(with: .opacity)))
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 8) {
                let sent = (state.pausedPositionMs ?? 2000 * n) / 1000 // when the app pushed it
                Text(String(format: "sent %d:%02d", sent / 60, sent % 60))
                Spacer(minLength: 0)
                if let start = state.songStart {
                    Text("now")
                    Text(timerInterval: start...start.addingTimeInterval(3600), countsDown: false)
                }
            }
            .font(.caption.monospacedDigit())
            .opacity(0.8)
        }
        .animation(.smooth(duration: 0.45), value: n)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .clipped()
    }
}

/// Views keyed by line (`TimedLine.key`) rather than by place in the window, so a push that moves the
/// window leaves the lines on screen untouched instead of animating each into the next one's text.
enum Keyed {
    struct Slot: Identifiable { let i: Int; let id: String }
    static func slots(_ lines: [LyricsActivityAttributes.TimedLine]) -> [Slot] {
        var seen = Set<String>()
        return lines.indices.map { i in
            let key = lines[i].key
            return Slot(i: i, id: seen.insert(key).inserted ? key : "\(key)#\(i)") // a repeat keeps a unique id
        }
    }
}

/// A mask revealed left → right from `at` over `duration` (`inverted`: hidden left → right instead):
/// a timer ProgressView stretched over the whole text. Its grey track would
/// leak every other line as a faint ghost, so it's flattened onto black, darkened and contrast-boosted:
/// the white fill stays white (opaque), the track drops to black (clear). iOS 26 draws the track
/// lighter than the old contrast(3) could crush: every hidden line leaked through on CarPlay, the
/// garbled overlap in Akshat's 2026-11-26 photo (reproduced at 60fps in a simulator recording).
struct Step: View {
    let at: Date
    var duration: TimeInterval = 0.1
    var inverted = false

    var body: some View {
        let fill = ZStack {
            Color.black
            ProgressView(timerInterval: at...at.addingTimeInterval(duration), countsDown: false) {
                EmptyView()
            } currentValueLabel: { EmptyView() }
                .progressViewStyle(.linear)
                .tint(.white)
                .scaleEffect(x: 1.1, y: 60)
        }
        .compositingGroup()
        .brightness(-0.3).contrast(12) // the track to clear, whatever grey iOS draws it in (see Step)
        Group {
            if inverted { fill.colorInvert() } else { fill }
        }
        .luminanceToAlpha()
    }
}

/// Karaoke word by word (CarPlay): one timer bar per WordSweep piece, each laid over its words'
/// width and clipped to it, all flattened once (not once per piece) like `Step`. A bar fills only its
/// middle 1/1.1 inside the frame (the 1.1 overscan that hides its rounded ends), so each runs 5% of
/// its time early and late to cross its words exactly on [t0, t1].
struct WordMask: View {
    let at: Date
    let segments: [WordSweep.Segment]

    var body: some View {
        GeometryReader { g in
            ZStack(alignment: .topLeading) {
                Color.black
                ForEach(segments.indices, id: \.self) { j in
                    let s = segments[j]
                    let d = max(s.t1 - s.t0, 0.05)
                    let w = max(s.x1 - s.x0, 1)
                    ProgressView(timerInterval: at.addingTimeInterval(s.t0 - 0.05 * d)...at.addingTimeInterval(s.t1 + 0.05 * d),
                                 countsDown: false) { EmptyView() } currentValueLabel: { EmptyView() }
                        .progressViewStyle(.linear)
                        .tint(.white)
                        .frame(width: w)
                        .scaleEffect(x: 1.1, y: 60)
                        .frame(width: w, height: g.size.height)
                        .clipped()
                        .offset(x: s.x0)
                }
            }
            .compositingGroup()
            .brightness(-0.3).contrast(12) // the track to clear, whatever grey iOS draws it in (see Step)
            .luminanceToAlpha()
        }
    }
}


/// "Title — Artist" when it fits, else just the title, shrunk as a last resort, so the song name
/// is never what gets cut. (A Live Activity can't scroll text: only system timers animate.)
struct SongTitle: View {
    let state: LyricsActivityAttributes.ContentState

    var body: some View {
        ViewThatFits(in: .horizontal) {
            Text("\(state.title) — \(state.artist)")
            Text(state.title)
            Text(state.title).minimumScaleFactor(0.6)
        }
        .lineLimit(1)
    }
}

extension LyricsActivityAttributes.ContentState {
    /// Text colour for the background: the system's primary on glass, else black or white.
    var ink: Color { background.map { $0.wantsDarkText ? .black : .white } ?? .primary }
}

extension Font {
    /// Matches `LyricFit.font`, which measures the lines.
    static func lyric(_ size: CGFloat) -> Font { .system(size: size, weight: .bold) }
}

extension LyricsActivityAttributes.RGB {
    var color: Color { Color(red: r, green: g, blue: b) }
}
