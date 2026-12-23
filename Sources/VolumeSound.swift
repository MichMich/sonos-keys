import AppKit

/// The bump macOS plays when you change its own volume. It plays through the current Mac output.
final class VolumeSound {
    private static let paths = [
        "/System/Library/LoginPlugins/BezelServices.loginPlugin/Contents/Resources/volume.aiff",
        "/System/Library/Sounds/Pop.aiff"
    ]
    private lazy var sound = Self.paths.lazy.compactMap { NSSound(contentsOfFile: $0, byReference: false) }.first

    func play() {
        sound?.stop()
        sound?.play()
    }
}
