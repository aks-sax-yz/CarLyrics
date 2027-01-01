import Foundation

/// Real-time Spotify playback via Spotify's internal Connect-State (`spclient`) + Dealer WebSocket
/// using the web player's session token (`SpotifyLyrics.Tokens`):
/// - Zero Spotify Developer app / Client ID needed (works for any user).
/// - Zero calls to `api.spotify.com/v1/me/player` (avoids Web API 429 throttling on web tokens).
/// - Registers as a hidden Connect-State observer (`PUT /connect-state/v1/devices/hobs_<id>`),
///   which returns the current `Cluster` JSON immediately and subscribes the Dealer WebSocket to
///   instant `hm://connect-state/v1/cluster` pushes on every play, pause, skip or seek.
/// - When `player_state.track.metadata` omits title/artist (standard on iOS Spotify), resolves
///   track metadata + ISRC + artwork once per track via `GET /metadata/4/track/<32-hex-gid>`.
public enum SpotifyDealer {

    public struct Endpoints: Equatable, Sendable {
        public var dealerHost: String
        public var spclientHost: String
        public static let fallback = Endpoints(dealerHost: "dealer.spotify.com", spclientHost: "spclient.wg.spotify.com")
        public init(dealerHost: String, spclientHost: String) {
            self.dealerHost = dealerHost
            self.spclientHost = spclientHost
        }
    }

    /// Playback state from Connect-State when `track.metadata` carries `uri` + timing but omits
    /// title/artist (resolved once per track via `spclient` `/metadata/4/track/<gid>`).
    public struct PendingTrack: Equatable, Sendable {
        public var trackID: String
        public var durationMs: Int?
        public var positionMs: Int
        public var isPlaying: Bool
        public var sampledAt: Date
        public init(trackID: String, durationMs: Int?, positionMs: Int, isPlaying: Bool, sampledAt: Date) {
            self.trackID = trackID
            self.durationMs = durationMs
            self.positionMs = positionMs
            self.isPlaying = isPlaying
            self.sampledAt = sampledAt
        }
    }

    public struct ClusterResult: Equatable, Sendable {
        public var playback: PlaybackState?
        public var pendingTrack: PendingTrack?
        public var activeDeviceID: String?
        public init(playback: PlaybackState?, pendingTrack: PendingTrack? = nil, activeDeviceID: String?) {
            self.playback = playback
            self.pendingTrack = pendingTrack
            self.activeDeviceID = activeDeviceID
        }
    }

    public enum Event: Equatable, Sendable {
        /// Initial Dealer handshake carrying the `Spotify-Connection-Id`.
        case connected(connectionID: String)
        /// A full playback snapshot pushed in real time.
        case playback(PlaybackState, activeDeviceID: String?)
        /// A real-time push carrying a track ID + timing whose title/artist need metadata resolution.
        case pendingTrack(PendingTrack, activeDeviceID: String?)
        /// Playback ended / no active track.
        case stopped
        /// A connect-state/player notification arrived without decodable JSON track state; refresh via spclient.
        case refreshNeeded(uri: String)
        /// Reply to our keep-alive `{"type":"ping"}`.
        case pong
        /// Unrelated Dealer traffic.
        case ignored
    }

    public static let pingMessage = #"{"type":"ping"}"#

    // MARK: Base62 -> 32-char Hex GID

    private static let hexDigits: [UInt8] = Array("0123456789abcdef".utf8)
    private static let connectStateBody = Data(#"{"member_type":"CONNECT_STATE","device":{"device_info":{"capabilities":{"can_be_player":false,"hidden":true,"needs_full_player_state":true,"supports_gzip_pushes":false}}}}"#.utf8)

    /// Convert a 22-character Base62 Spotify ID (e.g. `0VtMV3IYHAu7fyZmqnGE99`) to its
    /// 32-character lowercase hex GID (e.g. `1e763423ad0e4862b20f9dbfdadc2cb7`).
    public static func gidHex(fromBase62 id: String) -> String? {
        guard !id.isEmpty else { return nil }
        var bytes = [UInt8](repeating: 0, count: 16)
        for u in id.utf8 {
            let digit: Int
            switch u {
            case 48...57: digit = Int(u - 48)            // '0'...'9'
            case 97...122: digit = Int(u - 97) + 10      // 'a'...'z'
            case 65...90: digit = Int(u - 65) + 36       // 'A'...'Z'
            default: return nil
            }
            var carry = digit
            for i in stride(from: 15, through: 0, by: -1) {
                let value = Int(bytes[i]) * 62 + carry
                bytes[i] = UInt8(value & 0xFF)
                carry = value >> 8
            }
            if carry != 0 { return nil }
        }
        var hex: [UInt8] = []
        hex.reserveCapacity(32)
        for b in bytes {
            hex.append(hexDigits[Int(b >> 4)])
            hex.append(hexDigits[Int(b & 0x0F)])
        }
        return String(decoding: hex, as: UTF8.self)
    }

    // MARK: Endpoint Resolution

    public static func resolveEndpoints(session: URLSession = SpotifyClient.defaultSession) async -> Endpoints {
        guard let url = URL(string: "https://apresolve.spotify.com/?type=dealer&type=spclient") else { return .fallback }
        var req = URLRequest(url: url, timeoutInterval: 5)
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        guard let (data, resp) = try? await session.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200 else { return .fallback }
        return parseEndpoints(data)
    }

    public static func parseEndpoints(_ data: Data) -> Endpoints {
        struct Doc: Decodable { var dealer: [String]?; var spclient: [String]? }
        guard let doc = try? JSONDecoder().decode(Doc.self, from: data) else { return .fallback }
        let stripPort: (String) -> String = { $0.split(separator: ":").first.map(String.init) ?? $0 }
        let dealer = doc.dealer?.first.map(stripPort) ?? Endpoints.fallback.dealerHost
        let spclient = doc.spclient?.first.map(stripPort) ?? Endpoints.fallback.spclientHost
        return Endpoints(dealerHost: dealer, spclientHost: spclient)
    }

    // MARK: URLs & Requests

    public static func dealerURL(accessToken: String, host: String = Endpoints.fallback.dealerHost) -> URL {
        var comps = URLComponents(string: "wss://\(host)/")!
        comps.queryItems = [URLQueryItem(name: "access_token", value: accessToken)]
        return comps.url!
    }

    /// Registers a hidden Connect-State observer on `spclient`. Returns the current `Cluster` JSON
    /// and binds the Dealer `connectionID` to receive instant `hm://connect-state/v1/cluster` pushes.
    public static func connectStateRequest(
        deviceID: String,
        connectionID: String,
        tokens: SpotifyLyrics.Tokens,
        spclientHost: String = Endpoints.fallback.spclientHost
    ) -> URLRequest {
        let url = URL(string: "https://\(spclientHost)/connect-state/v1/devices/hobs_\(deviceID)")!
        var r = URLRequest(url: url, timeoutInterval: 8)
        r.httpMethod = "PUT"
        applyWebHeaders(&r, tokens: tokens)
        r.setValue(connectionID, forHTTPHeaderField: "x-spotify-connection-id")
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        r.httpBody = Self.connectStateBody
        return r
    }

    /// Fetch full track metadata (title, artists, album, duration, ISRC, cover art) from `spclient`.
    public static func trackMetadataRequest(
        trackID: String,
        tokens: SpotifyLyrics.Tokens,
        spclientHost: String = Endpoints.fallback.spclientHost
    ) -> URLRequest? {
        guard let gid = gidHex(fromBase62: trackID),
              let url = URL(string: "https://\(spclientHost)/metadata/4/track/\(gid)") else { return nil }
        var r = URLRequest(url: url, timeoutInterval: 6)
        applyWebHeaders(&r, tokens: tokens)
        return r
    }

    /// Seek the active Spotify Connect device via `spclient` (avoids `api.spotify.com`).
    public static func seekConnectStateRequest(
        fromDeviceID: String,
        toDeviceID: String,
        positionMs: Int,
        tokens: SpotifyLyrics.Tokens,
        spclientHost: String = Endpoints.fallback.spclientHost
    ) -> URLRequest {
        let url = URL(string: "https://\(spclientHost)/connect-state/v1/player/command/from/hobs_\(fromDeviceID)/to/\(toDeviceID)")!
        var r = URLRequest(url: url, timeoutInterval: 5)
        r.httpMethod = "POST"
        applyWebHeaders(&r, tokens: tokens)
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let body: [String: Any] = [
            "command": [
                "endpoint": "seek_to",
                "value": max(0, positionMs),
            ]
        ]
        r.httpBody = try? JSONSerialization.data(withJSONObject: body)
        return r
    }

    private static func applyWebHeaders(_ r: inout URLRequest, tokens: SpotifyLyrics.Tokens) {
        r.setValue("Bearer \(tokens.access)", forHTTPHeaderField: "Authorization")
        if let client = tokens.client, !client.isEmpty {
            r.setValue(client, forHTTPHeaderField: "client-token")
        }
        r.setValue("WebPlayer", forHTTPHeaderField: "app-platform")
        r.setValue("application/json", forHTTPHeaderField: "Accept")
    }

    // MARK: Network Calls

    public static func putConnectState(
        deviceID: String,
        connectionID: String,
        tokens: SpotifyLyrics.Tokens,
        spclientHost: String = Endpoints.fallback.spclientHost,
        session: URLSession = SpotifyClient.defaultSession
    ) async throws -> ClusterResult {
        let req = connectStateRequest(deviceID: deviceID, connectionID: connectionID, tokens: tokens, spclientHost: spclientHost)
        let sent = Date()
        let (data, resp) = try await session.data(for: req)
        let now = sent.addingTimeInterval(Date().timeIntervalSince(sent) / 2)
        guard let http = resp as? HTTPURLResponse else { throw SpotifyClient.SpotifyError.badResponse(status: -1) }
        switch http.statusCode {
        case 200:
            return parseClusterResponse(data, now: now)
        case 204:
            return ClusterResult(playback: nil, activeDeviceID: nil)
        case 401:
            throw SpotifyClient.SpotifyError.unauthorized
        case 429:
            let retry = Int(http.value(forHTTPHeaderField: "Retry-After") ?? "10") ?? 10
            throw SpotifyClient.SpotifyError.rateLimited(retryAfter: retry)
        default:
            throw SpotifyClient.SpotifyError.badResponse(status: http.statusCode)
        }
    }

    public static func fetchTrackMetadata(
        trackID: String,
        tokens: SpotifyLyrics.Tokens,
        spclientHost: String = Endpoints.fallback.spclientHost,
        session: URLSession = SpotifyClient.defaultSession
    ) async throws -> NowPlayingTrack {
        guard let req = trackMetadataRequest(trackID: trackID, tokens: tokens, spclientHost: spclientHost) else {
            throw SpotifyClient.SpotifyError.badResponse(status: -1)
        }
        let (data, resp) = try await session.data(for: req)
        guard let http = resp as? HTTPURLResponse else { throw SpotifyClient.SpotifyError.badResponse(status: -1) }
        switch http.statusCode {
        case 200:
            guard let track = parseTrackMetadata(data, trackID: trackID) else {
                throw SpotifyClient.SpotifyError.badResponse(status: 200)
            }
            return track
        case 401:
            throw SpotifyClient.SpotifyError.unauthorized
        case 429:
            let retry = Int(http.value(forHTTPHeaderField: "Retry-After") ?? "5") ?? 5
            throw SpotifyClient.SpotifyError.rateLimited(retryAfter: retry)
        default:
            throw SpotifyClient.SpotifyError.badResponse(status: http.statusCode)
        }
    }

    public static func seekViaConnectState(
        fromDeviceID: String,
        toDeviceID: String,
        positionMs: Int,
        tokens: SpotifyLyrics.Tokens,
        spclientHost: String = Endpoints.fallback.spclientHost,
        session: URLSession = SpotifyClient.defaultSession
    ) async throws {
        let req = seekConnectStateRequest(
            fromDeviceID: fromDeviceID,
            toDeviceID: toDeviceID,
            positionMs: positionMs,
            tokens: tokens,
            spclientHost: spclientHost
        )
        let (_, resp) = try await session.data(for: req)
        switch (resp as? HTTPURLResponse)?.statusCode ?? -1 {
        case 200...204: return
        case 401: throw SpotifyClient.SpotifyError.unauthorized
        case let status: throw SpotifyClient.SpotifyError.badResponse(status: status)
        }
    }

    // MARK: Metadata, Cluster & Message Parsing

    /// Parse `GET /metadata/4/track/<gid>` JSON into a `NowPlayingTrack`.
    public static func parseTrackMetadata(_ data: Data, trackID: String) -> NowPlayingTrack? {
        struct Doc: Decodable {
            struct Artist: Decodable { var name: String }
            struct ExternalID: Decodable { var type: String?; var id: String? }
            struct Album: Decodable {
                struct CoverGroup: Decodable {
                    struct Image: Decodable { var file_id: String?; var size: String?; var width: Int? }
                    var image: [Image]?
                }
                var name: String?
                var artist: [Artist]?
                var cover_group: CoverGroup?
            }
            var name: String
            var artist: [Artist]?
            var album: Album?
            var duration: Int?
            var external_id: [ExternalID]?
        }
        guard let doc = try? JSONDecoder().decode(Doc.self, from: data), !doc.name.isEmpty else { return nil }
        let artists = (doc.artist?.isEmpty == false ? doc.artist : doc.album?.artist) ?? []
        let artistName = artists.map(\.name).joined(separator: ", ")
        guard !artistName.isEmpty else { return nil }
        let isrc = doc.external_id?.first { $0.type?.lowercased() == "isrc" }?.id
        let images = doc.album?.cover_group?.image ?? []
        let picked = images.first { $0.size == "DEFAULT" }
            ?? images.first { $0.size == "LARGE" }
            ?? images.first { ($0.width ?? 0) >= 300 }
            ?? images.first
        let artworkURL = picked?.file_id.map { "https://i.scdn.co/image/\($0)" }
        return NowPlayingTrack(
            title: doc.name,
            artist: artistName,
            album: doc.album?.name,
            durationMs: doc.duration,
            source: .spotify,
            catalogID: trackID,
            isrc: isrc,
            artworkURL: artworkURL
        )
    }

    /// Parse the JSON body returned by `PUT /connect-state/v1/devices/hobs_<id>`.
    public static func parseClusterResponse(_ data: Data, now: Date = Date()) -> ClusterResult {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return ClusterResult(playback: nil, activeDeviceID: nil)
        }
        let cluster = (root["cluster"] as? [String: Any]) ?? root
        return decodeCluster(cluster, now: now)
    }

    /// Parse a single text/binary frame received from `wss://*-dealer.spotify.com`.
    public static func parseMessage(_ data: Data, now: Date = Date()) -> Event {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return .ignored }
        let type = (root["type"] as? String)?.lowercased()
        if type == "pong" { return .pong }
        guard type == "message" else { return .ignored }

        let uri = root["uri"] as? String ?? ""
        let headers = root["headers"] as? [String: Any] ?? [:]

        // 1. Pusher connection handshake -> Spotify-Connection-Id
        if uri.hasPrefix("hm://pusher/v1/connections/") {
            if let id = headerValue("spotify-connection-id", in: headers), !id.isEmpty {
                return .connected(connectionID: id)
            }
            let suffix = String(uri.dropFirst("hm://pusher/v1/connections/".count))
            if let decoded = suffix.removingPercentEncoding, !decoded.isEmpty {
                return .connected(connectionID: decoded)
            }
            return .ignored
        }

        // 2. Inspect payloads (JSON objects or embedded JSON strings)
        let payloads = decodePayloads(root["payloads"])
        var sawPlayerEvent = false

        for payload in payloads {
            // 2a. Connect-State cluster push
            if let cluster = (payload["cluster"] as? [String: Any]) ?? (payload["player_state"] != nil ? payload : nil) {
                sawPlayerEvent = true
                let result = decodeCluster(cluster, now: now)
                if let playback = result.playback {
                    return .playback(playback, activeDeviceID: result.activeDeviceID)
                }
                if let pending = result.pendingTrack {
                    return .pendingTrack(pending, activeDeviceID: result.activeDeviceID)
                }
                if result.activeDeviceID == nil { return .stopped }
            }

            // 2b. /v1/me/notifications/player push format
            if let events = payload["events"] as? [[String: Any]] {
                for ev in events {
                    let evType = (ev["type"] as? String)?.uppercased() ?? ""
                    let evSource = (ev["source"] as? String)?.lowercased() ?? ""
                    guard evType.contains("PLAYER") || evType.contains("DEVICE") || evSource == "player" else { continue }
                    sawPlayerEvent = true
                    if let body = ev["event"] as? [String: Any], let stateObj = body["state"] as? [String: Any] {
                        if let parsed = decodeWebAPIState(stateObj, now: now) { return parsed }
                    }
                }
            }
        }

        if sawPlayerEvent || uri.contains("connect-state") || uri.contains("notifications/player") {
            return .refreshNeeded(uri: uri)
        }
        return .ignored
    }

    private static func decodeCluster(_ cluster: [String: Any], now: Date) -> ClusterResult {
        let activeDevice = ((cluster["active_device_id"] ?? cluster["activeDeviceId"]) as? String)
            .flatMap { $0.isEmpty ? nil : $0 }
        let clusterTs = flexInt64(cluster["timestamp"])
        guard let ps = (cluster["player_state"] ?? cluster["playerState"]) as? [String: Any] else {
            return ClusterResult(playback: nil, activeDeviceID: activeDevice)
        }
        return decodeClusterPlayerState(ps, clusterTimestampMs: clusterTs, activeDeviceID: activeDevice, now: now)
    }

    private static func decodeWebAPIState(_ stateObj: [String: Any], now: Date) -> Event? {
        guard JSONSerialization.isValidJSONObject(stateObj),
              let data = try? JSONSerialization.data(withJSONObject: stateObj) else { return nil }
        do {
            return .playback(try SpotifyClient.decodePlayback(data, now: now), activeDeviceID: nil)
        } catch SpotifyClient.SpotifyError.notPlaying {
            let isPlaying = stateObj["is_playing"] as? Bool ?? false
            return isPlaying ? .refreshNeeded(uri: "player") : .stopped
        } catch {
            return nil
        }
    }

    /// Decode a Connect-State `player_state` dictionary. Returns full `PlaybackState` if inline
    /// title/artist are present, or `PendingTrack` (track ID + accurate live position) if metadata
    /// needs a one-time `/metadata/4/track/<gid>` lookup.
    private static func decodeClusterPlayerState(
        _ ps: [String: Any],
        clusterTimestampMs: Int64?,
        activeDeviceID: String?,
        now: Date
    ) -> ClusterResult {
        guard let trackObj = ps["track"] as? [String: Any] else {
            return ClusterResult(playback: nil, activeDeviceID: activeDeviceID)
        }
        let meta = trackObj["metadata"] as? [String: Any] ?? [:]
        let durationMs = flexInt(ps["duration"]) ?? flexInt(meta["duration"])
        let basePositionMs = flexInt(ps["position_as_of_timestamp"])
            ?? flexInt(ps["positionAsOfTimestamp"])
            ?? flexInt(ps["position"])
            ?? flexInt(ps["progress_ms"])
            ?? 0

        let isPaused = (ps["is_paused"] ?? ps["isPaused"]) as? Bool
        let isPlayingFlag = (ps["is_playing"] ?? ps["isPlaying"]) as? Bool
        let isPlaying: Bool
        if let isPaused {
            isPlaying = !isPaused && (isPlayingFlag ?? true)
        } else {
            isPlaying = isPlayingFlag ?? false
        }

        // Advance `position_as_of_timestamp` using Spotify's own `cluster.timestamp - player_state.timestamp`.
        var positionMs = basePositionMs
        if isPlaying, let stateTs = flexInt64(ps["timestamp"]), stateTs > 0 {
            let refTs = clusterTimestampMs ?? Int64(now.timeIntervalSince1970 * 1000)
            let speed = (ps["playback_speed"] as? Double) ?? 1.0
            let elapsed = max(0, refTs - stateTs)
            positionMs += Int(Double(elapsed) * speed)
        }
        if let durationMs { positionMs = min(max(0, positionMs), durationMs) }
        else { positionMs = max(0, positionMs) }

        let uri = (trackObj["uri"] as? String) ?? (meta["requested_uri"] as? String)
        let catalogID: String? = uri.flatMap { u in
            u.hasPrefix("spotify:track:") ? String(u.dropFirst("spotify:track:".count)) : nil
        }

        if let title = meta["title"] as? String, !title.isEmpty {
            let artist = extractArtists(from: meta)
            if !artist.isEmpty {
                let album = (meta["album_title"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                let artworkURL = normalizeImageURL(
                    (meta["image_xlarge_url"] as? String)
                    ?? (meta["image_large_url"] as? String)
                    ?? (meta["image_url"] as? String)
                )
                let track = NowPlayingTrack(
                    title: title,
                    artist: artist,
                    album: album,
                    durationMs: durationMs,
                    source: .spotify,
                    catalogID: catalogID,
                    artworkURL: artworkURL
                )
                return ClusterResult(
                    playback: PlaybackState(track: track, positionMs: positionMs, isPlaying: isPlaying, sampledAt: now),
                    activeDeviceID: activeDeviceID
                )
            }
        }

        if let catalogID, !catalogID.isEmpty {
            let pending = PendingTrack(
                trackID: catalogID,
                durationMs: durationMs,
                positionMs: positionMs,
                isPlaying: isPlaying,
                sampledAt: now
            )
            return ClusterResult(playback: nil, pendingTrack: pending, activeDeviceID: activeDeviceID)
        }

        return ClusterResult(playback: nil, activeDeviceID: activeDeviceID)
    }

    private static func extractArtists(from meta: [String: Any]) -> String {
        var names: [String] = []
        if let primary = meta["artist_name"] as? String, !primary.isEmpty { names.append(primary) }
        var idx = 1
        while let extra = meta["artist_name:\(idx)"] as? String, !extra.isEmpty {
            names.append(extra)
            idx += 1
        }
        return names.joined(separator: ", ")
    }

    static func normalizeImageURL(_ raw: String?) -> String? {
        guard let raw, !raw.isEmpty else { return nil }
        if raw.hasPrefix("spotify:image:") {
            return "https://i.scdn.co/image/\(raw.dropFirst("spotify:image:".count))"
        }
        if raw.hasPrefix("https://") || raw.hasPrefix("http://") { return raw }
        if raw.hasPrefix("i.scdn.co/") { return "https://\(raw)" }
        return nil
    }

    private static func decodePayloads(_ raw: Any?) -> [[String: Any]] {
        guard let list = raw as? [Any] else { return [] }
        return list.compactMap { item in
            if let dict = item as? [String: Any] { return dict }
            if let text = item as? String, let data = text.data(using: .utf8),
               let dict = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
                return dict
            }
            return nil
        }
    }

    private static func headerValue(_ lowerKey: String, in headers: [String: Any]) -> String? {
        for (k, v) in headers where k.lowercased() == lowerKey {
            if let s = v as? String { return s }
        }
        return nil
    }

    private static func flexInt(_ value: Any?) -> Int? {
        if let n = value as? Int { return n }
        if let n = value as? Int64 { return Int(n) }
        if let d = value as? Double { return Int(d) }
        if let s = value as? String { return Int(s) }
        return nil
    }

    private static func flexInt64(_ value: Any?) -> Int64? {
        if let n = value as? Int64 { return n }
        if let n = value as? Int { return Int64(n) }
        if let d = value as? Double { return Int64(d) }
        if let s = value as? String { return Int64(s) }
        return nil
    }
}
