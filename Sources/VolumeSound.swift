import AVFoundation

/// The bump macOS plays when you change its own volume. It plays through the current Mac output.
final class VolumeSound {
    private static let paths = [
        "/System/Library/LoginPlugins/BezelServices.loginPlugin/Contents/Resources/volume.aiff",
        "/System/Library/Sounds/Pop.aiff"
    ]
    // Starting an idle output can block for 100 ms or more, so playback stays off the main thread.
    private let queue = DispatchQueue(label: "sonos-keys.volume-sound", qos: .userInteractive)
    private lazy var sound = Self.makePlayer()
    // A silent loop keeps the output awake for about 10 seconds, so the next bumps start faster.
    private lazy var keepAwake: AVAudioPlayer? = {
        let player = Self.makePlayer()
        player?.volume = 0
        return player
    }()

    private static func makePlayer() -> AVAudioPlayer? {
        let player = paths.lazy.compactMap { try? AVAudioPlayer(contentsOf: URL(fileURLWithPath: $0)) }.first
        player?.prepareToPlay()
        return player
    }

    /// Call when a volume command starts, so the output is awake when `play()` follows.
    func prepare() {
        queue.async { [self] in
            _ = sound
            guard let keepAwake = keepAwake, keepAwake.duration > 0 else { return }
            keepAwake.pause()
            keepAwake.currentTime = 0
            keepAwake.numberOfLoops = Int(10 / keepAwake.duration)
            keepAwake.play()
        }
    }

    /// Call after Sonos applies the new volume. An earlier sound would play at the previous level.
    func play() {
        queue.async { [self] in
            // pause() keeps the old position's buffers, so a quick second bump would lose its loud start.
            sound?.stop()
            sound?.currentTime = 0
            sound?.play()
        }
    }
}
