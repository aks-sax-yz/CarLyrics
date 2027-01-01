import Foundation

/// What the CarPlay lyrics widget shows, handed over through the App Group container: the whole
/// song's lines with wall-clock start times while playing, so one timeline covers the song and the
/// app reloads the widget only when this changes (song change, pause, seek, sync nudge), not per line.
struct WidgetFeed: Codable, Equatable {
    typealias Line = LyricsActivityAttributes.TimedLine
    static let kind = "CarLyricsWidget"

    var title: String
    var artist: String
    /// Playing synced lyrics: every line ("" first for the intro). Empty otherwise.
    var lines: [Line] = []
    /// Paused / unsynced: the line to show, and what comes after.
    var currentLine = ""
    var nextLines: [String] = []
    var background: LyricsActivityAttributes.RGB?
    var isPlaying = false

    static let idle = WidgetFeed(title: "", artist: "")

    /// One timeline entry: what the widget shows from `date`.
    struct Moment: Equatable {
        let date: Date
        let current: String
        let next: [String]
    }

    static let bigSize: CGFloat = 18, smallSize: CGFloat = 14 // Akshat: smaller than the first 22/16

    /// The widget timeline: one entry per line, from the one playing at `now`. Lines too long for
    /// two rows at `bigSize` in `width` are cut into parts with their own entries (LyricFit), so the
    /// type never shrinks. WidgetKit switches entries on its own schedule: no push per line (iOS
    /// throttles those on CarPlay) and no timer-mask trick (which can stop animating), and the app
    /// reloads the widget once per song.
    func timeline(now: Date, width: CGFloat) -> [Moment] {
        guard !lines.isEmpty else { return [Moment(date: now, current: currentLine, next: Array(nextLines.prefix(2)))] }
        let parts = LyricFit.split(lines, width: width, font: LyricFit.font(Self.bigSize), rows: 2)
        let first = parts.lastIndex { $0.at <= now } ?? 0
        return (first..<parts.count).map { i in
            Moment(date: i == first ? now : parts[i].at, current: parts[i].text,
                   next: parts[(i + 1)...].prefix(2).map(\.text))
        }
    }

    static func load() -> WidgetFeed? {
        guard let url = AppGroup.feedURL, let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(WidgetFeed.self, from: data)
    }

    /// False when there's no App Group (see `AppGroup`): the widget then says to open the app.
    @discardableResult func save() -> Bool {
        guard let url = AppGroup.feedURL, let data = try? JSONEncoder().encode(self) else { return false }
        return (try? data.write(to: url, options: .atomic)) != nil
    }
}

/// The shared container the app and widget both see. Its ID differs per install: Xcode uses
/// `group.com.akshatsaxena01.carlyrics`; SideStore (like AltStore) re-registers it with the team ID
/// on the end, `group.<…>.carlyrics.<TEAMID>`, matching the bundle ID it gives the app, and lists
/// it under `ALTAppGroups` in Info.plist. So try those, keeping only the ones the widget's profile grants:
/// iOS 27 hands out a private container even for an ID it doesn't grant, and a test build (SideStore's
/// bundle ID, Xcode's group) had the app and the widget each in a folder of its own (2026-11-28).
enum AppGroup {
    static let url: URL? = id.flatMap { FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: $0) }

    /// The group picked (see above).
    static let id: String? = {
        var bundleID = Bundle.main.bundleIdentifier ?? ""
        if Bundle.main.bundlePath.hasSuffix(".appex") { // the widget: <app id>.widget → <app id>
            bundleID = bundleID.split(separator: ".").dropLast().joined(separator: ".")
        }
        let candidates = (Bundle.main.object(forInfoDictionaryKey: "ALTAppGroups") as? [String] ?? [])
            + ["group." + bundleID, "group.com.akshatsaxena01.carlyrics"]
        // Only groups the widget may use, so the app and the widget land in the same one (the app's own
        // profile can allow more: a test build's allows SideStore's group too, the widget's only Xcode's).
        let widget = widgetGroups
        let granted = candidates.filter { widget?.contains($0) ?? true }
        return (granted.isEmpty ? candidates : granted)
            .first { FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: $0) != nil }
    }()

    /// The App Groups in the widget's provisioning profile (read by the app from inside its bundle, and
    /// by the widget from its own). Nil without one, as in the simulator.
    private static var widgetGroups: [String]? {
        let widget = Bundle.main.bundlePath.hasSuffix(".appex") ? Bundle.main.bundleURL
            : Bundle.main.builtInPlugInsURL?.appendingPathComponent("LyricsWidgetExtension.appex")
        guard let url = widget?.appendingPathComponent("embedded.mobileprovision"),
              let data = try? Data(contentsOf: url),
              let a = data.range(of: Data("<?xml".utf8)), let b = data.range(of: Data("</plist>".utf8)),
              let plist = try? PropertyListSerialization.propertyList(from: data[a.lowerBound..<b.upperBound], format: nil)
                as? [String: Any],
              let entitlements = plist["Entitlements"] as? [String: Any] else { return nil }
        return entitlements["com.apple.security.application-groups"] as? [String]
    }

    static let feedURL: URL? = url?.appendingPathComponent("widget-feed.json")

    /// For events.log: the folder picked, each candidate's folder, the widget's groups and what's in the folder.
    static var describe: String {
        let fm = FileManager.default
        let ids = ["group.com.akshatsaxena01.carlyrics", "group." + (Bundle.main.bundleIdentifier ?? "")]
        let each = ids.map { "\($0.suffix(12))→\(fm.containerURL(forSecurityApplicationGroupIdentifier: $0)?.lastPathComponent ?? "nil")" }
        let files = url.flatMap { try? fm.contentsOfDirectory(atPath: $0.path) } ?? []
        return "picked=\(id ?? "nil") \(url?.lastPathComponent ?? "nil") \(each.joined(separator: " ")) widgetGroups=\(widgetGroups ?? ["nil"]) files=\(files.sorted()) stamp=\(RenderStamp.read().map { "\(Int($0.width))pt" } ?? "none") car=\(RenderStamp.readCar().map { "\(Int($0))pt" } ?? "none")"
    }
}

/// When the lock screen first drew each line's slide (`LyricsActivityView`), so the app can learn this
/// iPhone's delay from push to screen and push each line that much early (`NowPlayingCoordinator.slideLead`).
/// iPhones differ, so a fixed head start would be early on one and late on another (Akshat, 2026-11-27).
enum RenderStamp {
    /// In the group's shared settings, not a file: on Akshat's phone the widget's file writes to the shared folder
    /// never landed (2026-11-30: the app saw its own files there, none of the widget's), though reads worked.
    /// `UserDefaults` is documented thread-safe by Apple.
    private nonisolated(unsafe) static let shared: UserDefaults? = AppGroup.id.flatMap { UserDefaults(suiteName: $0) }

    /// Widget side. `key` names the push: its probe, else the slide's first line time. `width`: the
    /// lyrics' width, so the app can cut long lines exactly as LyricFit does here and push each part.
    /// iOS lays the view out more than once, first at a throwaway size (19pt seen in the simulator), so a
    /// push's later, wider layout updates the width but keeps the first draw's time.
    static func note(key: Double, width: CGFloat) {
        let old = read()
        guard old?.key != key || Double(width) > old?.width ?? 0 else { return }
        let drawn = old?.key == key ? old!.drawn : Date()
        shared?.set("\(key) \(drawn.timeIntervalSinceReferenceDate) \(Double(width))", forKey: "render-stamp")
    }

    /// CarPlay's lyric width (Karaoke 2 slides there too, so the app cuts lines to the car's width). Written only
    /// when it changes, skipping the throwaway layouts.
    static func noteCar(width: CGFloat) {
        guard width >= 100, Double(width) != readCar() else { return }
        shared?.set(Double(width), forKey: "carplay-width")
    }

    static func readCar() -> Double? { shared?.object(forKey: "carplay-width") as? Double }

    static func read() -> (key: Double, drawn: Date, width: Double)? {
        guard let text = shared?.string(forKey: "render-stamp") else { return nil }
        let p = text.split(separator: " ").compactMap { Double($0) }
        return p.count == 3 ? (p[0], Date(timeIntervalSinceReferenceDate: p[1]), p[2]) : nil
    }
}
