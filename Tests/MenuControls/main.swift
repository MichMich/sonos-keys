// Offline regression for media keys that arrive while the menu controls load or a slider change runs.
// Run from the repository root:
// swiftc $(ls Sources/*.swift | grep -Ev 'SonosKeys|VolumeSound') Tests/MenuControls/main.swift -o /tmp/menu-test && /tmp/menu-test
import AppKit

let id = "RINCON_A"

/// Stands in for Sources/VolumeSound.swift and counts the sounds.
final class VolumeSound {
    static var plays = 0
    func prepare() {}
    func play() { VolumeSound.plays += 1 }
}

/// A speaker that can hold back its last transport response, after the volume was read.
final class MockSpeaker: URLProtocol {
    private static let lock = NSLock()
    private static var level = 20
    private static var mute = false
    private static var holding = false
    private static var held = [() -> Void]()

    static var volume: Int {
        get { lock.lock(); defer { lock.unlock() }; return level }
        set { lock.lock(); defer { lock.unlock() }; level = newValue }
    }
    static var muted: Bool {
        get { lock.lock(); defer { lock.unlock() }; return mute }
        set { lock.lock(); defer { lock.unlock() }; mute = newValue }
    }
    static var heldCount: Int { lock.lock(); defer { lock.unlock() }; return held.count }
    static func hold() { lock.lock(); defer { lock.unlock() }; holding = true }
    static func release() {
        lock.lock()
        let responses = held
        held = []
        holding = false
        lock.unlock()
        responses.forEach { $0() }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    /// Reads an argument of the request. URLSession hands a body to URLProtocol as a stream.
    private func sent(_ name: String) -> String {
        let stream = request.httpBodyStream!
        stream.open()
        defer { stream.close() }
        var body = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while case let count = stream.read(&buffer, maxLength: buffer.count), count > 0 { body.append(contentsOf: buffer.prefix(count)) }
        return try! XML.parse(body).value(name)
    }

    override func startLoading() {
        let action = request.value(forHTTPHeaderField: "SOAPAction")?.split(separator: "#").last?.dropLast() ?? "describe"
        let body: String
        switch action {
        case "describe":
            let services = ["ZoneGroupTopology", "RenderingControl", "AVTransport"].map {
                "<service><serviceType>urn:schemas-upnp-org:service:\($0):1</serviceType><controlURL>/\($0)</controlURL></service>"
            }.joined()
            body = """
            <device><deviceType>urn:schemas-upnp-org:device:ZonePlayer:1</deviceType>
            <UDN>uuid:\(id)</UDN><roomName>Office</roomName><serviceList>\(services)</serviceList></device>
            """
        case "GetZoneGroupState":
            body = """
            <Envelope><ZoneGroupState><![CDATA[<ZoneGroups><ZoneGroup Coordinator="\(id)">
            <ZoneGroupMember UUID="\(id)" ZoneName="Office" Location="http://192.0.2.1/desc"/></ZoneGroup></ZoneGroups>]]></ZoneGroupState></Envelope>
            """
        case "GetVolume": body = "<Envelope><CurrentVolume>\(MockSpeaker.volume)</CurrentVolume></Envelope>"
        case "GetMute": body = "<Envelope><CurrentMute>\(MockSpeaker.muted ? 1 : 0)</CurrentMute></Envelope>"
        case "GetTransportInfo": body = "<Envelope><CurrentTransportState>PLAYING</CurrentTransportState></Envelope>"
        case "GetCurrentTransportActions": body = "<Envelope><Actions>Pause, Next, Previous</Actions></Envelope>"
        case "SetVolume":
            MockSpeaker.volume = Int(sent("DesiredVolume"))!
            body = "<Envelope></Envelope>"
        case "SetMute":
            MockSpeaker.muted = sent("DesiredMute") == "1"
            body = "<Envelope></Envelope>"
        default: fatalError("Unexpected action: \(action)")
        }
        let respond = { [self] in
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(body.utf8))
            client?.urlProtocolDidFinishLoading(self)
        }
        MockSpeaker.lock.lock()
        let hold = MockSpeaker.holding && action == "GetCurrentTransportActions"
        if hold { MockSpeaker.held.append(respond) }
        MockSpeaker.lock.unlock()
        if !hold { respond() }
    }
}

precondition(URLProtocol.registerClass(MockSpeaker.self))
_ = NSApplication.shared
// Volatile, so the test leaves no preferences behind. "enabled" stays off: the real media keys are not captured.
UserDefaults.standard.setVolatileDomain(["roomUUID": id, "room": "Office", "speakerIP": "192.0.2.1", "enabled": false,
                                         "automaticControl": false, "playVolumeSound": true], forName: UserDefaults.argumentDomain)

func wait(_ what: String, until condition: () -> Bool) {
    let deadline = Date().addingTimeInterval(5)
    while !condition() {
        precondition(Date() < deadline, "Timed out: \(what)")
        RunLoop.main.run(until: Date().addingTimeInterval(0.01))
    }
}

/// What a successful volume key does: the speaker changes, then its feedback arrives.
func pressKey(_ model: AppModel, to volume: Int) {
    MockSpeaker.volume = volume
    MockSpeaker.muted = false
    model.updateControls(after: .volume(volume))
}

func settle(_ model: AppModel) {
    wait("controls settle") { !model.controlsLoading && !model.controlsBusy }
}

// A refresh that read 20% finishes after a key set 40%.
var model = AppModel()
model.setMenuVisible(true)
settle(model)
precondition(model.controls?.volume == 20)
model.setMenuVisible(false)
MockSpeaker.hold()
model.setMenuVisible(true)
wait("refresh read the volume") { MockSpeaker.heldCount == 1 }
model.setMenuVisible(false)
pressKey(model, to: 40)
precondition(model.controls?.volume == 40)
var seen = [Int?]()
var watch = model.$controls.sink { seen.append($0?.volume) }
MockSpeaker.release()
settle(model)
precondition(model.controls?.volume == 40 && !seen.contains(20), "An older refresh replaced the key's volume: \(seen)")

// The same for a slider change that is still in flight.
MockSpeaker.hold()
model.control("volume", volume: 40)
wait("slider command read the volume") { MockSpeaker.heldCount == 1 }
pressKey(model, to: 60)
seen = []
MockSpeaker.release()
settle(model)
precondition(model.controls?.volume == 60 && !seen.contains(40), "An older command replaced the key's volume: \(seen)")

// First load: the first key starts it, and the second key arrives before it ends.
MockSpeaker.volume = 20
model = AppModel()
seen = []
watch = model.$controls.sink { seen.append($0?.volume) }
MockSpeaker.hold()
pressKey(model, to: 30)
wait("first load read the volume") { MockSpeaker.heldCount == 1 }
pressKey(model, to: 50)
precondition(model.controls == nil)
MockSpeaker.release()
settle(model)
precondition(model.controls?.volume == 50 && !seen.contains(30), "The first load ignored the second key: \(seen)")
watch.cancel()

/// Counts the sounds of a slider change, with a media key before its last response.
func sounds(from start: Int, to volume: Int, key: () -> Void = {}) -> Int {
    pressKey(model, to: start)
    settle(model)
    VolumeSound.plays = 0
    MockSpeaker.hold()
    model.control("volume", volume: volume)
    wait("slider command read the volume") { MockSpeaker.heldCount == 1 }
    key()
    MockSpeaker.release()
    settle(model)
    precondition(model.controls?.volume == MockSpeaker.volume && model.controls?.muted == MockSpeaker.muted)
    return VolumeSound.plays
}

func toggleMute() {
    MockSpeaker.muted.toggle()
    model.updateControls(after: .muted(MockSpeaker.muted))
}

// The slider's sound comes after its last response. By then, a key can have silenced the speaker.
precondition(sounds(from: 20, to: 2) == 1, "A slider change is silent")
precondition(sounds(from: 20, to: 0) == 0, "The slider plays a sound at volume 0")
precondition(sounds(from: 20, to: 10) { pressKey(model, to: 8) } == 1, "A key that leaves the speaker audible stops the slider's sound")
precondition(sounds(from: 20, to: 2) { pressKey(model, to: 0) } == 0, "The slider plays a sound after a key set volume 0")
precondition(sounds(from: 10, to: 0) { pressKey(model, to: 2) } == 0, "The slider repeats the sound of a key that raised volume 0")
precondition(sounds(from: 20, to: 10) { toggleMute() } == 0, "The slider plays a sound after the mute key")
// Play/Pause has no volume of its own, so the slider's new volume counts.
precondition(sounds(from: 20, to: 0) { model.updateControls(after: .playing) } == 0, "Play/Pause brings back the old volume")
precondition(sounds(from: 0, to: 20) { model.updateControls(after: .playing) } == 1, "Play/Pause stops the slider's sound")
print("Menu control checks passed.")
