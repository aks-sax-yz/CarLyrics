import Foundation
import AVFAudio
import CryptoKit
import WebKit
import CarLyricsCore

/// YouTube Music's song clock, built from what iOS lets an app see of another app's playback. Apple's
/// own entitlement guards MediaRemote's reads (tried on iOS 27.2, 2026-11-26: every read came back
/// empty), so instead:
/// - **When** playback changes: MediaRemote's Darwin notifications, to the millisecond, no data.
/// - **Which song**: the newest entry in YouTube Music's history, 1–20 s after the song starts.
/// - **Whether** anything plays: AVAudioSession's other-audio flag.
/// A new song is timed from the signal before it reached history, and pauses and resumes from their
/// signals. iOS's other-audio flag stays on through YouTube Music pauses (and while Apple Music plays:
/// 2026-11-28), so a resume needs a signal after the stop that Apple Music or Spotify didn't cause, and an
/// unexplained "playing changed" (a pause the flag missed, or a drag, which never shows as a position)
/// keeps the place from the signal for the resume while the lyrics ask for a tap.
struct YTMTimeline: Codable, Equatable {
    struct Song: Codable, Equatable {
        var id: String
        var title: String
        var artist: String
        var album: String?
        var durationMs: Int?
        var artworkURL: String?
    }

    private(set) var song: Song?
    private(set) var playing = false
    /// Position 0 in wall time while playing; the position while paused. nil = unknown.
    private(set) var start: Date?
    private(set) var pausedMs: Int?
    /// The latest playback signal; `.distantPast` until one arrives after launch.
    private(set) var lastSignal = Date.distantPast
    /// When `song` became the song.
    private var acceptedAt = Date.distantPast
    /// The same moment, kept across relaunches (`acceptedAt` isn't): Auto only lets YouTube Music in
    /// for a song newer than Apple Music's or Spotify's last play.
    private(set) var songSince: Date?
    /// Songs played just before this one. History flips back to them for up to ~25 s after a change
    /// (2026-11-26 tests), so returning to one needs a fresh signal (a "previous" tap sends one).
    private var recent: [String] = []
    /// A "playing changed" signal that a pause, a resume or a new song may still explain.
    private var suspect: Date?
    private var ownSeekAt = Date.distantPast
    /// When it last stopped (a pause, Apple Music or Spotify starting, CarPlay disconnecting).
    private var pausedAt = Date.distantPast
    /// Stopped on an unexplained signal: the place is kept for the resume, but it may have been a drag.
    private var guessed = false
    /// The first history answer after launch may change the song without a signal.
    private var fresh = true

    var positionKnown: Bool { song != nil && !guessed && (playing ? start != nil : pausedMs != nil) }
    var hasPendingSuspect: Bool { suspect != nil }

    func positionMs(at now: Date) -> Int? {
        playing ? start.map { Int(now.timeIntervalSince($0) * 1000) } : pausedMs
    }

    /// `playState`: MediaRemote's "is playing changed" (play, pause, skip, a drag that rebuffers);
    /// else "lock screen controls changed" (also every skip, and the next song starting on its own).
    mutating func signal(at t: Date, playState: Bool) {
        lastSignal = t
        if playState, t.timeIntervalSince(ownSeekAt) > 2 { suspect = t } // our own jump is no drag
    }

    /// `otherSourceAt`: when Apple Music or Spotify was last seen playing or changing; their signals
    /// aren't YouTube Music's resume. Also called with false while they play (only one app plays).
    mutating func setPlaying(_ now: Bool, at t: Date, otherSourceAt: Date = .distantPast) {
        guard now != playing else { return }
        // A signal just before is the exact moment. None since launch: it happened while Car Lyrics
        // wasn't running, so the position is unknown.
        let seen = lastSignal != .distantPast
        if now {
            guard !seen || (lastSignal > pausedAt && lastSignal > otherSourceAt.addingTimeInterval(2)) else { return }
            start = seen ? pausedMs.map { lastSignal.addingTimeInterval(-Double($0) / 1000) } : nil
            pausedMs = nil
            guessed = false
        } else {
            let at = t.timeIntervalSince(lastSignal) < 3 ? lastSignal : t
            pausedMs = seen ? start.map { Int(at.timeIntervalSince($0) * 1000) } : nil
            start = nil
            pausedAt = at
        }
        playing = now
        suspect = nil
    }

    /// The newest history entry. True when it became the song.
    mutating func history(_ top: Song, at now: Date) -> Bool {
        defer { fresh = false }
        guard top.id != song?.id else { return false }
        // A flip back, unless a signal came since. Not one within 1.5 s of the change: YouTube Music sends a
        // late "controls changed" then (artwork), and it let a flip back in (2026-11-28 18:35, Janice → Panda).
        if !fresh, recent.contains(top.id), lastSignal <= acceptedAt.addingTimeInterval(1.5) { return false }
        if let old = song?.id { recent = Array(([old] + recent.filter { $0 != top.id }).prefix(5)) }
        let timed = !fresh && now.timeIntervalSince(lastSignal) < 45
        song = top
        acceptedAt = now
        songSince = now
        suspect = nil
        if timed { playing = true } // a new song in history is playing (a stop guessed just before was its skip)
        start = playing && timed ? lastSignal : nil
        pausedMs = nil
        guessed = false
        return true
    }

    /// The song ran out while audio kept playing: with a signal at the change, YouTube Music repeated it
    /// or moved on (history then says which, timed from the same signal), so start over from it. With
    /// none, the position is unknown: "other audio" isn't proof it's YouTube Music (2026-11-27: it stayed
    /// on for hours with Apple Music paused, and guessing a restart looped a song nobody played).
    /// Then, 4 s after an unexplained signal while playing: a pause iOS's flag missed, a stall or a drag.
    /// Stop at the signal, keeping the place for the resume, and ask for a tap in case it was a drag.
    mutating func settle(at now: Date) {
        if playing, let s = start, let d = song?.durationMs {
            let end = s.addingTimeInterval(Double(d) / 1000)
            if now > end {
                let changed = lastSignal > end.addingTimeInterval(-3) && lastSignal.timeIntervalSince(ownSeekAt) > 2
                start = changed ? lastSignal : nil
                suspect = nil
            }
        }
        guard let s = suspect, now.timeIntervalSince(s) >= 4 else { return }
        suspect = nil
        guard playing else { return } // stopped: a signal is a resume (setPlaying) or another app's
        pausedMs = positionMs(at: s)
        start = nil
        playing = false
        // A pause sends "playing changed" and "controls changed" together, in either order: the later one
        // isn't the resume (2026-11-28 18:39, a call: the clock ran on through it).
        pausedAt = lastSignal.timeIntervalSince(s) < 1 ? lastSignal : s
        guessed = true
    }

    /// Car Lyrics jumped the song (a tapped line).
    mutating func seeked(toMs ms: Int, at now: Date) {
        ownSeekAt = now
        suspect = nil
        if guessed { playing = true; guessed = false } // a line tapped as it's heard: it was a drag, so it plays
        if playing { start = now.addingTimeInterval(-Double(ms) / 1000) } else { pausedMs = ms }
    }

    /// Stop Car Lyrics runs as CarPlay disconnects, which pauses the music too: keep where it stopped.
    mutating func stopped(at now: Date) {
        guard playing else { return }
        pausedMs = positionMs(at: now)
        start = nil
        playing = false
        pausedAt = now
    }

    /// After a relaunch, nothing seen before it counts as a signal.
    mutating func relaunched() {
        fresh = true
        lastSignal = .distantPast
        acceptedAt = .distantPast
        suspect = nil
        ownSeekAt = .distantPast
    }
}

/// The YouTube Music source: signals, history polling, and jumping (MediaRemote's seek command reaches
/// the now-playing app without the entitlement). Needs the YouTube Music login (Settings) and history on.
@MainActor
final class YouTubeMusicSource: ObservableObject {
    static let shared = YouTubeMusicSource()

    @Published private(set) var isSignedIn = false
    /// False after a drag inside YouTube Music (or a song joined midway): the lyrics ask for a tap.
    @Published private(set) var positionKnown = true
    var songSince: Date? { timeline.songSince }
    /// The latest "playing changed" signal (any app's play, pause or skip).
    private(set) var lastPlaySignal = Date.distantPast
    /// Called immediately on MediaRemote playback signals so the coordinator wakes from idle/paused sleep.
    var onSignal: (() -> Void)?
    /// True while YouTube Music is actively polling in burst mode, playing, or awaiting a suspect settle.
    var needsFastTick: Bool {
        isSignedIn && (Date() < burstUntil || timeline.playing || timeline.hasPendingSuspect)
    }

    private var timeline: YTMTimeline {
        didSet { if timeline != oldValue { save() } }
    }
    private var observing = false
    private var polling = false
    private var lastPoll = Date.distantPast
    private var burstUntil = Date.distantPast
    private var lastError: String?

    private static let jsonEncoder = JSONEncoder()
    private static let jsonDecoder = JSONDecoder()
    private nonisolated static let utcCalendar: Calendar = {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = .gmt
        return cal
    }()
    private nonisolated static let hexDigits: [UInt8] = Array("0123456789abcdef".utf8)
    private static let stateKey = "youtubeMusic.timeline"
    static let signInURL = URL(string: "https://accounts.google.com/ServiceLogin?service=youtube&continue=https%3A%2F%2Fmusic.youtube.com%2F")!
    private static let origin = "https://music.youtube.com"

    private init() {
        var saved = UserDefaults.standard.data(forKey: Self.stateKey)
            .flatMap { try? Self.jsonDecoder.decode(YTMTimeline.self, from: $0) } ?? YTMTimeline()
        saved.relaunched()
        timeline = saved
        Task { await refreshSignIn() }
    }

    private func save() {
        UserDefaults.standard.set(try? Self.jsonEncoder.encode(timeline), forKey: Self.stateKey)
    }

    func refreshSignIn() async {
        isSignedIn = await Self.cookies().contains { $0.name == "SAPISID" }
    }

    func signOut() async {
        await WebCookies.clear(domain: "youtube.com")
        await WebCookies.clear(domain: "google.com")
        timeline = YTMTimeline()
        isSignedIn = false
    }

    /// MediaRemote posts these for every app's playback (shared via `MediaRemoteBridge`).
    func start() {
        guard !observing else { return }
        observing = true
        MediaRemoteBridge.addSignalObserver { [weak self] playState in
            self?.signal(playState: playState)
        }
    }

    private func signal(playState: Bool) {
        onSignal?()
        guard isSignedIn else { return }
        let now = Date()
        timeline.signal(at: now, playState: playState)
        if playState { lastPlaySignal = now }
        EventLog.log("media signal \(playState ? "playing changed" : "controls changed")")
        burstUntil = now.addingTimeInterval(30) // a new song reaches history within seconds: look every second
        lastPoll = .distantPast
    }

    /// Read every tick while YouTube Music may be what's playing. Nil until a song is known.
    func sampleNow(otherSourceAt: Date = .distantPast) -> PlaybackState? {
        guard isSignedIn else { return nil }
        let now = Date()
        timeline.setPlaying(AVAudioSession.sharedInstance().isOtherAudioPlaying, at: now, otherSourceAt: otherSourceAt)
        timeline.settle(at: now)
        let interval: TimeInterval = now < burstUntil ? 1 : 10
        if !polling, timeline.playing || now < burstUntil, now.timeIntervalSince(lastPoll) >= interval { poll() }
        if positionKnown != timeline.positionKnown { positionKnown = timeline.positionKnown }
        guard let song = timeline.song else { return nil }
        let track = NowPlayingTrack(title: song.title, artist: song.artist, album: song.album, durationMs: song.durationMs,
                                    source: .youtubeMusic, catalogID: song.id, artworkURL: song.artworkURL)
        return PlaybackState(track: track, positionMs: max(0, timeline.positionMs(at: now) ?? 0),
                             isPlaying: timeline.playing, sampledAt: now)
    }

    /// Jump YouTube Music to `ms` (MediaRemote's SeekToPlaybackPosition, command 24, which iOS hands to
    /// the now-playing app). The song's clock is then known again.
    func seek(toMs ms: Int) {
        let sent = MediaRemoteBridge.seek(toMs: ms)
        timeline.seeked(toMs: ms, at: Date())
        positionKnown = timeline.positionKnown
        EventLog.log("youtube music seek to \(ms / 1000)s sent=\(sent)")
    }

    func stopped() { timeline.stopped(at: Date()) }

    /// Apple Music or Spotify is playing, so iOS stopped YouTube Music (at the signal it sent then).
    func otherPlaying() { timeline.setPlaying(false, at: Date()) }

    private func poll() {
        polling = true
        lastPoll = Date()
        Task {
            defer { polling = false }
            do {
                guard let top = try await Self.historyTop() else { return }
                if timeline.history(top, at: Date()) {
                    EventLog.log("youtube music song \"\(top.title)\" \(timeline.positionKnown ? "timed from its start signal" : "position unknown")")
                }
                lastError = nil
            } catch {
                let text = "\(error)"
                if text != lastError { lastError = text; EventLog.log("youtube music history failed: \(text)") }
                if (error as? HistoryError) == .signedOut { isSignedIn = false }
            }
        }
    }

    // MARK: History

    enum HistoryError: Error, Equatable { case signedOut, http(Int) }

    private static func cookies() async -> [HTTPCookie] {
        await WKWebsiteDataStore.default().httpCookieStore.allCookies()
            .filter { $0.domain.hasSuffix("youtube.com") && ($0.expiresDate ?? .distantFuture) > Date() }
    }

    private nonisolated static func clientVersion(for date: Date) -> String {
        let c = utcCalendar.dateComponents([.year, .month, .day], from: date.addingTimeInterval(-86_400))
        return String(format: "1.%04d%02d%02d.01.00", c.year ?? 2026, c.month ?? 1, c.day ?? 1)
    }

    private nonisolated static func sha1Hex(_ input: String) -> String {
        let digest = Insecure.SHA1.hash(data: Data(input.utf8))
        var out: [UInt8] = []
        out.reserveCapacity(40)
        for b in digest {
            out.append(hexDigits[Int(b >> 4)])
            out.append(hexDigits[Int(b & 0x0F)])
        }
        return String(decoding: out, as: UTF8.self)
    }

    /// The newest song in YouTube Music's history, the way music.youtube.com asks for it (InnerTube
    /// `FEmusic_history`, signed with the login's SAPISID cookie).
    private static func historyTop() async throws -> YTMTimeline.Song? {
        let jar = await cookies()
        guard let sapisid = (jar.first { $0.name == "__Secure-3PAPISID" } ?? jar.first { $0.name == "SAPISID" })?.value else {
            throw HistoryError.signedOut
        }
        let now = Date()
        let ts = Int(now.timeIntervalSince1970)
        let hash = sha1Hex("\(ts) \(sapisid) \(origin)")
        var r = URLRequest(url: URL(string: "\(origin)/youtubei/v1/browse?prettyPrint=false")!, timeoutInterval: 8)
        r.httpMethod = "POST"
        r.httpShouldHandleCookies = false
        r.setValue("SAPISIDHASH \(ts)_\(hash)", forHTTPHeaderField: "Authorization")
        r.setValue(jar.map { "\($0.name)=\($0.value)" }.joined(separator: "; "), forHTTPHeaderField: "Cookie")
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        r.setValue(origin, forHTTPHeaderField: "Origin")
        r.setValue(origin, forHTTPHeaderField: "X-Origin")
        r.setValue("0", forHTTPHeaderField: "X-Goog-AuthUser")
        r.setValue(SignInWebView.safariUserAgent, forHTTPHeaderField: "User-Agent")
        let version = clientVersion(for: now) // the web client's own scheme
        r.httpBody = try JSONSerialization.data(withJSONObject: [
            "browseId": "FEmusic_history",
            "context": ["client": ["clientName": "WEB_REMIX", "clientVersion": version, "hl": "en"]],
        ] as [String: Any])
        let (data, response) = try await URLSession.shared.data(for: r)
        switch (response as? HTTPURLResponse)?.statusCode ?? 0 {
        case 200: return song(fromHistory: try JSONSerialization.jsonObject(with: data))
        case 401, 403: throw HistoryError.signedOut
        case let status: throw HistoryError.http(status)
        }
    }

    /// The first list item: title (column 1), linked artists (column 2), album (column 3), length,
    /// video ID and the largest thumbnail.
    // MARK: Lyrics

    enum LyricsError: Error, Equatable { case notFound, http(Int) }

    /// YouTube Music's own lyrics for a video, line-timed (LyricFind) and timed to YouTube's copy, the way
    /// its mobile app asks: the web client gets plain text only. No login needed (tried 2026-11-28). The
    /// lyrics tab's id comes from `next`, then `browse` returns them. Plain-only lyrics count as none.
    nonisolated static func timedLyrics(videoID: String) async throws -> TimedLyrics {
        func post(_ path: String, _ body: [String: Any]) async throws -> Any {
            var r = URLRequest(url: URL(string: "https://music.youtube.com/youtubei/v1/\(path)?prettyPrint=false")!, timeoutInterval: 10)
            r.httpMethod = "POST"
            r.httpShouldHandleCookies = false
            r.setValue("application/json", forHTTPHeaderField: "Content-Type")
            r.httpBody = try JSONSerialization.data(withJSONObject: body)
            let (data, response) = try await URLSession.shared.data(for: r)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard status == 200 else { throw LyricsError.http(status) }
            return try JSONSerialization.jsonObject(with: data)
        }
        let web = ["clientName": "WEB_REMIX", "clientVersion": clientVersion(for: Date()), "hl": "en"]
        let next = try await post("next", ["videoId": videoID, "context": ["client": web]])
        guard let tab = firstString(in: next, key: "browseId", prefix: "MPLY") else { throw LyricsError.notFound }
        let app: [String: Any] = ["clientName": "ANDROID_MUSIC", "clientVersion": "7.27.52", "androidSdkVersion": 34, "hl": "en"]
        guard let lyrics = timedLyrics(fromBrowse: try await post("browse", ["browseId": tab, "context": ["client": app]])) else {
            throw LyricsError.notFound
        }
        return lyrics
    }

    /// `timedLyricsData`: [{lyricLine, cueRange: {startTimeMilliseconds, endTimeMilliseconds}}], ms as strings.
    nonisolated static func timedLyrics(fromBrowse json: Any) -> TimedLyrics? {
        guard let rows = firstValue(in: json, key: "timedLyricsData") as? [[String: Any]] else { return nil }
        let lines: [LyricsLine] = rows.compactMap { row in
            guard let text = (row["lyricLine"] as? String)?.trimmingCharacters(in: .whitespaces), !text.isEmpty, text != "♪",
                  let cue = row["cueRange"] as? [String: Any],
                  let start = Int("\(cue["startTimeMilliseconds"] ?? "")") else { return nil }
            return LyricsLine(timeMs: start, text: text, endMs: Int("\(cue["endTimeMilliseconds"] ?? "")"))
        }
        guard lines.count >= 3 else { return nil }
        var lyrics = TimedLyrics(lines: lines, isSynced: true)
        lyrics.source = "youtube"
        return lyrics
    }

    private nonisolated static func firstValue(in json: Any, key: String) -> Any? {
        if let d = json as? [String: Any] {
            if let v = d[key] { return v }
            for v in d.values { if let found = firstValue(in: v, key: key) { return found } }
        } else if let a = json as? [Any] {
            for v in a { if let found = firstValue(in: v, key: key) { return found } }
        }
        return nil
    }

    private nonisolated static func firstString(in json: Any, key: String, prefix: String) -> String? {
        if let d = json as? [String: Any] {
            if let v = d[key] as? String, v.hasPrefix(prefix) { return v }
            for v in d.values { if let found = firstString(in: v, key: key, prefix: prefix) { return found } }
        } else if let a = json as? [Any] {
            for v in a { if let found = firstString(in: v, key: key, prefix: prefix) { return found } }
        }
        return nil
    }

    nonisolated static func song(fromHistory json: Any) -> YTMTimeline.Song? {
        guard let item = first("musicResponsiveListItemRenderer", in: json) else { return nil }
        let columns: [[[String: Any]]] = (item["flexColumns"] as? [[String: Any]] ?? []).map { column in
            let text = (column["musicResponsiveListItemFlexColumnRenderer"] as? [String: Any])?["text"] as? [String: Any]
            return text?["runs"] as? [[String: Any]] ?? []
        }
        let texts = { (runs: [[String: Any]]) in runs.compactMap { $0["text"] as? String } }
        guard let title = columns.first.map({ texts($0).joined() }), !title.isEmpty,
              let id = ((item["playlistItemData"] as? [String: Any])?["videoId"] as? String) ?? (first("watchEndpoint", in: item)?["videoId"] as? String)
        else { return nil }
        let byline = columns.count > 1 ? columns[1] : []
        let linked = byline.filter { $0["navigationEndpoint"] != nil }
        let artist = texts(linked.isEmpty ? Array(byline.prefix(1)) : linked).joined(separator: ", ")
        let album = columns.count > 2 ? texts(columns[2]).joined() : nil
        let fixed = (item["fixedColumns"] as? [[String: Any]])?.first
            .flatMap { (($0["musicResponsiveListItemFixedColumnRenderer"] as? [String: Any])?["text"] as? [String: Any])?["runs"] as? [[String: Any]] }
            .map { texts($0).joined() }
        let art = (first("musicThumbnailRenderer", in: item)?["thumbnail"] as? [String: Any])?["thumbnails"] as? [[String: Any]]
        let artURL = (art?.last?["url"] as? String)?
            .replacing(#/=w\d+-h\d+/#, with: "=w544-h544")
        return .init(id: id, title: title, artist: artist, album: album?.isEmpty == false ? album : nil,
                     durationMs: fixed.flatMap(durationMs), artworkURL: artURL)
    }

    /// "3:30" / "1:02:03" in milliseconds.
    nonisolated static func durationMs(_ text: String) -> Int? {
        let parts = text.split(separator: ":").compactMap { Int($0) }
        guard (2...3).contains(parts.count), parts.count == text.split(separator: ":").count else { return nil }
        return parts.reduce(0) { $0 * 60 + $1 } * 1000
    }

    /// Depth-first, arrays in order.
    nonisolated private static func first(_ key: String, in node: Any) -> [String: Any]? {
        if let d = node as? [String: Any] {
            if let hit = d[key] as? [String: Any] { return hit }
            for v in d.values { if let hit = first(key, in: v) { return hit } }
        } else if let a = node as? [Any] {
            for v in a { if let hit = first(key, in: v) { return hit } }
        }
        return nil
    }
}
