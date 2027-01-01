import Foundation
import notify

/// Shared access to iOS's MediaRemote playback signals and seek command.
/// - Darwin notifications (`nowPlayingApplicationIsPlayingDidChange`, `lockScreenControlsDidChange`)
///   fire to the millisecond whenever any app plays, pauses, skips or changes tracks.
/// - `MRMediaRemoteSendCommand` (command 24 = SeekToPlaybackPosition) jumps the active player on-device.
@MainActor
enum MediaRemoteBridge {
    private static let handle = dlopen("/System/Library/PrivateFrameworks/MediaRemote.framework/MediaRemote", RTLD_NOW)
    private static var started = false
    private static var listeners: [@MainActor (Bool) -> Void] = []

    /// Register a callback invoked on the main actor with `playState = true` for
    /// `nowPlayingApplicationIsPlayingDidChange` and `false` for `lockScreenControlsDidChange`.
    static func addSignalObserver(_ handler: @escaping @MainActor (Bool) -> Void) {
        listeners.append(handler)
        guard !started else { return }
        started = true
        for (name, playState) in [
            ("com.apple.MediaRemote.nowPlayingApplicationIsPlayingDidChange", true),
            ("com.apple.MediaRemote.lockScreenControlsDidChange", false),
        ] {
            var token: Int32 = 0
            notify_register_dispatch(name, &token, .main) { _ in
                MainActor.assumeIsolated {
                    for listener in listeners { listener(playState) }
                }
            }
        }
    }

    /// Jump the system's now-playing app to `ms`. Returns whether MediaRemote accepted the command.
    @discardableResult
    static func seek(toMs ms: Int) -> Bool {
        typealias Send = @convention(c) (UInt32, CFDictionary?) -> Bool
        guard let mr = handle,
              let fn = dlsym(mr, "MRMediaRemoteSendCommand"),
              let key = dlsym(mr, "kMRMediaRemoteOptionPlaybackPosition")?
                  .assumingMemoryBound(to: CFString.self).pointee
        else {
            EventLog.log("media remote seek: symbol missing")
            return false
        }
        return unsafeBitCast(fn, to: Send.self)(24, [key: Double(max(0, ms)) / 1000] as CFDictionary)
    }
}
