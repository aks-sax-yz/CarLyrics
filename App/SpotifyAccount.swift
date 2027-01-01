import Foundation
import UIKit
import WebKit
import CarLyricsCore

/// Single Spotify integration powered by one `open.spotify.com` sign-in (no Spotify Developer app
/// or Client ID needed — works for any Free or Premium user):
/// - Real-time playback via Spotify's internal Connect-State (`spclient`) + Dealer WebSocket
///   (`wss://*-dealer.spotify.com`), bypassing `api.spotify.com` Web API rate limits completely.
/// - Millisecond on-device fallback via iOS MediaRemote notifications -> `spclient` refresh.
/// - Tap-to-seek via Connect-State command with automatic iOS MediaRemote fallback (works on Free too).
/// - Spotify's own lyrics (`color-lyrics`) and ISRC/title search using the exact same session token.
@MainActor
final class SpotifyAccount: NSObject, ObservableObject, WKScriptMessageHandler {
    enum ConnectionMode: Equatable {
        case signedOut
        case connecting
        case live
        case rateLimited
        case needsSignIn
    }

    @Published private(set) var isLoggedIn = false
    @Published private(set) var connectionMode: ConnectionMode = .signedOut
    @Published private(set) var status = "Not signed in"

    /// Called when initial sign-in captures its token (closes the Settings sign-in sheet).
    var onSignedIn: (() -> Void)?
    /// Called immediately whenever Spotify playback changes (Dealer push or spclient refresh)
    /// so `NowPlayingCoordinator` wakes up without waiting for the next 1s tick.
    var onPlaybackChanged: (() -> Void)?

    /// Always true when signed in: Connect-State seek works across devices, MediaRemote covers Free on-device.
    var canSeek: Bool { isLoggedIn }

    /// Latest known playback snapshot (pushed by Dealer or returned by `spclient` Connect-State).
    private(set) var latestPlayback: PlaybackState?
    /// True when the latest snapshot came directly from a real-time Dealer push.
    private(set) var latestWasPush = false
    /// When Spotify was last seen playing.
    private(set) var lastPlayingAt = Date.distantPast

    private var endpoints: SpotifyDealer.Endpoints = .fallback
    private var activeConnectionID: String?
    private var activeDeviceID: String?
    private var trackCache: [String: NowPlayingTrack] = [:]
    private var trackCacheOrder: [String] = []
    private var pendingResolveToken = UUID()
    private var lastDealerPush = Date.distantPast
    private var lastStateSync = Date.distantPast
    private var nextAllowedCall = Date.distantPast
    private var lastLoggedError: String?

    private static let jsonEncoder = JSONEncoder()
    private static let jsonDecoder = JSONDecoder()

    private var tokens: SpotifyLyrics.Tokens? {
        didSet { Keychain.set(tokens.flatMap { try? Self.jsonEncoder.encode($0) }, Self.keychainService) }
    }
    private let deviceID: String
    private var running = false
    private var observingMedia = false
    private var dealerTask: Task<Void, Never>?
    private var dealerSleepTask: Task<Void, Never>?
    private var proactiveRefreshTask: Task<Void, Never>?
    private var mediaTriggerTask: Task<Void, Never>?
    private var activeSocket: URLSessionWebSocketTask?
    private var stateSyncInFlight = false
    private var tokenRefreshTask: Task<Void, Never>?
    private var refreshWeb: WKWebView?
    private var tokenWaiters: [CheckedContinuation<Void, Never>] = []
    private var pendingSignInClose: Task<Void, Never>?

    private static let keychainService = "carlyrics.spotify.web"
    private static let legacyOAuthKeychainService = "carlyrics.spotify"
    private static let deviceIDKey = "spotify.connect.deviceID"
    private static let tokenLifetime: TimeInterval = 45 * 60
    private static let proactiveRefreshLeeway: TimeInterval = 5 * 60
    private static let liveReconcileInterval: TimeInterval = 45
    private static let mediaDebounceDelay: Duration = .milliseconds(300)

    static let loginURL = URL(string: "https://accounts.spotify.com/login?continue=https%3A%2F%2Fopen.spotify.com%2F")!

    /// Captures the `Authorization` and `client-token` headers from `open.spotify.com`'s own API calls.
    static let captureScript = """
    (() => {
      const want = u => /spclient|api-partner\\.spotify\\.com|api\\.spotify\\.com/.test(String(u));
      const post = (auth, client) => {
        if (auth && auth.startsWith('Bearer ')) {
          window.webkit.messageHandlers.carlyrics.postMessage({access: auth.slice(7), client: client || ''});
        }
      };
      const pick = (h, k) => {
        if (!h) return null;
        if (typeof Headers !== 'undefined' && h instanceof Headers) return h.get(k);
        if (Array.isArray(h)) { const e = h.find(x => String(x[0]).toLowerCase() === k); return e ? e[1] : null; }
        for (const n in h) if (n.toLowerCase() === k) return h[n];
        return null;
      };
      const f = window.fetch;
      window.fetch = function(input, init) {
        try {
          const url = (input && input.url) || input;
          if (want(url)) {
            const h = (init && init.headers) || (input && input.headers);
            post(pick(h, 'authorization'), pick(h, 'client-token'));
          }
        } catch (e) {}
        return f.apply(this, arguments);
      };
      const open = XMLHttpRequest.prototype.open, set = XMLHttpRequest.prototype.setRequestHeader, send = XMLHttpRequest.prototype.send;
      XMLHttpRequest.prototype.open = function(m, u) { this.__u = u; this.__h = {}; return open.apply(this, arguments); };
      XMLHttpRequest.prototype.setRequestHeader = function(k, v) { if (this.__h) this.__h[String(k).toLowerCase()] = v; return set.apply(this, arguments); };
      XMLHttpRequest.prototype.send = function() {
        try { if (want(this.__u)) post(this.__h.authorization, this.__h['client-token']); } catch (e) {}
        return send.apply(this, arguments);
      };
    })();
    """

    override init() {
        if let saved = UserDefaults.standard.string(forKey: Self.deviceIDKey), saved.count == 40 {
            deviceID = saved
        } else {
            let fresh = (0..<20).map { _ in String(format: "%02x", UInt8.random(in: 0...255)) }.joined()
            UserDefaults.standard.set(fresh, forKey: Self.deviceIDKey)
            deviceID = fresh
        }
        super.init()
        tokens = Keychain.data(Self.keychainService).flatMap { try? Self.jsonDecoder.decode(SpotifyLyrics.Tokens.self, from: $0) }
        isLoggedIn = tokens != nil
        if isLoggedIn { setMode(.connecting) }
    }

    // MARK: Lifecycle

    func start() {
        if !observingMedia {
            observingMedia = true
            MediaRemoteBridge.addSignalObserver { [weak self] playState in
                self?.handleMediaSignal(playState: playState)
            }
        }
        guard !running else { return }
        running = true
        if isLoggedIn {
            startDealer()
            scheduleProactiveRefresh()
        }
    }

    /// Cleanly suspend the Dealer WebSocket and background timers while backgrounded off CarPlay
    /// (zero sockets, zero keep-alive pings, zero network wakeups). Resumes immediately on `start()`.
    func pauseRealtime() {
        guard running else { return }
        running = false
        stopDealer()
        proactiveRefreshTask?.cancel()
        proactiveRefreshTask = nil
        mediaTriggerTask?.cancel()
        mediaTriggerTask = nil
    }

    func stop() {
        running = false
        stopDealer()
        latestPlayback = nil
        latestWasPush = false
        proactiveRefreshTask?.cancel()
        proactiveRefreshTask = nil
        mediaTriggerTask?.cancel()
        mediaTriggerTask = nil
    }

    func appBecameActive() {
        guard running, isLoggedIn else { return }
        guard Date() >= nextAllowedCall else { return }
        dealerSleepTask?.cancel()
        if dealerTask == nil {
            startDealer()
        } else if connectionMode == .live {
            Task { await syncConnectState(reason: "foreground") }
        }
    }

    // MARK: Sign-In / Sign-Out

    func signInPage() -> SignInWebView {
        SignInWebView(url: Self.loginURL, userAgent: SignInWebView.safariUserAgent, script: Self.captureScript) { [weak self] body in
            self?.received(body)
        }
    }

    func signOut() async {
        stopDealer()
        pendingSignInClose?.cancel()
        pendingSignInClose = nil
        proactiveRefreshTask?.cancel()
        proactiveRefreshTask = nil
        mediaTriggerTask?.cancel()
        mediaTriggerTask = nil
        tokens = nil
        latestPlayback = nil
        latestWasPush = false
        activeConnectionID = nil
        activeDeviceID = nil
        isLoggedIn = false
        setMode(.signedOut)
        Keychain.set(nil, Self.legacyOAuthKeychainService)
        await WebCookies.clear(domain: "spotify.com")
        EventLog.log("spotify signed out")
        onPlaybackChanged?()
    }

    // MARK: Playback Sampling & Seek

    /// Called by `NowPlayingCoordinator` on each tick. Returns the live playback snapshot
    /// immediately (zero network latency), and runs a lightweight `spclient` reconciliation
    /// every 45s to keep the Connect-State session warm.
    func samplePlayback() -> PlaybackState? {
        guard isLoggedIn else { return nil }
        let now = Date()
        if connectionMode == .live, !stateSyncInFlight, now >= nextAllowedCall,
           now.timeIntervalSince(lastStateSync) >= Self.liveReconcileInterval {
            Task { await syncConnectState(reason: "reconcile") }
        }
        return latestPlayback
    }

    /// Jump Spotify playback to `ms`. Tries `spclient` Connect-State first (works across devices),
    /// and falls back to iOS MediaRemote seek (works on-device for Free accounts too).
    func seek(toMs ms: Int) async {
        let now = Date()
        if var current = latestPlayback {
            current.positionMs = ms
            current.sampledAt = now
            current.isPlaying = true
            latestPlayback = current
            latestWasPush = true
            onPlaybackChanged?()
        }
        if let target = activeDeviceID {
            do {
                try await withValidTokens { tokens in
                    try await SpotifyDealer.seekViaConnectState(
                        fromDeviceID: self.deviceID,
                        toDeviceID: target,
                        positionMs: ms,
                        tokens: tokens,
                        spclientHost: self.endpoints.spclientHost
                    )
                }
                return
            } catch {
                EventLog.log("spotify connect seek failed (\(error)); falling back to MediaRemote")
            }
        }
        let sent = MediaRemoteBridge.seek(toMs: ms)
        EventLog.log("spotify mediaRemote seek sent=\(sent)")
    }

    /// Fetch the full JSON `Cluster` from `spclient` using the active Dealer `connectionID`.
    private func syncConnectState(reason: String) async {
        guard isLoggedIn, !stateSyncInFlight, Date() >= nextAllowedCall, let connID = activeConnectionID else { return }
        stateSyncInFlight = true
        lastStateSync = Date()
        defer { stateSyncInFlight = false }
        do {
            let result = try await withValidTokens { tokens in
                try await SpotifyDealer.putConnectState(
                    deviceID: self.deviceID,
                    connectionID: connID,
                    tokens: tokens,
                    spclientHost: self.endpoints.spclientHost
                )
            }
            lastLoggedError = nil
            applyCluster(result, isPush: reason == "dealer-event", reason: reason)
        } catch SpotifyClient.SpotifyError.rateLimited(let retry) {
            recordRateLimit(retryAfter: retry, source: "spclient-\(reason)")
        } catch SpotifyClient.SpotifyError.unauthorized {
            logErrorOnce("spotify spclient unauthorized after token refresh")
        } catch is CancellationError {
            return
        } catch {
            logErrorOnce("spotify spclient (\(reason)) failed: \(error)")
        }
    }

    // MARK: Spotify Lyrics & Search (same web-player token)

    func lyrics(trackID: String) async throws -> TimedLyrics {
        guard isLoggedIn else { throw SpotifyLyrics.Failure.tokenRejected }
        return try await withValidLyricsTokens { tokens in
            try await SpotifyLyrics.fetch(trackID: trackID, tokens: tokens)
        }
    }

    func lyrics(isrc: String, durationMs: Int?) async throws -> TimedLyrics {
        guard isLoggedIn else { throw SpotifyLyrics.Failure.tokenRejected }
        let id: String? = try await withValidLyricsTokens { tokens in
            try await SpotifyLyrics.trackID(isrc: isrc, durationMs: durationMs, tokens: tokens)
        }
        guard let id else { throw SpotifyLyrics.Failure.notFound }
        var lyrics = try await self.lyrics(trackID: id)
        lyrics.source = (lyrics.source ?? "spotify") + " isrc=\(isrc)"
        return lyrics
    }

    func lyrics(title: String, artist: String, durationMs: Int?) async throws -> TimedLyrics {
        guard isLoggedIn else { throw SpotifyLyrics.Failure.tokenRejected }
        let id: String? = try await withValidLyricsTokens { tokens in
            try await SpotifyLyrics.trackID(title: title, artist: artist, durationMs: durationMs,
                                            tolerance: 1000, tokens: tokens)
        }
        guard let id else { throw SpotifyLyrics.Failure.notFound }
        var lyrics = try await self.lyrics(trackID: id)
        lyrics.source = (lyrics.source ?? "spotify") + " search"
        return lyrics
    }

    // MARK: Dealer WebSocket + spclient Connect-State

    private func startDealer() {
        guard running, isLoggedIn else { return }
        stopDealer()
        setMode(.connecting)
        dealerTask = Task { [weak self] in
            await self?.runDealerLoop()
        }
    }

    private func stopDealer() {
        dealerSleepTask?.cancel()
        dealerSleepTask = nil
        dealerTask?.cancel()
        dealerTask = nil
        activeConnectionID = nil
        activeSocket?.cancel(with: .goingAway, reason: nil)
        activeSocket = nil
    }

    private func runDealerLoop() async {
        var backoff: TimeInterval = 1
        endpoints = await SpotifyDealer.resolveEndpoints()
        EventLog.log("spotify endpoints dealer=\(endpoints.dealerHost) spclient=\(endpoints.spclientHost)")

        while !Task.isCancelled, running, isLoggedIn {
            let wait = nextAllowedCall.timeIntervalSinceNow
            if wait > 0 {
                setMode(.rateLimited)
                await dealerSleep(seconds: wait)
                continue
            }
            guard let current = await ensureFreshTokens() else {
                await dealerSleep(seconds: 15)
                continue
            }
            if connectionMode != .live { setMode(.connecting) }

            let ws = URLSession.shared.webSocketTask(
                with: SpotifyDealer.dealerURL(accessToken: current.access, host: endpoints.dealerHost)
            )
            activeSocket = ws
            ws.resume()

            let pingTask = Task { [weak ws] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(30))
                    guard !Task.isCancelled, let ws else { break }
                    do {
                        try await ws.send(.string(SpotifyDealer.pingMessage))
                    } catch {
                        ws.cancel(with: .abnormalClosure, reason: nil)
                        break
                    }
                }
            }

            var tokenInvalid = false
            var rateLimitWait: TimeInterval = 0

            while !Task.isCancelled, running, isLoggedIn {
                do {
                    let message = try await ws.receive()
                    let data: Data
                    switch message {
                    case .string(let s): data = Data(s.utf8)
                    case .data(let d): data = d
                    @unknown default: continue
                    }
                    switch SpotifyDealer.parseMessage(data, now: Date()) {
                    case .connected(let connectionID):
                        activeConnectionID = connectionID
                        do {
                            let cluster = try await SpotifyDealer.putConnectState(
                                deviceID: deviceID,
                                connectionID: connectionID,
                                tokens: current,
                                spclientHost: endpoints.spclientHost
                            )
                            lastStateSync = Date()
                            backoff = 1
                            lastLoggedError = nil
                            setMode(.live)
                            EventLog.log("spotify connect-state live (device=\(cluster.activeDeviceID ?? "none"))")
                            applyCluster(cluster, isPush: true, reason: "connect-state")
                        } catch SpotifyClient.SpotifyError.unauthorized {
                            tokenInvalid = true
                            ws.cancel(with: .goingAway, reason: nil)
                        } catch SpotifyClient.SpotifyError.rateLimited(let retry) {
                            rateLimitWait = recordRateLimit(retryAfter: retry, source: "connect-state")
                            ws.cancel(with: .goingAway, reason: nil)
                        } catch {
                            logErrorOnce("spotify connect-state register failed: \(error)")
                            ws.cancel(with: .abnormalClosure, reason: nil)
                        }

                    case .playback(let state, let device):
                        lastDealerPush = Date()
                        if let device { activeDeviceID = device }
                        applyPlayback(state, isPush: true, reason: "dealer")

                    case .pendingTrack(let pending, let device):
                        lastDealerPush = Date()
                        if let device { activeDeviceID = device }
                        resolvePendingTrack(pending, isPush: true, reason: "dealer")

                    case .stopped:
                        lastDealerPush = Date()
                        activeDeviceID = nil
                        if latestPlayback != nil {
                            latestPlayback = nil
                            latestWasPush = true
                            EventLog.log("spotify dealer: stopped")
                            onPlaybackChanged?()
                        }

                    case .refreshNeeded(let uri):
                        lastDealerPush = Date()
                        EventLog.log("spotify dealer push (\(uri)) -> syncing spclient")
                        Task { await self.syncConnectState(reason: "dealer-event") }

                    case .pong, .ignored:
                        break
                    }
                } catch {
                    if !Task.isCancelled, running, isLoggedIn, rateLimitWait == 0, !tokenInvalid {
                        let code = (ws.closeCode != .invalid) ? " close=\(ws.closeCode.rawValue)" : ""
                        logErrorOnce("spotify dealer disconnected\(code): \(error.localizedDescription)")
                    }
                    break
                }
            }

            pingTask.cancel()
            ws.cancel(with: .goingAway, reason: nil)
            if activeSocket === ws { activeSocket = nil }
            activeConnectionID = nil

            guard !Task.isCancelled, running, isLoggedIn else { break }

            if tokenInvalid {
                tokens?.expires = .distantPast
                await refreshTokens()
                backoff = 1
                continue
            }
            if rateLimitWait > 0 {
                await dealerSleep(seconds: rateLimitWait)
                backoff = 1
                continue
            }
            setMode(.connecting)
            await dealerSleep(seconds: backoff)
            backoff = min(30, backoff * 2)
        }
    }

    private func dealerSleep(seconds: TimeInterval) async {
        let task = Task<Void, Never> { _ = try? await Task.sleep(for: .seconds(seconds)) }
        dealerSleepTask = task
        await task.value
        if dealerSleepTask == task { dealerSleepTask = nil }
    }

    // MARK: MediaRemote Instant Trigger

    private func handleMediaSignal(playState: Bool) {
        guard running, isLoggedIn, Date() >= nextAllowedCall else { return }
        let signalTime = Date()
        mediaTriggerTask?.cancel()
        mediaTriggerTask = Task { [weak self] in
            try? await Task.sleep(for: Self.mediaDebounceDelay)
            guard !Task.isCancelled, let self, Date() >= self.nextAllowedCall else { return }
            // If Dealer already pushed after this signal, nothing more to do.
            if self.connectionMode == .live, self.lastDealerPush >= signalTime { return }
            await self.syncConnectState(reason: "media-signal")
        }
    }

    @discardableResult
    private func recordRateLimit(retryAfter: Int, source: String) -> TimeInterval {
        let wait = TimeInterval(max(5, retryAfter) + 2)
        let until = Date().addingTimeInterval(wait)
        if until > nextAllowedCall { nextAllowedCall = until }
        setMode(.rateLimited)
        EventLog.log("spotify rate limited (\(source)): pausing \(Int(wait))s")
        return wait
    }

    // MARK: State Updates

    private func applyCluster(_ cluster: SpotifyDealer.ClusterResult, isPush: Bool, reason: String) {
        activeDeviceID = cluster.activeDeviceID
        if let state = cluster.playback {
            applyPlayback(state, isPush: isPush, reason: reason)
        } else if let pending = cluster.pendingTrack {
            resolvePendingTrack(pending, isPush: isPush, reason: reason)
        } else {
            if latestPlayback != nil {
                latestPlayback = nil
                latestWasPush = isPush
                EventLog.log("spotify \(reason): nothing playing")
                onPlaybackChanged?()
            }
        }
    }

    private func resolvePendingTrack(_ pending: SpotifyDealer.PendingTrack, isPush: Bool, reason: String) {
        if let cached = trackCache[pending.trackID] {
            let state = PlaybackState(
                track: cached,
                positionMs: pending.positionMs,
                isPlaying: pending.isPlaying,
                sampledAt: pending.sampledAt
            )
            applyPlayback(state, isPush: isPush, reason: reason)
            return
        }
        let token = UUID()
        pendingResolveToken = token
        Task { [weak self] in
            guard let self else { return }
            do {
                let track = try await self.withValidTokens { tokens in
                    try await SpotifyDealer.fetchTrackMetadata(
                        trackID: pending.trackID,
                        tokens: tokens,
                        spclientHost: self.endpoints.spclientHost
                    )
                }
                guard self.pendingResolveToken == token else { return }
                if self.trackCache[pending.trackID] == nil {
                    self.trackCacheOrder.append(pending.trackID)
                    if self.trackCacheOrder.count > 100 {
                        let evicted = self.trackCacheOrder.removeFirst()
                        self.trackCache.removeValue(forKey: evicted)
                    }
                }
                self.trackCache[pending.trackID] = track
                let state = PlaybackState(
                    track: track,
                    positionMs: pending.positionMs,
                    isPlaying: pending.isPlaying,
                    sampledAt: pending.sampledAt
                )
                self.applyPlayback(state, isPush: isPush, reason: reason)
            } catch {
                self.logErrorOnce("spotify metadata (\(pending.trackID)) failed: \(error)")
            }
        }
    }

    private func applyPlayback(_ state: PlaybackState, isPush: Bool, reason: String) {
        let old = latestPlayback
        let changed = old?.track.isDifferentSong(from: state.track) != false
            || old?.isPlaying != state.isPlaying
            || abs((old?.extrapolatedPositionMs(now: state.sampledAt) ?? 0) - state.positionMs) > 2_000
        latestPlayback = state
        latestWasPush = isPush
        if state.isPlaying { lastPlayingAt = Date() }
        if changed {
            EventLog.log("spotify \(reason): \"\(state.track.title)\" \(state.isPlaying ? "playing" : "paused")@\(state.positionMs / 1000)s")
            onPlaybackChanged?()
        }
    }

    private func setMode(_ mode: ConnectionMode) {
        connectionMode = mode
        switch mode {
        case .signedOut: status = "Not signed in"
        case .connecting: status = "Connecting…"
        case .live: status = "Connected · Live"
        case .rateLimited: status = "Waiting for Spotify rate limit…"
        case .needsSignIn: status = "Signed out — sign in again"
        }
    }

    private func logErrorOnce(_ message: String) {
        guard message != lastLoggedError else { return }
        lastLoggedError = message
        EventLog.log(message)
    }

    // MARK: Tokens

    private func withValidTokens<T>(_ body: (SpotifyLyrics.Tokens) async throws -> T) async throws -> T {
        guard let current = await ensureFreshTokens() else { throw SpotifyClient.SpotifyError.unauthorized }
        do {
            return try await body(current)
        } catch SpotifyClient.SpotifyError.unauthorized {
            tokens?.expires = .distantPast
            await refreshTokens()
            guard let fresh = tokens, fresh.access != current.access else {
                await checkIfSignedOut()
                throw SpotifyClient.SpotifyError.unauthorized
            }
            return try await body(fresh)
        }
    }

    private func withValidLyricsTokens<T>(_ body: (SpotifyLyrics.Tokens) async throws -> T) async throws -> T {
        guard let current = await ensureFreshTokens() else { throw SpotifyLyrics.Failure.tokenRejected }
        do {
            return try await body(current)
        } catch SpotifyLyrics.Failure.tokenRejected {
            tokens?.expires = .distantPast
            await refreshTokens()
            guard let fresh = tokens, fresh.access != current.access else {
                await checkIfSignedOut()
                throw SpotifyLyrics.Failure.tokenRejected
            }
            return try await body(fresh)
        }
    }

    private func ensureFreshTokens() async -> SpotifyLyrics.Tokens? {
        guard isLoggedIn else { return nil }
        if (tokens?.expires ?? .distantPast) < Date().addingTimeInterval(Self.proactiveRefreshLeeway) {
            await refreshTokens()
        }
        return tokens
    }

    private func checkIfSignedOut() async {
        if await WebCookies.value("sp_dc", domain: "spotify.com") == nil {
            setMode(.needsSignIn)
            EventLog.log("spotify session cookie missing: sign in required")
        }
    }

    private func scheduleProactiveRefresh() {
        proactiveRefreshTask?.cancel()
        guard running, isLoggedIn, let expires = tokens?.expires else { return }
        let fireAt = expires.addingTimeInterval(-Self.proactiveRefreshLeeway)
        let delay = max(60, fireAt.timeIntervalSinceNow)
        proactiveRefreshTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self, self.running, self.isLoggedIn else { return }
            let before = self.tokens?.access
            await self.refreshTokens()
            if self.tokens?.access != before { self.startDealer() }
            self.scheduleProactiveRefresh()
        }
    }

    nonisolated func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        MainActor.assumeIsolated { received(message.body) }
    }

    private func received(_ body: Any) {
        guard let dict = body as? [String: String], let access = dict["access"], !access.isEmpty else { return }
        let incomingClient = dict["client"].flatMap { $0.isEmpty ? nil : $0 }
        let sameAccess = access == tokens?.access
        let newClient = incomingClient != nil && incomingClient != tokens?.client
        guard !sameAccess || newClient else { return }
        let client = incomingClient ?? tokens?.client
        Task { [weak self] in
            guard await WebCookies.value("sp_dc", domain: "spotify.com") != nil, let self else { return }
            let needsSignInCompletion = !self.isLoggedIn || self.connectionMode == .needsSignIn
            self.tokens = .init(access: access, client: client, expires: Date().addingTimeInterval(Self.tokenLifetime))
            self.isLoggedIn = true
            if self.connectionMode == .signedOut || self.connectionMode == .needsSignIn { self.setMode(.connecting) }
            if client != nil {
                self.releaseWaiters()
                if let pending = self.pendingSignInClose {
                    pending.cancel()
                    self.pendingSignInClose = nil
                    self.onSignedIn?()
                }
            }
            if needsSignInCompletion {
                EventLog.log("spotify signed in (clientToken=\(client != nil))")
                if client != nil {
                    self.onSignedIn?()
                } else {
                    self.pendingSignInClose?.cancel()
                    self.pendingSignInClose = Task { [weak self] in
                        try? await Task.sleep(for: .seconds(2))
                        guard !Task.isCancelled, let self else { return }
                        self.pendingSignInClose = nil
                        self.releaseWaiters()
                        self.onSignedIn?()
                    }
                }
                if self.running {
                    self.startDealer()
                    self.scheduleProactiveRefresh()
                }
            } else if client == nil {
                Task { [weak self] in
                    try? await Task.sleep(for: .milliseconds(1500))
                    self?.releaseWaiters()
                }
            }
        }
    }

    private func releaseWaiters() {
        tokenWaiters.forEach { $0.resume() }
        tokenWaiters = []
    }

    /// Load `open.spotify.com` off screen with the saved `sp_dc` login cookie; wait up to 20s for a fresh token.
    /// Deduplicated so concurrent callers share a single web-view load.
    private func refreshTokens() async {
        if let existing = tokenRefreshTask {
            await existing.value
            return
        }
        let task = Task<Void, Never> { [weak self] in
            guard let self else { return }
            let web = SignInWebView.makeWebView(script: Self.captureScript, userAgent: SignInWebView.safariUserAgent, handler: self)
            web.frame = CGRect(x: 0, y: 0, width: 400, height: 700)
            web.alpha = 0.01
            web.isUserInteractionEnabled = false
            if let window = UIApplication.shared.connectedScenes.compactMap({ ($0 as? UIWindowScene)?.keyWindow }).first {
                window.addSubview(web)
            }
            web.load(URLRequest(url: URL(string: "https://open.spotify.com/")!))
            self.refreshWeb = web

            let before = self.tokens?.access
            let timeout = Task { try? await Task.sleep(for: .seconds(20)); self.releaseWaiters() }
            await withCheckedContinuation { self.tokenWaiters.append($0) }
            timeout.cancel()
            if let web = self.refreshWeb {
                web.configuration.userContentController.removeScriptMessageHandler(forName: "carlyrics")
                web.removeFromSuperview()
                self.refreshWeb = nil
            }
            EventLog.log("spotify token \(self.tokens?.access != before ? "refreshed" : "refresh failed")")
        }
        tokenRefreshTask = task
        await task.value
        if tokenRefreshTask == task { tokenRefreshTask = nil }
    }
}
