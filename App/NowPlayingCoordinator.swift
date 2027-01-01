import Foundation
import CoreImage
import ImageIO
import os
import notify
import AVFAudio
import SwiftUI
import WidgetKit
import CarLyricsCore

/// The brain: samples the active source, fetches + caches lyrics on song change, runs the
/// SyncEngine every tick, publishes state for the in-app UI, and pushes the Live Activity
/// that renders on CarPlay.
@MainActor
final class NowPlayingCoordinator: ObservableObject {
    /// One instance for the app UI and `StartLyricsIntent`: a Shortcuts run can launch the app in
    /// the background, where no scene (and no `onAppear`) exists to create or start one.
    static let shared = NowPlayingCoordinator()
    enum SourceMode: String, CaseIterable, Identifiable {
        case auto, appleMusic, spotify, youtubeMusic
        #if targetEnvironment(simulator)
        case demo
        #endif
        var id: String { rawValue }
        var label: String {
            switch self {
            case .auto: "Auto"
            case .appleMusic: "Apple Music"
            case .spotify: "Spotify"
            case .youtubeMusic: "YouTube Music"
            #if targetEnvironment(simulator)
            case .demo: "Demo"
            #endif
            }
        }
    }

    @Published var sourceMode: SourceMode = .auto {
        didSet {
            guard oldValue != sourceMode else { return }
            EventLog.log("mode \(sourceMode.rawValue)")
            wakeLoop()
        }
    }
    /// What the widget draws behind the lyrics.
    enum LyricsBackground: String, CaseIterable, Identifiable {
        case solid, albumArt, glass
        var id: String { rawValue }
        var label: String {
            switch self {
            case .solid: "Solid"
            case .albumArt: "Album"
            case .glass: "Glass"
            }
        }
    }

    @Published var lyricsBackground: LyricsBackground {
        didSet {
            UserDefaults.standard.set(lyricsBackground.rawValue, forKey: Self.backgroundKey)
            if lyricsBackground == .albumArt, let track {
                prepareArtwork(for: track)
            }
            wakeLoop()
        }
    }
    @Published var solidColor: LyricsActivityAttributes.RGB {
        didSet {
            UserDefaults.standard.set([solidColor.r, solidColor.g, solidColor.b], forKey: Self.solidColorKey)
            wakeLoop()
        }
    }
    @Published var lineTransition: LyricsActivityAttributes.Transition {
        didSet {
            UserDefaults.standard.set(lineTransition.rawValue, forKey: Self.transitionKey)
            wakeLoop()
        }
    }
    /// The progress bar in the CarPlay Live Activity; off gives the lyrics their full size.
    @Published var carPlayProgress: Bool {
        didSet {
            UserDefaults.standard.set(carPlayProgress, forKey: Self.carPlayProgressKey)
            wakeLoop()
        }
    }
    /// Only show the Live Activity / Dynamic Island widget (and run background location keep-alive)
    /// while CarPlay is connected.
    @Published var carPlayOnly: Bool {
        didSet {
            UserDefaults.standard.set(carPlayOnly, forKey: Self.carPlayOnlyKey)
            syncKeepAlive()
            if !allowsLiveActivity {
                Task { await liveActivity.endAll(); refreshActivityDiagnostics() }
                if Self.shouldPauseForBackground(isInBackground: wasInBackground, allowsLiveActivity: false) {
                    pauseForBackground()
                }
            } else if loopTask == nil, !stoppedByIntent {
                start()
            }
            wakeLoop()
        }
    }
    /// Hide Lyrics While Driving: the lyrics give way to the song title while the car moves
    /// (speed from location), and come back when it stops.
    @Published var hideWhileDriving: Bool {
        didSet {
            UserDefaults.standard.set(hideWhileDriving, forKey: Self.hideWhileDrivingKey)
            keepAlive.wantsSpeed = hideWhileDriving
            wakeLoop()
        }
    }
    @Published private(set) var hidingForDriving = false
    /// Average colour of the current Apple Music artwork; nil for other sources or no art.
    private var albumColor: LyricsActivityAttributes.RGB?
    @Published private(set) var track: NowPlayingTrack?
    /// Apple Music artwork for the lyrics screen; nil for other sources.
    @Published private(set) var artwork: UIImage?
    @Published private(set) var lyrics: TimedLyrics?
    @Published private(set) var currentLineIndex: Int?
    @Published private(set) var status: String = "Idle" {
        didSet { if status != oldValue { EventLog.log("status \(status)") } }
    }
    /// Diagnostics for the background-freeze investigation: the largest gap (seconds) seen
    /// between consecutive ticks. If the app is suspended in the background, the tick after it
    /// resumes records a big gap → proves suspension. Stays ~1s if it never suspended.
    @Published private(set) var maxTickGap: Double = 0
    @Published private(set) var keepAliveStatus: BackgroundKeepAlive.Status = .starting
    /// Not published: it changes every location callback and would redraw the lyrics each second.
    var lastLocationUpdate: Date? { keepAlive.lastLocationUpdate }
    /// When each lyric line starts, for the in-app lyrics: a TimelineView switches lines exactly
    /// on these instead of on the 1s tick. Empty when paused or unsynced (the view then falls back
    /// to `currentLineIndex`). Published only when it actually changes (anchor/offset/song).
    @Published private(set) var lineDates: [Date] = []
    /// YouTube Music's position is unknown (a drag inside YouTube Music, or a song joined midway): the
    /// lyrics show unsynced and ask for a tap on the line being sung, which jumps the song there.
    @Published private(set) var positionUnknown = false
    /// Pre-blurred artwork for the lyrics background (blurred once per song, not live per frame).
    @Published private(set) var artworkBackdrop: UIImage?
    @Published private(set) var isCarPlayConnected = false
    @Published private(set) var activityUpdateAttempts = 0
    @Published private(set) var lastActivityUpdateAttempt: Date?
    @Published private(set) var activityHealth = ""
    @Published private(set) var tickGapEvents: [TickGapEvent] = []
    private var lastTickWallClock: Date?

    struct TickGapEvent: Codable, Identifiable {
        let timestamp: Date
        let gap: Double
        var id: Date { timestamp }
    }

    func resetDiagnostics() {
        maxTickGap = 0
        tickGapEvents = []
        UserDefaults.standard.removeObject(forKey: Self.tickGapsKey)
        liveActivity.resetDiagnostics()
        refreshActivityDiagnostics()
    }
    /// The sync offset in effect: this song's saved one, else the default (Settings › Sync).
    /// LRCLIB timings come from different uploaders, so each song can need its own.
    @Published private(set) var userOffsetMs: Int {
        didSet { engine.userOffsetMs = userOffsetMs }
    }
    private var songOffsets: [String: Int]

    /// The default sync for every song without its own (Settings › Sync).
    @Published private(set) var defaultOffsetMs: Int
    /// Whether the playing song has its own saved sync (set with the lyrics screen's Sync pill).
    @Published private(set) var currentSongHasOwnOffset = false

    /// The Sync pill: this song only, remembered for it. The default is untouched (it used to follow
    /// the latest adjustment, so fixing one odd song moved every other song too).
    func setOffsetForCurrentSong(_ ms: Int) {
        userOffsetMs = ms
        refreshLineDates() // the highlight moves now, not on the next tick
        wakeLoop()
        guard let key = track?.identityKey else { return }
        songOffsets[key] = ms
        currentSongHasOwnOffset = true
        UserDefaults.standard.set(songOffsets, forKey: Self.songOffsetsKey)
    }

    /// Settings › Sync default: applies now unless the playing song has its own.
    func setDefaultOffset(_ ms: Int) {
        defaultOffsetMs = ms
        UserDefaults.standard.set(ms, forKey: Self.offsetKey)
        if !currentSongHasOwnOffset {
            userOffsetMs = ms
            refreshLineDates()
            wakeLoop()
        }
    }

    /// Drop the playing song's own sync and go back to the default.
    func resetCurrentSongOffset() {
        guard let key = track?.identityKey else { return }
        songOffsets[key] = nil
        currentSongHasOwnOffset = false
        UserDefaults.standard.set(songOffsets, forKey: Self.songOffsetsKey)
        userOffsetMs = defaultOffsetMs
        refreshLineDates()
        wakeLoop()
    }

    let appleMusic = AppleMusicSource()
    let spotify = SpotifyAccount()
    let appleAccount = AppleMusicAccount()
    let youTube = YouTubeMusicSource.shared
    private let keepAlive = BackgroundKeepAlive()
    #if targetEnvironment(simulator)
    private let demoSource = DemoSource()
    #endif

    private let lrclib = LRCLibClient()
    private let lyricsPlus = LyricsPlusClient()
    private let store: LyricsStore = {
        let store = LyricsStore.caches()
        Task.detached(priority: .utility) { store.pruneExpired() } // off launch critical path
        return store
    }()
    private let liveActivity = LiveActivityController()
    private var engine = SyncEngine()

    private static let jsonEncoder = JSONEncoder()
    private static let jsonDecoder = JSONDecoder()

    private final class CachedArtwork: @unchecked Sendable {
        let artwork: UIImage
        let backdrop: UIImage?
        let albumColor: LyricsActivityAttributes.RGB?
        let activityJPEG: Data?
        init(artwork: UIImage, backdrop: UIImage?, albumColor: LyricsActivityAttributes.RGB?, activityJPEG: Data?) {
            self.artwork = artwork
            self.backdrop = backdrop
            self.albumColor = albumColor
            self.activityJPEG = activityJPEG
        }
    }

    private let artworkCache: NSCache<NSString, CachedArtwork> = {
        let cache = NSCache<NSString, CachedArtwork>()
        cache.countLimit = 12
        cache.totalCostLimit = 6 * 1024 * 1024
        return cache
    }()
    private var artworkTask: Task<Void, Never>?
    /// Track whose artwork download + Core Image blur was deferred while backgrounded with non-Album background.
    private var pendingArtworkTrack: NowPlayingTrack?
    /// Cache key of the JPEG currently written on disk as `artFile`, avoiding redundant App Group disk writes.
    private var lastWrittenArtKey: String?
    /// Pre-encoded `WordSweep` strings (`TimedLine.w`) per line of the active `lyrics`, built once per song.
    private var preEncodedWords: [String?]?

    private struct LyricWindowKey: Equatable {
        let lyricsRevision: UInt64
        let fromIndex: Int
        let count: Int
        let intro: Bool
        let songStart: Date
        let totalShiftMs: Int
        let words: Bool
        let slide: Bool
    }
    private var lastWindowCache: (key: LyricWindowKey, lines: [LyricsActivityAttributes.TimedLine])?

    private var lastPlayback: PlaybackState?
    /// Consecutive ticks with nothing playing. Debounces `clear()` so a 1-2s track-change gap
    /// (Apple Music briefly reports no item between songs) doesn't tear down the Live Activity.
    private var missCount = 0
    /// When Apple Music or Spotify last said it was playing, kept across launches (see `resolvePlayback`).
    /// In-memory value is exact; UserDefaults writes are throttled to once per 30s (plus flush on background/stop).
    private var knownSourcePlayedAt: Date
    private var lastPersistedKnownSourceAt: Date
    private var spotifyAnchor: PlaybackState?
    private var lastSpotifyPlaying = false
    private var spotifyStarts: [Date] = []
    private var spotifyStartsTrack: String?
    private var loopTask: Task<Void, Never>?
    private var loopSleepTask: Task<Void, Never>?
    private var expectedTickDelay: TimeInterval = 1
    private var observingRoutes = false
    private var lyricsFetchToken = UUID()
    private var lyricsRevision: UInt64 = 0
    /// Set after a network/HTTP failure so the current song's lyrics are retried, not given up on.
    private var lyricsRetryAt: Date?
    private var wasInBackground = false
    private var stoppedByIntent = false
    /// Grace window after `StartLyricsIntent` runs so CarPlay's `.carAudio` route has time to settle.
    private var intentGraceUntil = Date.distantPast
    private var lastHeartbeat = Date.distantPast
    private var songStartAnchor: Date?
    private var anchorTrack: NowPlayingTrack?
    private var isAtmosLikely = false
    private var lastUntrimmedActivityState: LyricsActivityAttributes.ContentState?
    private var lastTrimmedActivityState: (state: LyricsActivityAttributes.ContentState, bytes: Int)?

    private struct LineDatesKey: Equatable {
        let songStart: Date?
        let lyricsRevision: UInt64
        let totalShiftMs: Int
        let isPlaying: Bool
        let positionUnknown: Bool
    }
    private var lastLineDatesKey: LineDatesKey?

    private struct WidgetFeedKey: Equatable {
        let trackKey: String?
        let title: String?
        let artist: String?
        let background: LyricsActivityAttributes.RGB?
        let isPlaying: Bool
        let hidingForDriving: Bool
        let isSynced: Bool
        let songStart: Date?
        let lyricsRevision: UInt64
        let totalShiftMs: Int
        let pausedLineIndex: Int?
    }
    private var lastWidgetFeedKey: WidgetFeedKey?

    private static let offsetKey = "sync.userOffsetMs"
    private static let songOffsetsKey = "sync.songOffsetsMs"
    private static let backgroundKey = "lyrics.background"
    private static let solidColorKey = "lyrics.solidColor"
    private static let transitionKey = "lyrics.transition"
    private static let carPlayProgressKey = "lyrics.carPlayProgress"
    private static let carPlayOnlyKey = "lyrics.carPlayOnly"
    private static let hideWhileDrivingKey = "lyrics.hideWhileDriving"
    private static let tickGapsKey = "diagnostics.tickGaps"
    private static let carPlayKey = "diagnostics.carPlayConnected"
    private static let knownSourcePlayedAtKey = "auto.knownSourcePlayedAt"
    private static let significantTickGap: TimeInterval = 3
    private static let maxStoredTickGaps = 8
    private static let lyricsRetryDelay: TimeInterval = 15
    private static let heartbeatInterval: TimeInterval = 30
    private static let knownSourcePersistInterval: TimeInterval = 30

    init() {
        defaultOffsetMs = UserDefaults.standard.integer(forKey: Self.offsetKey)
        userOffsetMs = UserDefaults.standard.integer(forKey: Self.offsetKey)
        songOffsets = UserDefaults.standard.dictionary(forKey: Self.songOffsetsKey) as? [String: Int] ?? [:]
        lyricsBackground = UserDefaults.standard.string(forKey: Self.backgroundKey)
            .flatMap(LyricsBackground.init(rawValue:)) ?? .solid
        let rgb = UserDefaults.standard.array(forKey: Self.solidColorKey) as? [Double] ?? []
        solidColor = rgb.count == 3 ? .init(r: rgb[0], g: rgb[1], b: rgb[2]) : .black
        lineTransition = UserDefaults.standard.string(forKey: Self.transitionKey)
            .flatMap(LyricsActivityAttributes.Transition.init(rawValue:)) ?? .instant
        carPlayProgress = UserDefaults.standard.object(forKey: Self.carPlayProgressKey) as? Bool ?? true
        carPlayOnly = UserDefaults.standard.object(forKey: Self.carPlayOnlyKey) as? Bool ?? true
        hideWhileDriving = UserDefaults.standard.bool(forKey: Self.hideWhileDrivingKey)
        let savedKnownSource = UserDefaults.standard.object(forKey: Self.knownSourcePlayedAtKey) as? Date ?? .distantPast
        knownSourcePlayedAt = savedKnownSource
        lastPersistedKnownSourceAt = savedKnownSource
        engine.userOffsetMs = userOffsetMs
        if let data = UserDefaults.standard.data(forKey: Self.tickGapsKey),
           let stored = try? Self.jsonDecoder.decode([TickGapEvent].self, from: data) {
            tickGapEvents = stored
            maxTickGap = stored.map(\.gap).max() ?? 0
        }
        isCarPlayConnected = Self.currentRouteHasCarPlay
        isAtmosLikely = Self.atmosLikely
        liveActivity.onEndedBySystem = { [weak self] in self?.activityEndedBySystem() }
        spotify.onPlaybackChanged = { [weak self] in self?.wakeLoop() }
        appleMusic.onPlaybackChanged = { [weak self] in self?.wakeLoop() }
        youTube.onSignal = { [weak self] in self?.wakeLoop() }
        UserDefaults.standard.set(isCarPlayConnected, forKey: Self.carPlayKey)
        refreshActivityDiagnostics()
        #if targetEnvironment(simulator)
        sourceMode = .demo // no Music app on the simulator — start in the demo pipeline
        #endif
    }

    func start() {
        stoppedByIntent = false
        appleMusic.start()
        spotify.start()
        youTube.start()
        #if targetEnvironment(simulator)
        if ProcessInfo.processInfo.arguments.contains("-updateTest"), updateTestUntil == nil { runUpdateTest() }
        #endif
        handleCarPlayRouteChange()
        syncKeepAlive()
        guard loopTask == nil else { return }
        EventLog.log("app start state=\(Self.appState) widgetGroup=\(AppGroup.url != nil) build=\(Bundle.main.infoDictionary?["CFBundleVersion"] ?? "?") mode=\(sourceMode.rawValue) carplay=\(isCarPlayConnected)")
        EventLog.log("app group \(AppGroup.describe)") // diagnostic: is the folder shared with the widget?
        // Observer only once — start() can re-run from SwiftUI onAppear without meaning "restart".
        // Block observer on the main queue: AVAudioSession can post route changes off the main
        // thread, and a selector into this @MainActor class would trip Swift 6's isolation check.
        if !observingRoutes { // the loop can restart after Stop Car Lyrics; the observers stay
            observingRoutes = true
            // System pressure that could explain a frozen widget, for the event log.
            let center = NotificationCenter.default
            for (name, label) in [(UIApplication.didReceiveMemoryWarningNotification, "memory warning"),
                                  (UIApplication.willTerminateNotification, "will terminate"),
                                  (ProcessInfo.thermalStateDidChangeNotification, "thermal changed"),
                                  (Notification.Name.NSProcessInfoPowerStateDidChange, "power mode changed")] {
                _ = center.addObserver(forName: name, object: nil, queue: .main) { _ in
                    MainActor.assumeIsolated {
                        EventLog.log("system \(label): thermal=\(ProcessInfo.processInfo.thermalState.rawValue) lowpower=\(ProcessInfo.processInfo.isLowPowerModeEnabled) mem=\(os_proc_available_memory() / 1_048_576)MBfree")
                    }
                }
            }
            // Swiped away in the app switcher: end the location session and Spotify socket too,
            // or iOS keeps its Dynamic Island location pill (which reopens the app) after it's gone.
            _ = center.addObserver(forName: UIApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.flushKnownSourcePlayedAt()
                    self?.keepAlive.stop()
                    self?.spotify.stop()
                    EventLog.flush()
                }
            }
            // Screen off/on, to test whether freezes start when the display goes fully dark
            // (Akshat's lead, 2026-11-19). ponytail: SpringBoard's Darwin notification, not public
            // API; if a future iOS stops posting it, these lines just stop appearing.
            var screenToken: Int32 = 0
            notify_register_dispatch("com.apple.springboard.hasBlankedScreen", &screenToken, .main) { [weak self] token in
                var blanked: UInt64 = 0
                notify_get_state(token, &blanked)
                MainActor.assumeIsolated {
                    NowPlayingCoordinator.screenLit = blanked != 1
                    if blanked != 1 { self?.probeOnGlance() }
                    EventLog.log("screen \(blanked == 1 ? "off" : "on") locked=\(!UIApplication.shared.isProtectedDataAvailable)")
                }
            }
            _ = NotificationCenter.default.addObserver(
                forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.handleCarPlayRouteChange() }
            }
        }
        expectedTickDelay = 1
        lastTickWallClock = nil
        loopTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.tick()
                guard !Task.isCancelled, let self, self.loopTask != nil else { break }
                let delay = self.nextTickDelay
                self.expectedTickDelay = delay
                let sleeper = Task<Void, Never> { _ = try? await Task.sleep(for: .seconds(delay)) }
                self.loopSleepTask = sleeper
                await sleeper.value
                if self.loopSleepTask == sleeper { self.loopSleepTask = nil }
            }
        }
    }

    /// Cleanly suspend the tick loop and Spotify's Dealer WebSocket while backgrounded off CarPlay
    /// (zero wakeups, zero socket pings, zero battery drain). Resumes immediately on `.active`,
    /// CarPlay connect, `carPlayOnly = false`, or `startFromIntent()`.
    private func pauseForBackground() {
        flushKnownSourcePlayedAt()
        let wasActive = loopTask != nil
        loopSleepTask?.cancel()
        loopSleepTask = nil
        loopTask?.cancel()
        loopTask = nil
        lastTickWallClock = nil
        artworkTask?.cancel()
        artworkTask = nil
        spotify.pauseRealtime()
        if wasActive {
            EventLog.log("background idle: paused tick loop + spotify realtime")
        }
    }

    /// Interrupt the tick sleep immediately when a real-time Spotify push or MediaRemote signal lands.
    func wakeLoop() {
        loopSleepTask?.cancel()
    }

    /// `StartLyricsIntent` entry point. Starts the loop if a background launch skipped `onAppear`,
    /// then requests the activity right away: the intent's run is what lets iOS grant it from the
    /// background, so it can't wait for the next tick (and nothing may be playing yet).
    func startFromIntent() async {
        EventLog.log("intent: start lyrics (activity \(liveActivity.healthSummary))")
        // CarPlay Connects automations can fire a beat before AVAudioSession reports `.carAudio`.
        intentGraceUntil = Date().addingTimeInterval(15)
        start()
        wakeLoop()
        await liveActivity.ensureActivity(songId: track?.identityKey ?? "idle", initial: idleState)
        refreshActivityDiagnostics()
    }

    /// Tapping a lyric line jumps the song to where that line shows, as in Apple Music's own lyrics.
    /// Spotify needs the playback permission (logins from before it was asked for can't).
    var canSeek: Bool {
        guard lyrics?.isSynced == true, let source = track?.source else { return false }
        switch source {
        case .appleMusic, .youtubeMusic: return true
        case .spotify: return spotify.canSeek
        }
    }

    func seek(toLine index: Int) {
        guard canSeek, let lyrics, lyrics.lines.indices.contains(index), let source = track?.source else { return }
        // A line shows when position + user offset + file offset reaches its time (see SyncEngine).
        let positionMs = max(0, lyrics.lines[index].timeMs - lyrics.offsetMs - userOffsetMs)
        let now = Date()
        switch source {
        case .appleMusic:
            appleMusic.seek(toMs: positionMs)
        case .youtubeMusic:
            youTube.seek(toMs: positionMs)
            positionUnknown = false
        case .spotify:
            Task { [spotify] in
                await spotify.seek(toMs: positionMs)
            }
            if var anchor = spotifyAnchor {
                anchor.positionMs = positionMs
                anchor.sampledAt = now
                anchor.isPlaying = true
                spotifyAnchor = anchor
            }
            spotifyStarts = []
        }
        songStartAnchor = now.addingTimeInterval(-Double(positionMs) / 1000) // highlight jumps now
        refreshLineDates()
        wakeLoop()
        EventLog.log("seek to line \(index + 1) by tap [\(source.rawValue)]")
    }

    /// "Car Lyrics froze" (Siri / Shortcuts): a marked snapshot in the log at the moment the user
    /// saw the widget stuck, to line up with the push log and the system's jetsam reports.
    func markFreeze() {
        let session = AVAudioSession.sharedInstance()
        let am = appleMusic.sampleNow().map { "\($0.isPlaying ? "playing" : "paused")@\($0.positionMs / 1000)s" } ?? "none"
        let line = currentLineIndex.map { "\($0 + 1)/\(lyrics?.lines.count ?? 0)" } ?? "-"
        EventLog.log("FREEZE REPORTED state=\(Self.appState) song=\"\(track?.title ?? "-")\" line=\(line) act=[\(liveActivity.healthSummary)] lastPush=\(liveActivity.lastUpdateAttempt.map { "\(Int(Date().timeIntervalSince($0)))s ago" } ?? "never") am=\(am) other=\(session.isOtherAudioPlaying) carplay=\(isCarPlayConnected) loop=\(loopTask != nil) keepalive=\(keepAliveStatus) mem=\(os_proc_available_memory() / 1_048_576)MBfree thermal=\(ProcessInfo.processInfo.thermalState.rawValue)")
        EventLog.flush()
    }

    private static var appState: String {
        switch UIApplication.shared.applicationState {
        case .active: "fg"
        case .inactive: "inactive"
        case .background: "bg"
        @unknown default: "?"
        }
    }

    /// `StopLyricsIntent` entry point: end every lyrics activity, stop the loop and the
    /// location keep-alive, and clear the song, so nothing keeps the app awake. Opening the app
    /// (or the Start intent) brings it all back via `start()`.
    func stopFromIntent() async {
        EventLog.log("intent: stop lyrics")
        stoppedByIntent = true
        flushKnownSourcePlayedAt()
        spotify.stop()
        youTube.stopped()
        artworkTask?.cancel()
        artworkTask = nil
        loopSleepTask?.cancel()
        loopSleepTask = nil
        loopTask?.cancel()
        loopTask = nil
        lastTickWallClock = nil
        keepAlive.stop()
        await liveActivity.endAll()
        lastPlayback = nil
        track = nil
        artwork = nil
        artworkBackdrop = nil
        albumColor = nil
        artFile = nil
        lyrics = nil
        lyricsRevision &+= 1
        lastLineDatesKey = nil
        lastWidgetFeedKey = nil
        lastUntrimmedActivityState = nil
        lastTrimmedActivityState = nil
        currentLineIndex = nil
        lineDates = []
        status = "Stopped"
        refreshActivityDiagnostics()
    }

    // MARK: CarPlay update test

    /// Settings › Diagnostics › CarPlay Update Test: for 60s the activity shows a numbered card, pushed
    /// every 2s, that slides up like Apple Music's lyrics beside a live clock. Seen on the car, it shows
    /// whether pushed animations play there and how late pushes land (the 2026-11-14 drive saw 10–30s),
    /// which decides whether CarPlay can get a real per-line scroll.
    @Published private(set) var updateTestUntil: Date?
    private var updateTestStart = Date.distantPast
    private var updateTestLast = -1

    func runUpdateTest() {
        updateTestStart = Date()
        updateTestUntil = updateTestStart.addingTimeInterval(60)
        updateTestLast = -1
        EventLog.log("update test: start carplay=\(isCarPlayConnected)")
        wakeLoop()
    }

    /// One step of the update test; true while it runs.
    private func updateTestTick(_ now: Date) async -> Bool {
        guard let until = updateTestUntil else { return false }
        guard now < until else {
            updateTestUntil = nil
            EventLog.log("update test: done")
            return false
        }
        let n = Int(now.timeIntervalSince(updateTestStart) / 2)
        guard n != updateTestLast else { return true }
        updateTestLast = n
        var state = idleState
        state.title = "CarPlay Update Test"
        state.test = n
        state.songStart = updateTestStart
        state.pausedPositionMs = Int(now.timeIntervalSince(updateTestStart) * 1000) // the card's "sent" time
        let ensured = await liveActivity.ensureActivity(songId: track?.identityKey ?? "idle", initial: state)
        let pushed = await liveActivity.update(state)
        if ensured || pushed { refreshActivityDiagnostics() }
        EventLog.log("update test: #\(n) pushed")
        return true
    }

    /// Becoming active swaps in a fresh Live Activity if the current one is a leftover or has
    /// been through the background — so a frozen widget recovers just by opening the app (no
    /// clearing it, no force-quit). See `LiveActivityController.restart()`.
    func scenePhaseChanged(_ phase: ScenePhase) {
        EventLog.log("phase \(phase)")
        switch phase {
        case .active:
            wasInBackground = false
            start() // idempotent; restarts the loop & Spotify realtime after Stop Car Lyrics or off-CarPlay background
            spotify.appBecameActive()
            syncKeepAlive()
            keepAlive.appBecameActive()
            if let pending = pendingArtworkTrack, pending.identityKey == track?.identityKey {
                pendingArtworkTrack = nil
                prepareArtwork(for: pending)
            }
            wakeLoop()
            if allowsLiveActivity {
                Task { await liveActivity.restart(); refreshActivityDiagnostics() }
            } else {
                Task { await liveActivity.endAll(); refreshActivityDiagnostics() }
            }
        case .background:
            wasInBackground = true
            flushKnownSourcePlayedAt()
            syncKeepAlive()
            liveActivity.appEnteredBackground()
            if Self.shouldPauseForBackground(isInBackground: true, allowsLiveActivity: allowsLiveActivity) {
                pauseForBackground()
            }
        default:
            break
        }
    }

    nonisolated static func shouldEndActivity(wasCarPlayConnected: Bool, isCarPlayConnected: Bool) -> Bool {
        wasCarPlayConnected && !isCarPlayConnected
    }

    nonisolated static func shouldShowLiveActivity(carPlayOnly: Bool, isCarPlayConnected: Bool, inIntentGrace: Bool = false) -> Bool {
        !carPlayOnly || isCarPlayConnected || inIntentGrace
    }

    nonisolated static func shouldPauseForBackground(isInBackground: Bool, allowsLiveActivity: Bool) -> Bool {
        isInBackground && !allowsLiveActivity
    }

    private var allowsLiveActivity: Bool {
        Self.shouldShowLiveActivity(
            carPlayOnly: carPlayOnly,
            isCarPlayConnected: isCarPlayConnected,
            inIntentGrace: Date() < intentGraceUntil
        )
    }

    private static var currentRouteHasCarPlay: Bool {
        AVAudioSession.sharedInstance().currentRoute.outputs.contains { $0.portType == .carAudio }
    }

    private func handleCarPlayRouteChange() {
        let connected = Self.currentRouteHasCarPlay
        let atmos = Self.atmosLikely
        let atmosChanged = atmos != isAtmosLikely
        isAtmosLikely = atmos
        let shouldEnd = Self.shouldEndActivity(
            wasCarPlayConnected: isCarPlayConnected,
            isCarPlayConnected: connected
        )
        let changed = connected != isCarPlayConnected
        if changed {
            EventLog.log("carplay \(connected ? "connected" : "disconnected")")
            UserDefaults.standard.set(connected, forKey: Self.carPlayKey)
        }
        if !connected { wordsOff = false } // the safety net lasts one drive
        if (changed || atmosChanged), let storedLyrics, let track { setLyrics(storedLyrics, for: track) } // speaker ↔ car: Atmos or stereo
        if shouldEnd { intentGraceUntil = .distantPast }
        isCarPlayConnected = connected
        syncKeepAlive()
        if shouldEnd || !allowsLiveActivity {
            Task { await liveActivity.endAll(); refreshActivityDiagnostics() }
            if Self.shouldPauseForBackground(isInBackground: wasInBackground, allowsLiveActivity: allowsLiveActivity) {
                pauseForBackground()
            }
        } else if loopTask == nil, !stoppedByIntent {
            start()
        }
        if changed { wakeLoop() }
    }

    private func syncKeepAlive() {
        keepAlive.wantsSpeed = hideWhileDriving
        if allowsLiveActivity {
            keepAlive.start()
        } else {
            keepAlive.stop()
        }
    }

    // MARK: Tick loop

    /// Ticks since the last heartbeat, for the log: ~30 plus a few per line; far more means the loop runs away.
    private var ticksSinceHeartbeat = 0

    private func tick() async {
        ticksSinceHeartbeat += 1
        let now = Date()
        if let last = lastTickWallClock {
            let gap = now.timeIntervalSince(last)
            // Account for intentional adaptive idle/paused sleep so only real suspensions register.
            let unexpectedGap = max(0, gap - max(0, expectedTickDelay - 1))
            if unexpectedGap > maxTickGap { maxTickGap = unexpectedGap }
            if unexpectedGap > Self.significantTickGap { recordTickGap(unexpectedGap, at: now) }
        }
        lastTickWallClock = now
        if keepAlive.isRunning != allowsLiveActivity { syncKeepAlive() }
        if Self.shouldPauseForBackground(isInBackground: wasInBackground, allowsLiveActivity: allowsLiveActivity) {
            await liveActivity.endAll()
            refreshActivityDiagnostics()
            pauseForBackground()
            return
        }
        let keepAliveNow = keepAlive.status
        if keepAliveNow != keepAliveStatus {
            EventLog.log("keep-alive \(keepAliveNow)")
            keepAliveStatus = keepAliveNow
        }
        let hiding = hideWhileDriving && keepAlive.isDriving
        if hiding != hidingForDriving {
            EventLog.log("driving: lyrics \(hiding ? "hidden" : "back")")
            hidingForDriving = hiding
            publishWidgetFeed()
        }
        heartbeatIfDue(now)
        if await updateTestTick(now) { return } // the lyrics wait while the update test runs

        guard let playback = await resolvePlayback() else {
            missCount += 1
            if missCount >= 3, lastPlayback != nil { clear() } // debounce brief track-change gaps
            return
        }
        missCount = 0

        // The same song on another service is a new track: its lyrics, art and tap-to-jump differ.
        if playback.track.isDifferentSong(from: track) || playback.track.source != track?.source {
            track = playback.track
            currentSongHasOwnOffset = songOffsets[playback.track.identityKey] != nil
            userOffsetMs = songOffsets[playback.track.identityKey] ?? defaultOffsetMs
            prepareArtwork(for: playback.track)
            EventLog.log("song \"\(playback.track.title)\" — \(playback.track.artist) [\(playback.track.source.rawValue)]")
            loadLyrics(for: playback.track) // non-blocking: fetch runs async, loop keeps ticking
        } else if let retryAt = lyricsRetryAt, now >= retryAt {
            loadLyrics(for: playback.track)
        }
        lastPlayback = playback
        let unknown = playback.track.source == .youtubeMusic && !youTube.positionKnown
        if unknown != positionUnknown {
            positionUnknown = unknown
            EventLog.log("youtube music position \(unknown ? "unknown: asking for a tap" : "known")")
        }

        let posNow = playback.extrapolatedPositionMs(now: Date())
        await updateSync(positionMs: posNow, playback: playback)
    }

    private func markKnownSourcePlayed(at now: Date = Date()) {
        knownSourcePlayedAt = now
        if now.timeIntervalSince(lastPersistedKnownSourceAt) >= Self.knownSourcePersistInterval {
            lastPersistedKnownSourceAt = now
            UserDefaults.standard.set(now, forKey: Self.knownSourcePlayedAtKey)
        }
    }

    private func flushKnownSourcePlayedAt() {
        guard knownSourcePlayedAt != lastPersistedKnownSourceAt else { return }
        lastPersistedKnownSourceAt = knownSourcePlayedAt
        UserDefaults.standard.set(knownSourcePlayedAt, forKey: Self.knownSourcePlayedAtKey)
    }

    /// YouTube Music is only "other audio" plus its history's newest song, and on 2026-11-27 iOS reported
    /// other audio for hours with Apple Music paused: last night's YouTube Music song took the lyrics
    /// each time Apple Music paused or changed song. So it leads only after Apple Music or Spotify was
    /// last seen (`knownSourceAt`) when its history has a newer song, or a "playing changed" signal came
    /// that they didn't cause (the same song played again in YouTube Music leaves history as it was).
    /// 2 s covers a tick between Apple Music's or Spotify's last reading and their own signal.
    nonisolated static func youTubeMayLead(songSince: Date?, playSignal: Date, knownSourceAt: Date) -> Bool {
        (songSince ?? .distantPast) > knownSourceAt || playSignal > knownSourceAt.addingTimeInterval(2)
    }

    /// Choose the source to read this tick.
    private func resolvePlayback() async -> PlaybackState? {
        switch sourceMode {
        case .appleMusic:
            return appleMusic.sampleNow()
        case .spotify:
            return await spotifyPlayback()
        case .youtubeMusic:
            return youTube.sampleNow()
        case .auto:
            // Whatever is playing: Apple Music (a cheap local read), Spotify, then YouTube Music, which
            // is only looked at when neither plays (it can't tell apps apart). Paused: the last one.
            // Only one of them plays at a time, so Apple Music or Spotify playing means YouTube Music stopped.
            if let am = appleMusic.sampleNow(), am.isPlaying { markKnownSourcePlayed(); youTube.otherPlaying(); return am }
            let sp = spotify.isLoggedIn ? await spotifyPlayback() : nil
            if let sp, sp.isPlaying { markKnownSourcePlayed(); youTube.otherPlaying(); return sp }
            let knownAt = max(knownSourcePlayedAt, appleMusic.changedAt)
            if let yt = youTube.sampleNow(otherSourceAt: knownAt) {
                // Already the song and still playing: it keeps the lyrics (an Apple Music notice while it stays
                // paused used to hand them to its paused song). Otherwise it needs something Apple Music
                // and Spotify didn't cause.
                if track?.source == .youtubeMusic && yt.isPlaying { return yt }
                if Self.youTubeMayLead(songSince: youTube.songSince, playSignal: youTube.lastPlaySignal, knownSourceAt: knownAt),
                   yt.isPlaying || track?.source == .youtubeMusic { return yt }
            }
            return sp ?? appleMusic.sampleNow()
        #if targetEnvironment(simulator)
        case .demo:
            return demoSource.sampleNow()
        #endif
        }
    }

    /// Read Spotify's live playback state (pushed instantaneously via Dealer WebSocket, with
    /// MediaRemote + REST fallback). Smooths steady-state REST wobble without delaying real pushes,
    /// track changes, pauses/resumes or seeks.
    private func spotifyPlayback() async -> PlaybackState? {
        guard spotify.isLoggedIn else {
            spotifyAnchor = nil
            spotifyStarts = []
            spotifyStartsTrack = nil
            lastSpotifyPlaying = false
            return nil
        }
        guard var state = spotify.samplePlayback() else {
            spotifyAnchor = nil
            spotifyStarts = []
            spotifyStartsTrack = nil
            lastSpotifyPlaying = false
            return nil
        }
        let start = state.sampledAt.addingTimeInterval(-Double(state.positionMs) / 1000)
        let resetSmoothing = spotify.latestWasPush
            || !state.isPlaying
            || state.isPlaying != lastSpotifyPlaying
            || state.track.identityKey != spotifyStartsTrack
        if resetSmoothing { spotifyStarts = [] }
        spotifyStartsTrack = state.track.identityKey
        lastSpotifyPlaying = state.isPlaying
        let smoothed = Self.smoothedStart(&spotifyStarts, adding: start)
        if state.isPlaying { state.sampledAt = smoothed.addingTimeInterval(Double(state.positionMs) / 1000) }
        spotifyAnchor = state
        return state
    }

    // MARK: Lyrics

    /// Load lyrics for a newly-detected song. Cached lyrics resolve synchronously (instant); a
    /// network lookup runs in a separate task so it never blocks the 1s tick loop — the
    /// current song's activity keeps advancing while the next song's lyrics download.
    /// Order: the song's own service (Apple Music's word-timed lyrics / Spotify's), then LRCLIB.
    private func loadLyrics(for track: NowPlayingTrack) {
        // New token FIRST, so a still-running fetch for the previous song can't land on this one
        // (it used to overwrite a cached song's lyrics when you skipped quickly).
        let token = UUID()
        lyricsFetchToken = token
        lyricsRetryAt = nil
        currentLineIndex = nil
        let cached = store.load(for: track)
        if let cached {
            // The cache keeps the original script; romanize on load so converter fixes apply.
            setLyrics(cached, for: track)
            status = cached.isSynced ? "Synced lyrics (cached)" : "Plain lyrics (cached)"
            // A cached LRCLIB copy is upgraded once, in the background, when a service can do better.
            guard !services(for: track, cached: cached).isEmpty else { return }
        } else {
            status = "Fetching lyrics…"
            lyrics = nil
        }
        Task { [weak self] in await self?.fetchLyrics(for: track, token: token, cached: cached) }
    }

    /// The services to ask, in order, before LRCLIB:
    /// - Apple Music songs: Apple's lyrics ("apple"), then LyricsPlus word-timed ("lyricsplus",
    ///   zero-login fallback when Apple Music account isn't connected), then Spotify's for the same
    ///   recording by ISRC and only at the same length ("spotify-isrc").
    /// - Spotify songs: Apple's word-timed lyrics of the same recording ("apple-twin"), then
    ///   LyricsPlus word-timed ("lyricsplus", zero-login Apple/Musixmatch syllable sync), then
    ///   Spotify's own line-timed lyrics ("spotify").
    /// - YouTube Music songs: Apple's ("apple-twin"), then LyricsPlus ("lyricsplus"), then YouTube
    ///   Music's own line-timed lyrics ("youtube").
    /// Word-timed lyrics for a Spotify or YouTube Music song are shifted to that service's copy,
    /// measured against the service's own lyrics (`LyricsAlign`; Akshat's plan, 2026-11-28).
    /// None when the cache already holds a service's word-timed lyrics; a service that had none is skipped.
    private func services(for track: NowPlayingTrack, cached: TimedLyrics?) -> [String] {
        var names: [String] = []
        let canUseApple = appleAccount.enabled && !appleAccount.needsSignIn
        switch track.source {
        case .appleMusic:
            if canUseApple, track.catalogID?.isEmpty == false {
                names.append("apple")
            }
            names.append("lyricsplus")
            if canUseApple, track.catalogID?.isEmpty == false, spotify.isLoggedIn {
                names.append("spotify-isrc")
            }
        case .spotify:
            if canUseApple { names.append("apple-twin") }
            names.append("lyricsplus")
            if spotify.isLoggedIn, track.catalogID?.isEmpty == false { names.append("spotify") }
        case .youtubeMusic:
            // Apple's by title + artist, within a second (YouTube gives whole seconds).
            if canUseApple { names.append("apple-twin") }
            names.append("lyricsplus")
            if track.catalogID?.isEmpty == false { names.append("youtube") }
        }
        guard let source = cached?.source else { return names }
        // Build 12 cached Apple's lyrics without the lyricOffset fix (no "leadingSilence=" note): once more.
        if source.hasPrefix("apple"), !source.contains("leadingSilence=") { return names.filter { $0.hasPrefix("apple") } }
        // A Spotify or YouTube song kept with line-timed lyrics: try once for word timing (Apple or LyricsPlus).
        if source.hasPrefix("spotify") || source.hasPrefix("youtube") {
            let wordUpgrades = names.filter { ($0 == "apple-twin" || $0 == "lyricsplus") && !source.contains(" \($0)=none") }
            if !wordUpgrades.isEmpty { return wordUpgrades }
            return []
        }
        // Apple's lyrics for a Spotify or YouTube Music song from before the alignment: once more, to align.
        if source.contains("twin("), !source.contains("aligned="), names.contains("apple-twin") { return ["apple-twin"] }
        if source.hasPrefix("lyricsplus"), track.source != .appleMusic, !source.contains("aligned=") { return ["lyricsplus"] }
        if source.hasPrefix("apple") || source.hasPrefix("lyricsplus") { return [] }
        return names.filter { !source.contains(" \($0)=none") }
    }

    private func fetchLyrics(for track: NowPlayingTrack, token: UUID, cached: TimedLyrics?) async {
        var missed: [String] = [] // services that said they have none: remembered, so not asked again
        let marks = { missed.map { " \($0)=none" }.joined() }
        let serviceList = services(for: track, cached: cached)

        // Reuse already-cached own lyrics (during a background word-timing upgrade) or prefetch
        // `ownLyrics` concurrently alongside `apple-twin` / `lyricsplus` so alignment + fallback add
        // zero serial network latency (max(T_word, T_own) instead of T_word + T_own).
        let cachedIsOwn: Bool = {
            guard let cached, cached.isSynced, let src = cached.source else { return false }
            switch track.source {
            case .spotify: return src.hasPrefix("spotify")
            case .youtubeMusic: return src.hasPrefix("youtube")
            case .appleMusic: return false
            }
        }()
        let needsOwn = track.source != .appleMusic
            && serviceList.contains { $0 == "apple-twin" || $0 == "lyricsplus" || $0 == "spotify" || $0 == "youtube" }
        var ownResult: Result<TimedLyrics, Error>? = cachedIsOwn ? cached.map { .success($0) } : nil
        let ownTask: Task<Result<TimedLyrics, Error>, Never>? = (!cachedIsOwn && needsOwn)
            ? Task { [weak self] in
                guard let self else { return .failure(CancellationError()) }
                do { return .success(try await self.ownLyrics(for: track)) }
                catch { return .failure(error) }
            }
            : nil
        defer { ownTask?.cancel() }

        func resolveOwnResult() async -> Result<TimedLyrics, Error> {
            if let ownResult { return ownResult }
            if let ownTask {
                let r = await ownTask.value
                ownResult = r
                return r
            }
            do {
                let r = try await ownLyrics(for: track)
                ownResult = .success(r)
                return .success(r)
            } catch {
                ownResult = .failure(error)
                return .failure(error)
            }
        }

        for name in serviceList {
            do {
                var fetched: TimedLyrics
                switch name {
                case "apple": fetched = try await appleAccount.lyrics(songID: track.catalogID ?? "")
                case "apple-twin":
                    fetched = try await appleAccount.lyrics(twinOf: track)
                    // Shift Apple's word timing onto the service's copy, measured against its own lyrics.
                    let own = try? await resolveOwnResult().get()
                    let shift = own.flatMap { LyricsAlign.offsetMs(apple: fetched, own: $0) }
                    fetched.offsetMs -= shift ?? 0 // offsetMs > 0 shows lyrics sooner
                    fetched.source = (fetched.source ?? name) + " aligned=\(shift.map { "\($0)ms" } ?? "none")"
                case "lyricsplus":
                    fetched = try await lyricsPlus.lyrics(for: track, wordsOnly: true)
                    if track.source != .appleMusic {
                        // Align LyricsPlus's word timing onto Spotify's / YouTube Music's own clock.
                        let own = try? await resolveOwnResult().get()
                        let shift = own.flatMap { LyricsAlign.offsetMs(apple: fetched, own: $0) }
                        fetched.offsetMs -= shift ?? 0
                        fetched.source = (fetched.source ?? name) + " aligned=\(shift.map { "\($0)ms" } ?? "none")"
                    }
                case "youtube":
                    fetched = try await resolveOwnResult().get()
                case "spotify-isrc":
                    guard let isrc = await appleAccount.isrc(songID: track.catalogID ?? "") else { throw SpotifyLyrics.Failure.notFound }
                    fetched = try await spotify.lyrics(isrc: isrc, durationMs: track.durationMs)
                default:
                    fetched = try await resolveOwnResult().get()
                }
                guard lyricsFetchToken == token else { return }
                fetched.source = (fetched.source ?? name) + marks()
                show(fetched, for: track)
                return
            } catch {
                let none = (error as? AppleMusicLyrics.Failure) == .notFound
                    || (error as? LyricsPlusClient.Failure) == .notFound
                    || (error as? SpotifyLyrics.Failure) == .notFound
                    || (error as? YouTubeMusicSource.LyricsError) == .notFound
                EventLog.log("lyrics \"\(track.title)\" \(name) \(none ? "has none" : "failed: \(error)")")
                guard lyricsFetchToken == token else { return }
                if none { missed.append(name) }
            }
        }
        if var cached {
            if !missed.isEmpty { cached.source = (cached.source ?? "lrclib") + marks(); store.save(cached, for: track) }
            return // keep showing the cached copy
        }
        do {
            var fetched = try await lrclib.lyrics(for: track)
            guard lyricsFetchToken == token else { return } // superseded by a newer song
            fetched.source = (fetched.source ?? "lrclib") + marks()
            show(fetched, for: track)
        } catch let LRCLibClient.LRCLibError.badResponse(code) {
            guard lyricsFetchToken == token else { return }
            lyrics = nil
            status = "Lyrics HTTP error \(code), retrying"
            lyricsRetryAt = Date().addingTimeInterval(Self.lyricsRetryDelay)
        } catch is LRCLibClient.LRCLibError {
            guard lyricsFetchToken == token else { return }
            lyrics = nil
            status = "No lyrics found"
        } catch {
            guard lyricsFetchToken == token else { return }
            lyrics = nil
            status = "Lyrics fetch failed: \((error as NSError).localizedDescription), retrying"
            lyricsRetryAt = Date().addingTimeInterval(Self.lyricsRetryDelay)
        }
    }

    /// The song's service's own timed lyrics: Spotify's (Musixmatch) or YouTube Music's (LyricFind).
    private func ownLyrics(for track: NowPlayingTrack) async throws -> TimedLyrics {
        guard let id = track.catalogID, !id.isEmpty else { throw AppleMusicLyrics.Failure.notFound }
        switch track.source {
        case .spotify:
            guard spotify.isLoggedIn else { throw SpotifyLyrics.Failure.notFound }
            return try await spotify.lyrics(trackID: id)
        case .youtubeMusic: return try await YouTubeMusicSource.timedLyrics(videoID: id)
        case .appleMusic: throw AppleMusicLyrics.Failure.notFound
        }
    }

    private func show(_ fetched: TimedLyrics, for track: NowPlayingTrack) {
        EventLog.log("lyrics \"\(track.title)\" \(fetched.source ?? "?") lines=\(fetched.lines.count) synced=\(fetched.isSynced) words=\(fetched.lines.contains { $0.words != nil }) offset=\(fetched.offsetMs)ms")
        setLyrics(fetched, for: track)
        store.save(fetched, for: track) // original script, so romanizer fixes reach cached songs
        status = fetched.isSynced ? "Synced lyrics" : "Plain lyrics (no timing)"
        wakeLoop()
    }

    /// The lyrics as stored (original script, no Atmos shift), to re-derive `lyrics` when the route changes.
    private var storedLyrics: TimedLyrics?

    /// Shows `stored`: romanized, and shifted by Apple's Dolby Atmos offset when Apple Music is likely
    /// playing the Atmos version (it does on the iPhone's speakers and AirPods/Beats by default, never
    /// in the car), since the TTML's times are for the stereo recording.
    private func setLyrics(_ stored: TimedLyrics, for track: NowPlayingTrack) {
        storedLyrics = stored
        var display = Transliterator.romanized(stored)
        let atmos = isAtmosLikely
        if track.source == .appleMusic, let spatial = stored.spatialLyricOffsetMs, atmos {
            display.offsetMs -= spatial // offsetMs > 0 = sooner; Apple's offset > 0 = later
        }
        if display.offsetMs != lyrics?.offsetMs || display.lines != lyrics?.lines {
            EventLog.log("lyrics timing \"\(track.title)\" atmos=\(atmos) shift=\(display.offsetMs)ms")
        }
        lyrics = display
        lyricsRevision &+= 1
        preEncodedWords = Self.encodeWordPayloads(for: display)
        lastWindowCache = nil
        refreshLineDates()
    }

    /// Pre-encodes each line's `WordSweep` payload once when lyrics load so the 1s tick loop and
    /// `slideParts` never re-run `WordSweep.encode` or allocate `[WordSweep.Word]` per tick.
    private static func encodeWordPayloads(for lyrics: TimedLyrics) -> [String?]? {
        guard lyrics.lines.contains(where: { $0.words?.isEmpty == false }) else { return nil }
        return lyrics.lines.map { line in
            guard let w = line.words, !w.isEmpty else { return nil }
            let base = line.timeMs
            let timed = w.indices.map { k in
                let end = w[k].endMs ?? (k + 1 < w.count ? w[k + 1].timeMs : line.endMs ?? w[k].timeMs + 300)
                return WordSweep.Word(chars: w[k].text.count, start: Double(w[k].timeMs - base) / 1000,
                                      end: Double(end - base) / 1000)
            }
            return WordSweep.encode(timed)
        }
    }

    /// Apple Music's default ("Automatic") plays Dolby Atmos on the iPhone's speakers and on
    /// AirPods/Beats; other headphones, CarPlay and AirPlay get stereo.
    nonisolated static var atmosLikely: Bool {
        guard let out = AVAudioSession.sharedInstance().currentRoute.outputs.first else { return false }
        switch out.portType {
        case .builtInSpeaker: return true
        case .bluetoothA2DP, .bluetoothLE: return ["AirPods", "Beats"].contains { out.portName.localizedCaseInsensitiveContains($0) }
        default: return false
        }
    }

    /// Prepares artwork, blurred backdrop, average colour, and 96px Live Activity JPEG off `@MainActor`,
    /// backed by a bounded LRU `NSCache` so skipping back to a recent track is instant with zero network
    /// or Core Image GPU cost. Defers all artwork network/GPU/disk work while backgrounded unless the
    /// user selected the Album background (CarPlay drives on Glass/Solid pay zero artwork cost).
    private func prepareArtwork(for song: NowPlayingTrack) {
        artworkTask?.cancel()
        artworkTask = nil
        let needsActivityArt = lyricsBackground == .albumArt
        if wasInBackground && !needsActivityArt {
            pendingArtworkTrack = song
            artwork = nil
            artworkBackdrop = nil
            albumColor = nil
            artFile = nil
            return
        }
        pendingArtworkTrack = nil
        let cacheKeyString = song.artworkURL ?? "\(song.source.rawValue)|\(song.identityKey)"

        if let cached = artworkCache.object(forKey: cacheKeyString as NSString) {
            artwork = cached.artwork
            artworkBackdrop = cached.backdrop
            albumColor = cached.albumColor
            if !needsActivityArt {
                artFile = nil
                return
            }
            if lastWrittenArtKey == cacheKeyString, artFile != nil {
                return
            }
            artFile = nil
            let jpeg = cached.activityJPEG ?? Self.renderActivityJPEG(from: cached.backdrop)
            let songKey = song.identityKey
            artworkTask = Task.detached(priority: .userInitiated) { [weak self] in
                let fileName = Self.writeActivityArt(jpeg: jpeg)
                guard !Task.isCancelled else { return }
                await MainActor.run { [weak self] in
                    guard let self, self.track?.identityKey == songKey else { return }
                    self.artFile = fileName
                    self.lastWrittenArtKey = fileName != nil ? cacheKeyString : nil
                    self.publishWidgetFeed()
                    self.wakeLoop()
                }
            }
            return
        }

        // Cache miss: grab local image (Apple Music / Simulator Demo) or download remote URL off main actor.
        var localImage: UIImage?
        #if targetEnvironment(simulator)
        if sourceMode == .demo { localImage = DemoSource.artwork }
        #endif
        if localImage == nil, song.source == .appleMusic {
            localImage = appleMusic.artworkImage()
        }

        artwork = localImage
        artworkBackdrop = nil
        albumColor = nil
        artFile = nil

        let remoteURL = localImage == nil ? song.artworkURL.flatMap(URL.init(string:)) : nil
        guard localImage != nil || remoteURL != nil else {
            if needsActivityArt, lastWrittenArtKey != nil {
                lastWrittenArtKey = nil
                Task.detached(priority: .utility) { _ = Self.writeActivityArt(jpeg: nil) }
            }
            return
        }

        let localSeed = localImage.map { CachedArtwork(artwork: $0, backdrop: nil, albumColor: nil, activityJPEG: nil) }
        let songKey = song.identityKey
        artworkTask = Task.detached(priority: .userInitiated) { [weak self] in
            var image = localSeed?.artwork
            if image == nil, let url = remoteURL, let (data, _) = try? await URLSession.shared.data(from: url) {
                image = Self.downsample(data: data, maxPixel: 240) ?? UIImage(data: data)
            }
            guard !Task.isCancelled, let image else {
                if needsActivityArt { _ = Self.writeActivityArt(jpeg: nil) }
                return
            }
            let backdrop = Self.backdrop(from: image)
            let color = AppleMusicSource.averageColor(image)
            let jpeg = needsActivityArt ? Self.renderActivityJPEG(from: backdrop) : nil
            let fileName = needsActivityArt ? Self.writeActivityArt(jpeg: jpeg) : nil
            guard !Task.isCancelled else { return }
            let entry = CachedArtwork(artwork: image, backdrop: backdrop, albumColor: color, activityJPEG: jpeg)
            let cost = Int(image.size.width * image.size.height * image.scale * image.scale * 4)
                + (backdrop.map { Int($0.size.width * $0.size.height * 4) } ?? 0)
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.artworkCache.setObject(entry, forKey: cacheKeyString as NSString, cost: max(cost, 65_536))
                guard self.track?.identityKey == songKey else { return }
                self.artwork = entry.artwork
                self.artworkBackdrop = entry.backdrop
                self.albumColor = entry.albumColor
                self.artFile = fileName
                if needsActivityArt {
                    self.lastWrittenArtKey = fileName != nil ? cacheKeyString : nil
                }
                self.publishWidgetFeed()
                self.wakeLoop()
            }
        }
    }

    /// Decode a remote image directly at `maxPixel` via ImageIO so large 640px+ covers never allocate
    /// multi-megabyte full-size bitmaps just for a 52pt header and 160px blur.
    private nonisolated static func downsample(data: Data, maxPixel: Int) -> UIImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary) else {
            return nil
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        return UIImage(cgImage: cg)
    }

    // MARK: Sync + Live Activity

    private func updateSync(positionMs: Int, playback: PlaybackState) async {
        if hidingForDriving {
            if currentLineIndex != nil { currentLineIndex = nil }
            let state = activityState(playback, positionMs: positionMs, current: Self.hiddenLine, next: nil)
            await syncLiveActivity(songId: playback.track.identityKey, state: state)
            return
        }
        guard let lyrics, lyrics.isSynced, !positionUnknown else {
            // No synced lyrics yet (still fetching) or none exist, or YouTube Music's position is unknown. Keep the ONE activity alive and
            // just retitle it to this song — don't end it. Ending + re-requesting can't restart a
            // Live Activity from the background, which is what made song changes drop the widget.
            if currentLineIndex != nil { currentLineIndex = nil }
            var state = activityState(playback, positionMs: positionMs, current: "", next: nil)
            if positionUnknown, lyrics?.isSynced == true {
                state.currentLine = "Tap the line being sung in Car Lyrics"
                state.songStart = nil // no clock: it would run from a guess
                state.pausedPositionMs = nil
            }
            refreshLineDates()
            publishWidgetFeed()
            await syncLiveActivity(songId: playback.track.identityKey, state: state)
            return
        }
        let idx = engine.currentIndex(in: lyrics, positionMs: positionMs)
        if idx != currentLineIndex { currentLineIndex = idx }

        let current = idx.map { lyrics.lines[$0].text } ?? ""
        let next: String? = {
            if let idx, idx + 1 < lyrics.lines.count { return lyrics.lines[idx + 1].text }
            if idx == nil { return lyrics.lines.first?.text } // pre-song: show first line as upcoming
            return nil
        }()

        var state = activityState(playback, positionMs: positionMs, current: current, next: next)
        var encodedBytes: Int?
        refreshLineDates()
        if let start = state.songStart, lineTransition != .morph { // morph needs a push per line
            // Playing: hand iOS the upcoming lines with start times and let its clock switch them.
            // The state then changes once per window, not once per line (2026-11-14 drive: per-line
            // pushes reached the CarPlay widget only every 10–30s).
            state.currentLine = ""
            state.nextLine = nil
            let words = lineTransition.lineStyle == .karaoke && !wordsOff
            let slide = slides
            // The slide plays when iOS draws the push, so each line goes out `slideLead` early, timed
            // by the loop (`nextTickDelay`), not on the next 1s tick: it scrolled with the line half
            // sung (2026-11-27). Indexed from the same anchor the widget's clock runs from.
            if slide { learnSlideLead() }
            let ahead = Date().addingTimeInterval(slideLead)
            if slide, let parts = slideParts(lyrics, start: start, words: words) {
                // Each part of a long line is its own push and slides in like a line: the widget's timed
                // cut between parts didn't draw during a slide (both parts showed at once, 2026-11-27).
                let k = parts.lastIndex { $0.at <= ahead }
                state.lines = k.map { Array(parts[$0..<min($0 + 3, parts.count)]) } ?? [.init(text: "", at: start)] + parts.prefix(2)
            } else {
                let windowIdx = slide && !lineDates.isEmpty ? lineDates.lastIndex { $0 <= ahead } : idx
                let from = slide ? windowIdx ?? 0 : (windowIdx ?? 0) / 4 * 4
                let count = slide ? (windowIdx == nil ? 2 : 3) : 12
                let intro = slide ? windowIdx == nil : from == 0
                let wKey = LyricWindowKey(
                    lyricsRevision: lyricsRevision,
                    fromIndex: from,
                    count: count,
                    intro: intro,
                    songStart: start,
                    totalShiftMs: lyrics.offsetMs + engine.userOffsetMs,
                    words: words,
                    slide: slide
                )
                if let cached = lastWindowCache, cached.key == wKey {
                    state.lines = cached.lines
                } else {
                    let built = Self.lyricWindow(lyrics, index: windowIdx, songStart: start, userOffsetMs: engine.userOffsetMs,
                                                 words: words, slide: slide, encodedWords: preEncodedWords)
                    lastWindowCache = (wKey, built)
                    state.lines = built
                }
            }
            if slide { state.probe = probe(for: state.lines?.first?.at) }
            state.slide = slide ? true : nil
            state.lite = wordsOff ? true : nil
            // ActivityKit drops content over 4KB; skip JSON encoding entirely when state is unchanged from last tick.
            if state == lastUntrimmedActivityState, let cached = lastTrimmedActivityState {
                state = cached.state
                encodedBytes = cached.bytes
            } else {
                let untrimmed = state
                var bytes = (try? Self.jsonEncoder.encode(state).count) ?? 0
                while (state.lines?.count ?? 0) > 1, bytes > 3_500 {
                    state.lines?.removeLast()
                    bytes = (try? Self.jsonEncoder.encode(state).count) ?? 0
                }
                lastUntrimmedActivityState = untrimmed
                lastTrimmedActivityState = (state, bytes)
                encodedBytes = bytes
            }
        }
        publishWidgetFeed()
        guard allowsLiveActivity else {
            await liveActivity.endAll()
            refreshActivityDiagnostics()
            return
        }
        let ensured = await liveActivity.ensureActivity(songId: playback.track.identityKey, initial: state)
        if state.lines?.contains(where: { $0.w != nil }) == true { lastWordPush = Date() }
        noteSlideSent(state)
        let pushed = await liveActivity.update(state, encodedBytes: encodedBytes)
        if ensured || pushed { refreshActivityDiagnostics() }
    }

    private func syncLiveActivity(songId: String, state: LyricsActivityAttributes.ContentState) async {
        guard allowsLiveActivity else {
            await liveActivity.endAll()
            refreshActivityDiagnostics()
            return
        }
        let ensured = await liveActivity.ensureActivity(songId: songId, initial: state)
        let pushed = await liveActivity.update(state)
        if ensured || pushed { refreshActivityDiagnostics() }
    }

    /// Away from CarPlay the lock screen slides lines up, from a push per line. In the car iOS
    /// delays those pushes 10–30s (2026-11-14 drive), so CarPlay keeps the clocked window.
    /// Karaoke 2 slides in the car too: Akshat's choice to try, knowing CarPlay may show the pushes late.
    private var slides: Bool {
        lineTransition == .karaoke2 || (!isCarPlayConnected && (lineTransition == .instant || lineTransition == .karaoke))
    }

    /// How early a line's push goes out: this iPhone's delay from push to the widget drawing it (median of
    /// the last 9, from `RenderStamp`) plus the whole slide, so the line has risen into place as it starts and
    /// Karaoke's highlight (pinned: it turns white if it moves) lights the first word on time (Akshat,
    /// 2026-11-30: "perfect sync"). Learnt per phone and kept across launches (a new key: the old one held
    /// half a slide); 0.65 s until the first measurement.
    private var slideLead = UserDefaults.standard.object(forKey: "slide.lead2") as? Double ?? 0.65
    /// Each slide's first line time → when its push went out, until the widget reports drawing it.
    private var slideSent: [Double: Date] = [:]
    /// Test pushes due after the screen lit up (`probeOnGlance`), and the one on screen with its line.
    private var probesLeft = 0
    private var nextProbeAt = Date.distantFuture
    private var probeKey: Double?
    private var probeLine: Date?

    /// The screen lit up, so the lock screen is showing (it always comes first, even before Face ID
    /// unlocks): measure the draw delay now with three test pushes, instead of waiting for lines to
    /// come by (Akshat, 2026-11-27). Until 9 delays are known; lines keep the median fresh after that.
    private func probeOnGlance() {
        guard slides, drawDelays.count < 9 else { return }
        probesLeft = 3
        nextProbeAt = Date()
    }

    /// The probe for this push: a fresh one when due (0.35s after the last, so each is drawn on its
    /// own), kept until the slide's first line changes.
    private func probe(for line: Date?) -> Double? {
        if probesLeft > 0, nextProbeAt <= Date() {
            probesLeft -= 1
            nextProbeAt = Date().addingTimeInterval(0.35)
            probeKey = Date().timeIntervalSinceReferenceDate
            probeLine = line
        }
        if probeLine != line { probeKey = nil }
        return probeKey
    }
    private var drawDelays: [Double] = []
    /// Off while the display is dark: iOS draws late then, or not at all.
    static var screenLit = true

    /// The middle of the slide lands on the line's start (it ended there before, and looked early on lines
    /// sung right up to the next one, 2026-11-27).
    nonisolated static func slideLead(fromDrawDelays d: [Double]) -> Double {
        min(max(d.sorted()[d.count / 2] + LyricsActivityAttributes.slideSeconds, 0.2), 2)
    }

    private struct SlidePartsKey: Equatable {
        let lyricsRevision: UInt64
        let totalShiftMs: Int
        let songStart: Date
        let width: Double
        let size: CGFloat
        let words: Bool
        let rows: Int
    }

    /// The lock screen's lyric width, as the widget last reported it (`RenderStamp`).
    private var slideWidth = UserDefaults.standard.object(forKey: "slide.width") as? Double
    private var slidePartsCache: (key: SlidePartsKey, parts: [LyricsActivityAttributes.TimedLine])?

    /// The whole song cut to the lock screen's width exactly as the widget would (LyricFit), cached per
    /// song clock.
    private func slideParts(_ lyrics: TimedLyrics, start: Date, words: Bool) -> [LyricsActivityAttributes.TimedLine]? {
        // In the car (Karaoke 2) the lines are cut to CarPlay's width and size (the widget's LyricsSmallView);
        // the lock screen shows the same, shorter parts.
        // Widths as the widget reports them (RenderStamp), else guessed: on Akshat's phone the report never
        // arrived (2026-11-29: the App Group folder was empty), so long lines went out whole and the widget's
        // two layers cut them differently. ponytail: the guesses are calibration knobs, a report replaces them.
        let car = isCarPlayConnected ? RenderStamp.readCar() ?? 203 : nil // his car's 227 pt box minus padding
        let screen = UIScreen.main.bounds
        let width = car ?? slideWidth ?? Double(min(screen.width, screen.height)) - 52 // 350 of 402 pt (simulator report)
        let size: CGFloat = car == nil ? 20 : (carPlayProgress ? 18 : 20)
        let rows = lineTransition.lineStyle == .karaoke || car != nil ? 1 : 2
        let key = SlidePartsKey(
            lyricsRevision: lyricsRevision,
            totalShiftMs: lyrics.offsetMs + engine.userOffsetMs,
            songStart: start,
            width: width,
            size: size,
            words: words,
            rows: rows
        )
        if let cache = slidePartsCache, cache.key == key { return cache.parts }
        let all = Self.lyricWindow(lyrics, index: 0, songStart: start, userOffsetMs: engine.userOffsetMs, words: words,
                                   slide: true, count: lyrics.lines.count, encodedWords: preEncodedWords)
        let parts = LyricFit.split(all, width: width, font: LyricFit.font(size), rows: rows)
        slidePartsCache = (key, parts)
        return parts
    }

    private func learnSlideLead() {
        guard !slideSent.isEmpty || slideWidth == nil else { return }
        guard let stamp = RenderStamp.read() else { return }
        if stamp.width >= 100, stamp.width != slideWidth { // a phone's lock screen lyrics are ~300pt wide
            EventLog.log("lock screen lyric width \(Int(stamp.width))pt")
            slideWidth = stamp.width
            UserDefaults.standard.set(stamp.width, forKey: "slide.width")
        }
        guard let sent = slideSent.removeValue(forKey: stamp.key) else { return }
        let delay = stamp.drawn.timeIntervalSince(sent)
        guard Self.screenLit, delay > 0, delay < 3 else { return }
        drawDelays = Array((drawDelays + [delay]).suffix(9))
        let lead = Self.slideLead(fromDrawDelays: drawDelays)
        guard abs(lead - slideLead) >= 0.05 else { return }
        EventLog.log("slide lead \(Int(slideLead * 1000))→\(Int(lead * 1000))ms (drawn \(Int(delay * 1000))ms after its push, median of \(drawDelays.count))")
        slideLead = lead
        UserDefaults.standard.set(lead, forKey: "slide.lead2")
    }

    /// Remember when each new slide goes out (its first push only), for `learnSlideLead`.
    private func noteSlideSent(_ state: LyricsActivityAttributes.ContentState) {
        guard state.slide == true, let key = state.probe ?? state.lines?.first?.at.timeIntervalSinceReferenceDate,
              slideSent[key] == nil else { return }
        let now = Date()
        slideSent = slideSent.filter { now.timeIntervalSince($0.value) < 10 }
        slideSent[key] = now
    }

    /// Adaptive tick cadence: 1s while playing (or exact slide/probe timing on Lock Screen), 5s when
    /// paused, 10s when idle — woken immediately by Apple Music, Spotify, MediaRemote, or user actions.
    nonisolated static func tickDelay(
        isPlaying: Bool,
        hasTrack: Bool,
        missCount: Int,
        slides: Bool,
        nextSlideIn: TimeInterval?,
        nextProbeIn: TimeInterval?,
        updateTestActive: Bool,
        youTubeNeedsFastTick: Bool,
        retryIn: TimeInterval?
    ) -> TimeInterval {
        if updateTestActive { return 1 }
        var cap: TimeInterval
        if isPlaying || youTubeNeedsFastTick || (missCount > 0 && missCount < 3) {
            cap = 1
        } else if hasTrack {
            cap = 5
        } else {
            cap = 10
        }
        if let retryIn, retryIn > 0 { cap = min(cap, max(0.2, retryIn)) }
        if slides, isPlaying {
            var best = cap
            if let nextSlideIn { best = min(best, nextSlideIn) }
            if let nextProbeIn, nextProbeIn > -1 { best = min(best, nextProbeIn) }
            return min(cap, max(0.05, best))
        }
        return cap
    }

    /// The loop's pause: adaptive based on playback state, or until the lock screen's next line push is due.
    private var nextTickDelay: TimeInterval {
        let now = Date()
        let isPlaying = lastPlayback?.isPlaying == true
        let slideActive = slides && isPlaying && !lineDates.isEmpty
        var nextSlideIn: TimeInterval?
        if slideActive {
            let ahead = now.addingTimeInterval(slideLead)
            if let parts = slidePartsCache?.parts {
                nextSlideIn = parts.first(where: { $0.at > ahead })?.at.timeIntervalSince(ahead)
            } else {
                nextSlideIn = lineDates.first(where: { $0 > ahead })?.timeIntervalSince(ahead)
            }
        }
        let nextProbeIn = probesLeft > 0 ? nextProbeAt.timeIntervalSince(now) : nil
        let retryIn = lyricsRetryAt?.timeIntervalSince(now)
        return Self.tickDelay(
            isPlaying: isPlaying,
            hasTrack: track != nil,
            missCount: missCount,
            slides: slideActive,
            nextSlideIn: nextSlideIn,
            nextProbeIn: nextProbeIn,
            updateTestActive: updateTestUntil != nil,
            youTubeNeedsFastTick: youTube.needsFastTick,
            retryIn: retryIn
        )
    }

    /// Safety net for the heavy extras: if iOS ends the Live Activity within a minute of an update
    /// that carried word timings (likely the CPU limit, as on 2026-11-16), send none, and have the
    /// widget skip the halfway frames and glow (`lite`), for the rest of the drive. Cleared when
    /// CarPlay disconnects.
    private var lastWordPush: Date?
    private var wordsOff = false

    private func activityEndedBySystem() {
        refreshActivityDiagnostics()
        guard !wordsOff, let last = lastWordPush, Date().timeIntervalSince(last) < 60 else { return }
        wordsOff = true
        EventLog.log("word sweep OFF for this drive: the activity ended \(Int(Date().timeIntervalSince(last)))s after a word push")
    }

    // MARK: CarPlay lyrics widget

    private var widgetFeed: WidgetFeed?
    private var widgetReload: Task<Void, Never>?

    /// Hands the lyrics widget the song (see WidgetFeed). iOS budgets widget reloads, so this
    /// reloads only when the feed changes, 2s after the last change: a song change, its lyrics
    /// landing and the anchor settling ~1s in then cost one reload, not three.
    private func publishWidgetFeed() {
        let playing = lastPlayback?.isPlaying == true
        let key = WidgetFeedKey(
            trackKey: track?.identityKey,
            title: track?.title,
            artist: track?.artist,
            background: activityBackground,
            isPlaying: playing,
            hidingForDriving: hidingForDriving,
            isSynced: lyrics?.isSynced == true,
            songStart: playing && !lineDates.isEmpty ? songStartAnchor : nil,
            lyricsRevision: lyricsRevision,
            totalShiftMs: (lyrics?.offsetMs ?? 0) + engine.userOffsetMs,
            pausedLineIndex: (!playing || lineDates.isEmpty) ? currentLineIndex : nil
        )
        guard key != lastWidgetFeedKey else { return }
        lastWidgetFeedKey = key
        let feed = makeWidgetFeed()
        guard feed != widgetFeed else { return }
        widgetFeed = feed
        guard feed.save() else { return }
        widgetReload?.cancel()
        widgetReload = Task {
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            WidgetCenter.shared.reloadTimelines(ofKind: WidgetFeed.kind)
            EventLog.log("widget reload \"\(feed.title)\" lines=\(feed.lines.count) playing=\(feed.isPlaying)")
        }
    }

    private func makeWidgetFeed() -> WidgetFeed {
        guard let track else { return .idle }
        var feed = WidgetFeed(title: track.title, artist: track.artist, background: activityBackground,
                              isPlaying: lastPlayback?.isPlaying == true)
        if hidingForDriving { feed.currentLine = Self.hiddenLine; return feed }
        if let lyrics, lyrics.isSynced {
            if let start = songStartAnchor, !lineDates.isEmpty {
                feed.lines = [.init(text: "", at: start)] + zip(lyrics.lines, lineDates).map { .init(text: $0.text, at: $1) }
            } else { // paused
                feed.currentLine = currentLineIndex.map { lyrics.lines[$0].text } ?? ""
                feed.nextLines = lyrics.lines.dropFirst((currentLineIndex ?? -1) + 1).prefix(2).map(\.text)
            }
        }
        return feed
    }

    /// The lines the widget switches on its own: from the start of the current block of 4, 12 long,
    /// so the window moves every 4 lines and a push that lands up to ~8 lines late is still right.
    /// Kept small because every line is a stack of timer masks drawn in every presentation: on the
    /// 2026-11-16 drive a 47-line window (24 + split parts) took the widget extension to 90% CPU for
    /// 18s (cpu_resource report) and iOS dismissed the activity 20s after it started.
    /// Line i shows at songStart + its time, shifted earlier by the LRC + user offsets (see SyncEngine).
    /// A leading "" (♪) covers the intro before the first line. Long lines go whole: the widget cuts
    /// them to fit its own width (LyricFit), so they never shrink.
    /// `words`: Karaoke's word timings ride along (`TimedLine.w`) for lines that have them.
    /// `slide`: the phone's per-line window instead: the current line and the two after it.
    nonisolated static func lyricWindow(_ lyrics: TimedLyrics, index: Int?, songStart: Date, userOffsetMs: Int,
                                        words: Bool = false, slide: Bool = false, count: Int? = nil,
                                        encodedWords: [String?]? = nil)
        -> [LyricsActivityAttributes.TimedLine] {
        let lines = lyrics.lines
        let from = slide ? index ?? 0 : (index ?? 0) / 4 * 4
        let count = count ?? (slide ? (index == nil ? 2 : 3) : 12)
        let shiftMs = Double(userOffsetMs + lyrics.offsetMs)
        let at = { (ms: Int) in songStart.addingTimeInterval((Double(ms) - shiftMs) / 1000) }
        let intro = slide ? index == nil : from == 0
        var window: [LyricsActivityAttributes.TimedLine] = []
        window.reserveCapacity(count + (intro ? 1 : 0))
        if intro { window.append(.init(text: "", at: songStart)) }
        for i in from..<min(from + count, lines.count) {
            if words, let w = lines[i].words, !w.isEmpty {
                let base = lines[i].timeMs
                let payload: String
                if let cached = encodedWords, i < cached.count, let pre = cached[i] {
                    payload = pre
                } else {
                    let timed = w.indices.map { k in
                        let end = w[k].endMs ?? (k + 1 < w.count ? w[k + 1].timeMs : lines[i].endMs ?? w[k].timeMs + 300)
                        return WordSweep.Word(chars: w[k].text.count, start: Double(w[k].timeMs - base) / 1000,
                                              end: Double(end - base) / 1000)
                    }
                    payload = WordSweep.encode(timed)
                }
                let text = lines[i].text.isEmpty ? w.map(\.text).joined(separator: " ") : lines[i].text
                window.append(.init(text: text, at: at(base), w: payload))
            } else {
                window.append(.init(text: lines[i].text, at: at(lines[i].timeMs)))
            }
        }
        return window
    }

    /// The pushed state, including the song clock. `songStart` is held steady across ticks so
    /// the widget's live timer never turns into a push per second (see `steadySongStart`).
    private func activityState(_ playback: PlaybackState, positionMs: Int, current: String, next: String?)
        -> LyricsActivityAttributes.ContentState {
        let duration = playback.track.durationMs
        var start: Date?
        // No clock while YouTube Music's position is unknown: it would move every tick (5,122 times
        // on the 2026-11-26 drive) and run from a guess.
        if playback.isPlaying, let duration, !positionUnknown {
            // Past the end the position stays at the duration, so the clock it implies moves every tick:
            // that pushed once a second for 36 min (2026-11-27) until iOS ended the activity. Hold it.
            let candidate = Date().addingTimeInterval(-Double(positionMs) / 1000)
            let pinned = positionMs >= duration && !playback.track.isDifferentSong(from: anchorTrack)
            let steady = pinned ? songStartAnchor ?? candidate
                : Self.steadySongStart(previous: songStartAnchor, candidate: candidate)
            if let old = songStartAnchor, steady != old, !playback.track.isDifferentSong(from: anchorTrack) {
                EventLog.log("anchor moved \(Int(steady.timeIntervalSince(old) * 1000))ms")
            }
            start = steady
            songStartAnchor = steady
            anchorTrack = playback.track
        }
        return LyricsActivityAttributes.ContentState(
            title: playback.track.title,
            artist: playback.track.artist,
            currentLine: current,
            nextLine: next,
            isPlaying: playback.isPlaying,
            durationMs: duration,
            songStart: start,
            pausedPositionMs: !playback.isPlaying && duration != nil ? positionMs / 1000 * 1000 : nil,
            background: activityBackground,
            transition: lineTransition,
            showsProgress: carPlayProgress,
            art: activityArt
        )
    }

    /// The widget background for the current setting. Album art falls back to the solid colour for
    /// sources without artwork here (Spotify).
    private var activityBackground: LyricsActivityAttributes.RGB? {
        switch lyricsBackground {
        case .solid: solidColor
        case .albumArt:
            // Under the blurred art (darkened like it, so the text colour suits it), or on its own.
            if activityArt != nil, let c = albumColor { .init(r: c.r * Self.artDim, g: c.g * Self.artDim, b: c.b * Self.artDim) }
            else { albumColor ?? solidColor }
        case .glass: nil
        }
    }

    /// The Album background's blurred art for the Live Activity (a file in the App Group), nil when
    /// another background is picked or there's no artwork.
    private var activityArt: String? { lyricsBackground == .albumArt ? artFile : nil }
    private var artFile: String?
    nonisolated static let artDim = 0.7

    /// Renders the 96px darkened JPEG for the Live Activity off `@MainActor`.
    nonisolated static func renderActivityJPEG(from backdrop: UIImage?) -> Data? {
        guard let backdrop else { return nil }
        let size = CGSize(width: 96, height: 96)
        let image = UIGraphicsImageRenderer(size: size).image { ctx in
            backdrop.draw(in: CGRect(origin: .zero, size: size))
            UIColor.black.withAlphaComponent(1 - Self.artDim).setFill()
            ctx.fill(CGRect(origin: .zero, size: size))
        }
        return image.jpegData(compressionQuality: 0.7)
    }

    /// Writes the darkened JPEG into the App Group container (deleting older `art-*` files) off `@MainActor`.
    nonisolated static func writeActivityArt(jpeg: Data?) -> String? {
        guard let dir = AppGroup.url else { return nil }
        let fm = FileManager.default
        for old in (try? fm.contentsOfDirectory(atPath: dir.path)) ?? [] where old.hasPrefix("art-") {
            try? fm.removeItem(at: dir.appendingPathComponent(old))
        }
        guard let jpeg else { return nil }
        let name = "art-\(UUID().uuidString.prefix(8)).jpg"
        guard (try? jpeg.write(to: dir.appendingPathComponent(name))) != nil else { return nil }
        return name
    }

    /// Keep the previous song-start anchor unless the new estimate moved by more than 0.25s. Each
    /// tick's estimate jitters by a few ms; without a threshold every tick would re-push the Live
    /// Activity. It was 1.5s, but the clocked lyric window schedules every line from this anchor,
    /// so a stale first reading (Apple Music still buffering at song start) stuck for the whole song
    /// as a per-song delay of up to 1.5s. `anchor moved` lines in events.log show how often it corrects.
    /// Median of the last 5 song-start estimates; a new one more than 2.5s off the median is a seek and
    /// starts over.
    nonisolated static func smoothedStart(_ history: inout [Date], adding start: Date) -> Date {
        func median(_ d: [Date]) -> Date { d.sorted()[d.count / 2] }
        if !history.isEmpty, abs(start.timeIntervalSince(median(history))) > 2.5 { history = [] }
        history = Array((history + [start]).suffix(5))
        return median(history)
    }

    nonisolated static func steadySongStart(previous: Date?, candidate: Date) -> Date {
        if let previous, abs(previous.timeIntervalSince(candidate)) < 0.25 { return previous }
        return candidate
    }

    private func clear() {
        artworkTask?.cancel()
        artworkTask = nil
        pendingArtworkTrack = nil
        lastWrittenArtKey = nil
        preEncodedWords = nil
        lastWindowCache = nil
        lastPlayback = nil
        spotifyAnchor = nil
        spotifyStarts = []
        spotifyStartsTrack = nil
        lastSpotifyPlaying = false
        track = nil
        artwork = nil
        artworkBackdrop = nil
        albumColor = nil
        artFile = nil
        lyrics = nil
        lyricsRevision &+= 1
        lastLineDatesKey = nil
        lastWidgetFeedKey = nil
        lastUntrimmedActivityState = nil
        lastTrimmedActivityState = nil
        currentLineIndex = nil
        lineDates = []
        status = "Nothing playing"
        publishWidgetFeed()
        if allowsLiveActivity {
            let idle = idleState
            Task { await liveActivity.update(idle); refreshActivityDiagnostics() }
        } else {
            Task { await liveActivity.endAll(); refreshActivityDiagnostics() }
        }
    }

    nonisolated static let hiddenLine = "Lyrics hidden while driving"

    private var idleState: LyricsActivityAttributes.ContentState {
        LyricsActivityAttributes.ContentState(
            title: "Nothing playing",
            artist: "Car Lyrics",
            currentLine: "",
            nextLine: nil,
            isPlaying: false,
            background: activityBackground,
            transition: lineTransition,
            showsProgress: carPlayProgress,
            art: activityArt
        )
    }

    /// Every 30s while the loop runs. A missing heartbeat in the log = the app wasn't ticking.
    private func heartbeatIfDue(_ now: Date) {
        guard now.timeIntervalSince(lastHeartbeat) >= Self.heartbeatInterval else { return }
        lastHeartbeat = now
        let ticks = ticksSinceHeartbeat
        ticksSinceHeartbeat = 0
        let line = currentLineIndex.map { "\($0 + 1)/\(lyrics?.lines.count ?? 0)" } ?? "-"
        let loc = lastLocationUpdate.map { "\(Int(now.timeIntervalSince($0)))s" } ?? "never"
        // Audio output delay iOS reports for the current route (CarPlay / Bluetooth / speaker).
        // Logged, not applied yet: unproven that it matches Apple Music's audible lag.
        let session = AVAudioSession.sharedInstance()
        let out = "\(session.currentRoute.outputs.first?.portType.rawValue ?? "-") lat=\(Int(session.outputLatency * 1000))ms"
        // Freeze triage (2026-11-16 drive: stuck 15 min on a song Apple Music reported as paused while
        // "other audio" played): what Apple Music claims vs whether anything is audible at all.
        let am = appleMusic.sampleNow().map { "\($0.isPlaying ? "playing" : "paused")@\($0.positionMs / 1000)s" } ?? "none"
        EventLog.log("hb \(Self.appState) mem=\(os_proc_available_memory() / 1_048_576)MBfree thermal=\(ProcessInfo.processInfo.thermalState.rawValue) lowpower=\(ProcessInfo.processInfo.isLowPowerModeEnabled) mode=\(sourceMode.rawValue) song=\"\(track?.title ?? "-")\" line=\(line) act=[\(liveActivity.healthSummary)] pushes=\(liveActivity.updateAttempts) loc=\(loc) auth=\(keepAlive.authorizationLabel) carplay=\(isCarPlayConnected) out=\(out) sync=\(userOffsetMs)ms am=\(am) other=\(session.isOtherAudioPlaying) ticks=\(ticks)")
    }

    private func recordTickGap(_ gap: TimeInterval, at timestamp: Date) {
        EventLog.log("tick gap \(String(format: "%.1f", gap))s (loop was suspended or blocked)")
        tickGapEvents.append(TickGapEvent(timestamp: timestamp, gap: gap))
        tickGapEvents = Array(tickGapEvents.suffix(Self.maxStoredTickGaps))
        if let data = try? Self.jsonEncoder.encode(tickGapEvents) {
            UserDefaults.standard.set(data, forKey: Self.tickGapsKey)
        }
    }

    /// Assign only on change: every @Published write redraws every view observing the coordinator.
    private func refreshActivityDiagnostics() {
        if activityUpdateAttempts != liveActivity.updateAttempts { activityUpdateAttempts = liveActivity.updateAttempts }
        if lastActivityUpdateAttempt != liveActivity.lastUpdateAttempt { lastActivityUpdateAttempt = liveActivity.lastUpdateAttempt }
        if activityHealth != liveActivity.healthSummary { activityHealth = liveActivity.healthSummary }
    }

    private func refreshLineDates() {
        let key = LineDatesKey(
            songStart: songStartAnchor,
            lyricsRevision: lyricsRevision,
            totalShiftMs: engine.userOffsetMs + (lyrics?.offsetMs ?? 0),
            isPlaying: lastPlayback?.isPlaying == true,
            positionUnknown: positionUnknown
        )
        guard key != lastLineDatesKey else { return }
        lastLineDatesKey = key
        var dates: [Date] = []
        if let start = songStartAnchor, let lyrics, lyrics.isSynced, lastPlayback?.isPlaying == true, !positionUnknown {
            let shiftMs = Double(engine.userOffsetMs + lyrics.offsetMs)
            dates = lyrics.lines.map { start.addingTimeInterval((Double($0.timeMs) - shiftMs) / 1000) }
        }
        if dates != lineDates { lineDates = dates }
    }

    /// Small, heavily blurred copy of the artwork, made once per song using the shared `CIContext`:
    /// drawing it is free, unlike a live full-screen SwiftUI blur.
    nonisolated static func backdrop(from image: UIImage?) -> UIImage? {
        guard let image, let input = CIImage(image: image) else { return nil }
        let small = input.transformed(by: CGAffineTransform(scaleX: 160 / input.extent.width, y: 160 / input.extent.height))
        let blurred = small.clampedToExtent().applyingGaussianBlur(sigma: 18).cropped(to: small.extent)
            .applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: 1.35])
        guard let cg = AppleMusicSource.sharedCIContext.createCGImage(blurred, from: small.extent) else { return nil }
        return UIImage(cgImage: cg)
    }
}
