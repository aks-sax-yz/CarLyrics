import Foundation
import MediaPlayer
import CoreImage
import UIKit
import CarLyricsCore

/// Reads now-playing from the system Music app (Apple Music / local library) via
/// MediaPlayer. This only ever sees the Music app — never Spotify — which is an Apple
/// platform limitation, not a bug. Requires `NSAppleMusicUsageDescription`.
/// The coordinator polls `sampleNow()` every tick; change notifications only timestamp `changedAt`.
@MainActor
final class AppleMusicSource {
    /// Shared Core Image context (`CIContext` is thread-safe; `.cacheIntermediates: false` keeps RAM low).
    nonisolated static let sharedCIContext = CIContext(options: [.cacheIntermediates: false])
    private nonisolated static let sRGBColorSpace = CGColorSpace(name: CGColorSpace.sRGB)

    private let player = MPMusicPlayerController.systemMusicPlayer
    private var started = false

    /// Called immediately when Music reports a track or play-state change so the coordinator
    /// wakes up without waiting for its adaptive idle/paused sleep to finish.
    var onPlaybackChanged: (() -> Void)?

    func start() {
        MPMediaLibrary.requestAuthorization { _ in }
        guard !started else { return }
        started = true
        // ponytail: kept from the observer version — not proven necessary for fresh reads in the
        // background, and dropping it mid-investigation of the widget freeze would add a variable.
        player.beginGeneratingPlaybackNotifications()
        for name in [Notification.Name.MPMusicPlayerControllerPlaybackStateDidChange, .MPMusicPlayerControllerNowPlayingItemDidChange] {
            _ = NotificationCenter.default.addObserver(forName: name, object: player, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.changedAt = Date()
                    self?.onPlaybackChanged?()
                }
            }
        }
    }

    /// When the Music app last changed song or play state: a MediaRemote "playing changed" signal
    /// near this is Apple Music's own, not another app's (see `NowPlayingCoordinator.youTubeMayLead`).
    private(set) var changedAt = Date.distantPast

    /// Average colour of the now-playing artwork (nil without art), for the album-art background.
    /// ponytail: a plain average can come out muddy; a dominant colour (CIKMeans) is the upgrade.
    func artworkColor() -> LyricsActivityAttributes.RGB? {
        player.nowPlayingItem?.artwork?.image(at: CGSize(width: 40, height: 40)).flatMap(Self.averageColor)
    }

    /// Average colour of an image (Apple Music's art here, Spotify's downloaded art in the coordinator).
    nonisolated static func averageColor(_ image: UIImage) -> LyricsActivityAttributes.RGB? {
        guard let input = CIImage(image: image) else { return nil }
        let average = input.applyingFilter("CIAreaAverage", parameters: [kCIInputExtentKey: CIVector(cgRect: input.extent)])
        var pixel = [UInt8](repeating: 0, count: 4)
        sharedCIContext.render(average, toBitmap: &pixel, rowBytes: 4, bounds: CGRect(x: 0, y: 0, width: 1, height: 1),
                               format: .RGBA8, colorSpace: sRGBColorSpace)
        return .init(r: Double(pixel[0]) / 255, g: Double(pixel[1]) / 255, b: Double(pixel[2]) / 255)
    }

    /// Now-playing artwork for the lyrics screen's background (160px blur) and 52pt header (156px @3x).
    func artworkImage() -> UIImage? {
        player.nowPlayingItem?.artwork?.image(at: CGSize(width: 240, height: 240))
    }

    /// Jump playback (tapping a lyric line, as in Apple Music's own lyrics view).
    func seek(toMs ms: Int) {
        player.currentPlaybackTime = Double(max(0, ms)) / 1000
    }

    /// Read the current track + position on demand (position isn't pushed via notifications).
    func sampleNow() -> PlaybackState? {
        guard let item = player.nowPlayingItem else { return nil }
        // MediaPlayer returns NaN/non-finite times when nothing is loaded; `Int(NaN)` traps.
        let duration = item.playbackDuration
        let position = player.currentPlaybackTime
        let track = NowPlayingTrack(
            title: item.title ?? "Unknown",
            artist: item.artist ?? "Unknown",
            album: item.albumTitle,
            durationMs: duration.isFinite ? Int(duration * 1000) : nil,
            source: .appleMusic,
            catalogID: item.playbackStoreID.isEmpty ? nil : item.playbackStoreID // empty for local files
        )
        return PlaybackState(
            track: track,
            positionMs: position.isFinite ? Int(position * 1000) : 0,
            isPlaying: player.playbackState == .playing,
            sampledAt: Date()
        )
    }
}
