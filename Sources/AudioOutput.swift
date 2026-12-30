import CoreAudio
import Foundation

struct AudioOutput: Hashable {
    let uid: String
    let name: String
}

/// Reports changes to the Mac's audio outputs, on the main queue.
final class AudioOutputMonitor {
    private static let system = AudioObjectID(kAudioObjectSystemObject)
    var onChange: (() -> Void)?
    private var listener: AudioObjectPropertyListenerBlock?
    private let selectors = [kAudioHardwarePropertyDefaultOutputDevice, kAudioHardwarePropertyDevices]

    init() {
        let listener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in self?.onChange?() }
        self.listener = listener
        for selector in selectors {
            var address = Self.address(selector)
            AudioObjectAddPropertyListenerBlock(Self.system, &address, .main, listener)
        }
    }

    deinit {
        guard let listener = listener else { return }
        for selector in selectors {
            var address = Self.address(selector)
            AudioObjectRemovePropertyListenerBlock(Self.system, &address, .main, listener)
        }
    }

    static var current: AudioOutput? {
        number(system, kAudioHardwarePropertyDefaultOutputDevice).flatMap(output)
    }

    /// Outputs that you can select in macOS sound settings.
    static var all: [AudioOutput] {
        var address = address(kAudioHardwarePropertyDevices)
        var size = UInt32(0)
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr else { return [] }
        var devices = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(system, &address, 0, nil, &size, &devices) == noErr else { return [] }
        return devices.prefix(Int(size) / MemoryLayout<AudioDeviceID>.size)
            .filter { number($0, kAudioDevicePropertyDeviceCanBeDefaultDevice, scope: kAudioObjectPropertyScopeOutput) == 1 }
            .compactMap(output)
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    private static func output(_ device: AudioDeviceID) -> AudioOutput? {
        guard let uid = string(device, kAudioDevicePropertyDeviceUID) else { return nil }
        let name = string(device, kAudioObjectPropertyName) ?? ""
        return AudioOutput(uid: uid, name: name.isEmpty ? "Mac" : name)
    }

    private static func address(_ selector: AudioObjectPropertySelector,
                                scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    private static func number(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
                               scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> UInt32? {
        var address = address(selector, scope: scope)
        var value = UInt32(0)
        var size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr ? value : nil
    }

    private static func string(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        var address = address(selector)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr else { return nil }
        return value?.takeRetainedValue() as String?
    }
}
