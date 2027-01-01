import Foundation
import CoreLocation

/// Keeps the app running in the background so the coordinator's 1s loop keeps pushing Live
/// Activity updates (advancing lyric lines) while the phone is locked or on CarPlay.
///
/// Uses continuous Core Location updates — the one background grant that (a) runs *indefinitely*
/// (unlike silent audio, which iOS treats as inactive and suspends after ~10s) and (b) is
/// independent of the audio session, so it survives CarPlay connect/disconnect (which killed the
/// audio-based keep-alive). We don't use the location itself; lowest accuracy is enough to hold
/// the background assertion while sparing the battery. Paired with `UIBackgroundModes: [location]`
/// and the `NSLocation…AlwaysAndWhenInUse` usage strings.
///
/// `CLBackgroundActivitySession` keeps When-In-Use authorization effective after backgrounding.
@MainActor
final class BackgroundKeepAlive: NSObject, CLLocationManagerDelegate {
    enum Status: Equatable {
        case starting
        case active
        case permissionRequired
        case failed(String)
    }

    private let manager = CLLocationManager()
    private var backgroundSession: CLBackgroundActivitySession?
    private(set) var isRunning = false
    private(set) var lastLocationUpdate: Date?
    private(set) var lastError: String?
    /// Driving, from GPS speed (Hide Lyrics While Driving). Only measured while `wantsSpeed`.
    private(set) var isDriving = false
    /// GPS while on (speed needs it, and a little more battery); the 3 km keep-alive otherwise.
    var wantsSpeed = false {
        didSet {
            manager.desiredAccuracy = wantsSpeed ? kCLLocationAccuracyNearestTenMeters : kCLLocationAccuracyThreeKilometers
            if !wantsSpeed { isDriving = false }
        }
    }

    /// On above 15 km/h, off below 5 km/h (back at a red light); between keeps the last answer so
    /// slow traffic doesn't flicker. No speed (-1: no GPS fix, or approximate location) keeps it too.
    /// ponytail: speed thresholds only; add a hold time if stop-and-go still flickers on a drive.
    nonisolated static let drivingOnSpeed: CLLocationSpeed = 15 / 3.6
    nonisolated static let drivingOffSpeed: CLLocationSpeed = 5 / 3.6
    nonisolated static func driving(was: Bool, speed: CLLocationSpeed) -> Bool {
        guard speed >= 0 else { return was }
        if speed > drivingOnSpeed { return true }
        if speed < drivingOffSpeed { return false }
        return was
    }

    var authorizationStatus: CLAuthorizationStatus { manager.authorizationStatus }
    /// For the log: "Always" may be what lets a Shortcuts-launched (background) app restart this.
    var authorizationLabel: String {
        switch manager.authorizationStatus {
        case .authorizedAlways: "always"
        case .authorizedWhenInUse: "whenInUse"
        case .denied: "denied"
        case .restricted: "restricted"
        case .notDetermined: "notDetermined"
        @unknown default: "?"
        }
    }
    var status: Status {
        Self.currentStatus(
            authorization: authorizationStatus,
            hasBackgroundSession: backgroundSession != nil,
            lastLocationUpdate: lastLocationUpdate,
            lastError: lastError,
            now: Date()
        )
    }

    nonisolated static func currentStatus(
        authorization: CLAuthorizationStatus,
        hasBackgroundSession: Bool,
        lastLocationUpdate: Date?,
        lastError: String?,
        now: Date
    ) -> Status {
        if let lastError { return .failed(lastError) }
        switch authorization {
        case .denied, .restricted: return .permissionRequired
        case .notDetermined: return .starting
        default:
            return isEffective(
                authorization: authorization,
                hasBackgroundSession: hasBackgroundSession,
                lastLocationUpdate: lastLocationUpdate,
                now: now
            ) ? .active : .starting
        }
    }

    nonisolated static func isEffective(
        authorization: CLAuthorizationStatus,
        hasBackgroundSession: Bool,
        lastLocationUpdate: Date?,
        now: Date
    ) -> Bool {
        guard let lastLocationUpdate, now.timeIntervalSince(lastLocationUpdate) <= 60 else { return false }
        switch authorization {
        case .authorizedAlways: return true
        case .authorizedWhenInUse: return hasBackgroundSession
        default: return false
        }
    }

    override init() {
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyThreeKilometers
        manager.distanceFilter = kCLDistanceFilterNone
        manager.activityType = .automotiveNavigation
        manager.pausesLocationUpdatesAutomatically = false
    }

    func start() {
        guard !isRunning else { return }
        isRunning = true
        if manager.authorizationStatus == .notDetermined {
            manager.requestWhenInUseAuthorization()
            return
        }
        startLocationUpdatesIfAuthorized()
    }

    /// Stop Car Lyrics: drop the background grant so iOS removes the Dynamic Island location pill
    /// and can suspend the app.
    func stop() {
        isRunning = false
        manager.allowsBackgroundLocationUpdates = false
        manager.stopUpdatingLocation()
        backgroundSession?.invalidate()
        backgroundSession = nil
        lastLocationUpdate = nil
    }

    /// A background-created session can only rejoin an existing grant. Recreate it whenever the
    /// app becomes active so Settings permission changes and system relaunches get a foreground grant.
    func appBecameActive() {
        guard isRunning else { return }
        backgroundSession?.invalidate()
        backgroundSession = nil
        startLocationUpdatesIfAuthorized()
    }

    private func startLocationUpdatesIfAuthorized() {
        guard isRunning else { return }
        let auth = manager.authorizationStatus
        guard auth == .authorizedWhenInUse || auth == .authorizedAlways else { return }
        if auth == .authorizedWhenInUse {
            if backgroundSession == nil {
                backgroundSession = CLBackgroundActivitySession()
            }
        } else {
            // Always authorization already sustains background updates without CLBackgroundActivitySession
            // (which forces the blue Dynamic Island pill and can orphan it across app updates).
            backgroundSession?.invalidate()
            backgroundSession = nil
            manager.showsBackgroundLocationIndicator = false
        }
        manager.allowsBackgroundLocationUpdates = true
        manager.startUpdatingLocation()
    }

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        Task { @MainActor [weak self] in
            self?.startLocationUpdatesIfAuthorized()
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        let speed = locations.last?.speed ?? -1
        Task { @MainActor [weak self] in
            guard let self else { return }
            lastLocationUpdate = Date()
            lastError = nil
            if wantsSpeed { isDriving = Self.driving(was: isDriving, speed: speed) }
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        let message = error.localizedDescription
        Task { @MainActor [weak self] in
            self?.lastError = message
        }
    }
}
