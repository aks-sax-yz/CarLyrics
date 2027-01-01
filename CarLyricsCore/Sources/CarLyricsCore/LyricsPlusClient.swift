import Foundation

/// Client for LyricsPlus / KPoe (`GET /v2/lyrics/get`), an open-source word-by-word lyrics
/// aggregator serving Apple Music syllable-timed lyrics (plus LyricsPlus / Musixmatch word sync)
/// without requiring an Apple Music subscription or login.
///
/// Mirrors are tried in priority order, remembering the last working server so subsequent songs
/// hit a healthy mirror immediately. Genuine KPoe 404 responses retry once without ISRC (regional
/// releases often carry a different ISRC for the same recording) and then fail fast with `.notFound`
/// instead of probing backup mirrors unnecessarily.
public struct LyricsPlusClient: Sendable {
    public enum Failure: Error, Equatable, Sendable {
        case notFound
        case http(Int)
    }

    /// Default public KPoe mirrors (ordered with currently-live fastest mirror first).
    public static let defaultServers: [URL] = [
        URL(string: "https://lyricsplus.binimum.org")!,
        URL(string: "https://lyricsplus.prjktla.my.id")!,
        URL(string: "https://lyricsplus.prjktla.workers.dev")!,
    ]

    /// Prioritized upstream sources requested from KPoe for word-by-word timing.
    public static let defaultSourceOrder = "apple,lyricsplus,musixmatch-word"

    /// Maximum allowed mismatch between the track's duration and the returned lyrics' duration.
    /// Apple and Spotify masters of the same recording routinely differ by 1–2s in intro/outro
    /// silence, whereas radio edits / live versions / wrong tracks diverge much further.
    public static let maxDurationDeltaMs = 6_000

    public static let defaultSession: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 8
        config.timeoutIntervalForResource = 16
        return URLSession(configuration: config)
    }()

    private final class ServerMemory: @unchecked Sendable {
        private let lock = NSLock()
        private var lastWorking: URL?

        func prioritized(_ servers: [URL]) -> [URL] {
            lock.lock()
            let preferred = lastWorking
            lock.unlock()
            guard let preferred, servers.contains(preferred) else { return servers }
            return [preferred] + servers.filter { $0 != preferred }
        }

        func recordWorking(_ server: URL) {
            lock.lock()
            lastWorking = server
            lock.unlock()
        }
    }

    let servers: [URL]
    let sourceOrder: String
    let session: URLSession
    private let memory = ServerMemory()

    public init(
        servers: [URL] = LyricsPlusClient.defaultServers,
        sourceOrder: String = LyricsPlusClient.defaultSourceOrder,
        session: URLSession = LyricsPlusClient.defaultSession
    ) {
        self.servers = servers
        self.sourceOrder = sourceOrder
        self.session = session
    }

    /// Builds a KPoe `/v2/lyrics/get` request for `track`.
    public func request(baseURL: URL, for track: NowPlayingTrack, includeISRC: Bool = true) -> URLRequest {
        var comps = URLComponents(url: baseURL.appendingPathComponent("v2/lyrics/get"), resolvingAgainstBaseURL: false)!
        var items: [URLQueryItem] = [
            .init(name: "title", value: track.title),
            .init(name: "artist", value: track.artist),
        ]
        if let album = track.album, !album.isEmpty {
            items.append(.init(name: "album", value: album))
        }
        if let durationMs = track.durationMs, durationMs > 0 {
            items.append(.init(name: "duration", value: String(Int((Double(durationMs) / 1000.0).rounded()))))
        }
        if includeISRC, let isrc = track.isrc, !isrc.isEmpty {
            items.append(.init(name: "isrc", value: isrc))
        }
        if !sourceOrder.isEmpty {
            items.append(.init(name: "source", value: sourceOrder))
        }
        comps.queryItems = items
        var req = URLRequest(url: comps.url!, timeoutInterval: 8)
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue("CarLyrics/1.0 (https://github.com/aks-sax-yz/CarLyrics)", forHTTPHeaderField: "User-Agent")
        return req
    }

    /// Fetch word-synced lyrics for `track`. When `wordsOnly` is true (default), line-only
    /// responses are treated as `.notFound` so the caller can keep the service's own line timing.
    public func lyrics(for track: NowPlayingTrack, wordsOnly: Bool = true) async throws -> TimedLyrics {
        var lastError: Error = Failure.notFound
        for server in memory.prioritized(servers) {
            do {
                let result = try await fetch(from: server, track: track, includeISRC: true, wordsOnly: wordsOnly)
                memory.recordWorking(server)
                return result
            } catch Failure.notFound {
                // Genuine KPoe 404 (already retried without ISRC inside `fetch`): authoritative miss.
                throw Failure.notFound
            } catch {
                // Transport error, SSL mismatch, disabled worker/deployment (402/530/non-JSON 404): try next mirror.
                lastError = error
                continue
            }
        }
        throw lastError
    }

    private func fetch(from server: URL, track: NowPlayingTrack, includeISRC: Bool, wordsOnly: Bool) async throws -> TimedLyrics {
        let req = request(baseURL: server, for: track, includeISRC: includeISRC)
        let (data, response) = try await session.data(for: req)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0

        switch status {
        case 200:
            guard let parsed = Self.parse(data, expectedDurationMs: track.durationMs, wordsOnly: wordsOnly) else {
                throw Failure.notFound
            }
            return parsed
        case 404:
            // Distinguish a real KPoe JSON 404 from a dead mirror/worker plain-text 404 (e.g. Cloudflare 1042).
            guard Self.isKPoeErrorPayload(data) else { throw Failure.http(404) }
            if includeISRC, let isrc = track.isrc, !isrc.isEmpty {
                return try await fetch(from: server, track: track, includeISRC: false, wordsOnly: wordsOnly)
            }
            throw Failure.notFound
        default:
            throw Failure.http(status)
        }
    }

    private static let jsonDecoder = JSONDecoder()

    /// True when a 404 body is KPoe's structured JSON error (`{"error": ...}`) rather than a proxy/CDN error page.
    static func isKPoeErrorPayload(_ data: Data) -> Bool {
        struct ErrorEnvelope: Decodable {
            struct Details: Decodable { var status: Int?; var message: String? }
            var error: Details?
        }
        if let env = try? jsonDecoder.decode(ErrorEnvelope.self, from: data), env.error != nil {
            return true
        }
        return false
    }

    /// Parses a KPoe `/v2/lyrics/get` JSON payload into `TimedLyrics`.
    /// - Joins consecutive syllables without whitespace into whole words (matching `AppleTTML`).
    /// - Drops background vocals (`isBackground == true`), matching `AppleTTML`'s `ttm:role="x-bg"` rule.
    /// - Rejects tracks whose `metadata.totalDuration` diverges from `expectedDurationMs` by more than `maxDurationDeltaMs`.
    public static func parse(_ data: Data, expectedDurationMs: Int? = nil, wordsOnly: Bool = true) -> TimedLyrics? {
        struct Document: Decodable {
            enum DurationValue: Decodable {
                case string(String)
                case number(Double)
                init(from decoder: Decoder) throws {
                    let c = try decoder.singleValueContainer()
                    if let s = try? c.decode(String.self) { self = .string(s); return }
                    if let d = try? c.decode(Double.self) { self = .number(d); return }
                    throw DecodingError.typeMismatch(DurationValue.self, .init(codingPath: decoder.codingPath, debugDescription: "Expected string or number"))
                }
                var milliseconds: Int? {
                    switch self {
                    case .string(let s):
                        return AppleTTML.ms(s)
                    case .number(let n):
                        guard n > 0 else { return nil }
                        // Values > 3600 are milliseconds; smaller values are seconds.
                        return n > 3600 ? Int(n.rounded()) : Int((n * 1000).rounded())
                    }
                }
            }

            struct Metadata: Decodable {
                var source: String?
                var title: String?
                var artist: String?
                var totalDuration: DurationValue?
                var duration: DurationValue?
            }

            struct Syllable: Decodable {
                var time: Int?
                var duration: Int?
                var text: String?
                var isBackground: Bool?
            }

            struct Element: Decodable {
                var isBackground: Bool?
            }

            struct Line: Decodable {
                var time: Int?
                var duration: Int?
                var text: String?
                var syllabus: [Syllable]?
                var element: Element?
            }

            var type: String?
            var metadata: Metadata?
            var lyrics: [Line]?
        }

        guard let doc = try? jsonDecoder.decode(Document.self, from: data),
              let rawLines = doc.lyrics, !rawLines.isEmpty else {
            return nil
        }

        if let expected = expectedDurationMs, expected > 0,
           let returned = (doc.metadata?.totalDuration ?? doc.metadata?.duration)?.milliseconds, returned > 0,
           abs(returned - expected) > maxDurationDeltaMs {
            return nil
        }

        var parsedLines: [LyricsLine] = []
        parsedLines.reserveCapacity(rawLines.count)
        var anyWords = false

        for raw in rawLines {
            if raw.element?.isBackground == true { continue }

            if let syllabus = raw.syllabus, !syllabus.isEmpty {
                var words: [LyricsLine.Word] = []
                words.reserveCapacity(syllabus.count)
                var joinNext = false

                for syl in syllabus {
                    if syl.isBackground == true {
                        joinNext = false
                        continue
                    }
                    guard let rawText = syl.text else { continue }
                    let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty else {
                        if rawText.allSatisfy(\.isWhitespace) { joinNext = false }
                        continue
                    }
                    let startMs = syl.time ?? raw.time ?? 0
                    let endMs: Int? = syl.duration.flatMap { $0 > 0 ? startMs + $0 : nil }

                    if joinNext, !(rawText.first?.isWhitespace ?? false), var last = words.popLast() {
                        last.text += trimmed
                        last.endMs = endMs ?? last.endMs
                        words.append(last)
                    } else {
                        words.append(.init(timeMs: startMs, text: trimmed, endMs: endMs))
                    }
                    joinNext = !(rawText.last?.isWhitespace ?? false)
                }

                guard !words.isEmpty else { continue }
                anyWords = true
                let text = words.map(\.text).joined(separator: " ")
                let lineStart = words.first?.timeMs ?? raw.time ?? 0
                let lineEnd = words.last?.endMs ?? raw.time.flatMap { t in raw.duration.flatMap { $0 > 0 ? t + $0 : nil } }
                parsedLines.append(LyricsLine(timeMs: lineStart, text: text, words: words, endMs: lineEnd))
            } else {
                guard !wordsOnly else { continue }
                let text = (raw.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { continue }
                let startMs = raw.time ?? 0
                let endMs = raw.duration.flatMap { $0 > 0 ? startMs + $0 : nil }
                parsedLines.append(LyricsLine(timeMs: startMs, text: text, words: nil, endMs: endMs))
            }
        }

        guard !parsedLines.isEmpty else { return nil }
        if wordsOnly, !anyWords { return nil }

        parsedLines.sort { $0.timeMs < $1.timeMs }
        var lyrics = TimedLyrics(lines: parsedLines, isSynced: true)
        let provider = (doc.metadata?.source ?? "kpoe").lowercased()
        lyrics.source = "lyricsplus(\(provider))"
        return lyrics
    }
}
