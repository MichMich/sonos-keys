// Offline regression for the Settings, availability, media-key and menu client paths.
// Run from the repository root:
// swiftc Sources/{XML,Sonos}.swift Tests/RoomIdentity/main.swift -o /tmp/room-test && /tmp/room-test
import Foundation

struct Device {
    let id: String
    let name: String
    let coordinator: String
}

let office = "192.0.2.1", home = "192.0.2.2", newHome = "192.0.2.3", kitchen = "192.0.2.4"
let a = "RINCON_A", b = "RINCON_B", c = "RINCON_C"
let original = Device(id: b, name: "Living Room", coordinator: b)
let other = Device(id: a, name: "Living Room", coordinator: a)
let moved = Device(id: b, name: "Lounge", coordinator: c)
let group = Device(id: c, name: "Kitchen", coordinator: c)

final class Mock: URLProtocol {
    static var devices = [String: Device]()
    static var commands = [String]()
    static var advertisedAddresses = [String: String]()

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        let url = request.url!
        guard let device = Mock.devices[url.host!] else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
            return
        }
        let action = request.value(forHTTPHeaderField: "SOAPAction")?.split(separator: "#").last?.dropLast() ?? "describe"
        let body: String
        switch action {
        case "describe":
            let services = ["ZoneGroupTopology", "RenderingControl", "AVTransport"].map {
                "<service><serviceType>urn:schemas-upnp-org:service:\($0):1</serviceType><controlURL>/\($0)</controlURL></service>"
            }.joined()
            body = """
            <device><deviceType>urn:schemas-upnp-org:device:ZonePlayer:1</deviceType>
            <UDN>uuid:\(device.id)</UDN><roomName>\(device.name)</roomName><serviceList>\(services)</serviceList></device>
            """
        case "GetZoneGroupState":
            let members = Mock.devices.filter { $0.value.coordinator == device.coordinator }.map { address, member in
                let location = Mock.advertisedAddresses[member.id] ?? address
                return """
                <ZoneGroupMember UUID="\(member.id)" ZoneName="\(member.name)" Location="http://\(location)/desc"/>
                """
            }.joined()
            body = """
            <Envelope><ZoneGroupState><![CDATA[<ZoneGroups><ZoneGroup Coordinator="\(device.coordinator)">
            \(members)</ZoneGroup></ZoneGroups>]]></ZoneGroupState></Envelope>
            """
        case "SetRelativeVolume", "SetVolume", "SetMute", "Next":
            Mock.commands.append("\(action)@\(device.id)")
            body = "<Envelope><NewVolume>11</NewVolume></Envelope>"
        case "GetMediaInfo":
            body = "<Envelope><CurrentURI>x-sonos-htastream:\(device.id)</CurrentURI></Envelope>"
        case "GetMute":
            body = "<Envelope><CurrentMute>0</CurrentMute></Envelope>"
        default: fatalError("Unexpected action: \(action)")
        }
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

precondition(URLProtocol.registerClass(Mock.self))
let suite = "sonos-keys-tests.\(UUID().uuidString)"
let defaults = UserDefaults(suiteName: suite)!
defer { defaults.removePersistentDomain(forName: suite) }

func client(ip: String = "") -> Sonos {
    Sonos(SonosSettings(room: SonosRoom.saved(in: defaults), volumeStep: 1, speakerIP: ip)) {
        precondition(ip.isEmpty, "Manual IP should bypass discovery")
        return Mock.devices.keys.sorted().map { URL(string: "http://\($0)/desc")! }
    }
}

func blocked<T>(_ operation: @autoclosure () throws -> T) {
    let previous = Mock.commands
    do { _ = try operation(); fatalError("Expected an unavailable room") } catch {}
    precondition(Mock.commands == previous, "Sent an unexpected command")
}

defaults.set(original.name, forKey: "room")
Mock.devices = [office: other]
blocked(try client().perform("up")) // No implicit migration, even with one match.
Mock.devices[home] = original
let choices = try client().rooms()
precondition(choices.count == 2 && Set(choices.map { $0.id }) == [a, b])
precondition(Set(choices.map { $0.label(in: choices) }).count == 2)
let sameIP = [SonosRoom(id: a, name: "Den", host: home), SonosRoom(id: b, name: "Den", host: home)]
precondition(Set(sameIP.map { $0.label(in: sameIP) }).count == 2)
SonosRoom.save(choices.first { $0.host == home }, in: defaults)
let keys = client(), menu = client(), manual = client(ip: home)
try keys.refreshTopology()
try menu.refreshTopology()
try manual.checkAvailability()
_ = try keys.perform("up")
_ = try keys.perform("next")
precondition(Mock.commands == ["SetRelativeVolume@\(b)", "SetMute@\(b)", "Next@\(b)"])

Mock.devices = [home: other] // Old IP was reassigned to the other Living Room.
for stale in [keys, menu, manual, client(), client(ip: home)] {
    blocked(try stale.perform("mute"))
    blocked(try stale.checkAvailability())
    blocked(try stale.setVolume(10))
    blocked(try stale.perform("next"))
}

Mock.commands = []
Mock.devices = [home: original, office: other]
try keys.refreshTopology()
Mock.devices = [newHome: moved, kitchen: group, office: other]
_ = try keys.perform("up")
_ = try keys.perform("next")
try menu.setVolume(12)
let tv = try keys.playsTVInput()
precondition(tv)
precondition(Mock.commands == ["SetRelativeVolume@\(b)", "SetMute@\(b)", "Next@\(c)", "SetVolume@\(b)", "SetMute@\(b)"])
Mock.advertisedAddresses[c] = office
blocked(try keys.perform("next")) // Stale coordinator address in topology.
Mock.advertisedAddresses = [:]
Mock.devices[newHome] = original
_ = try keys.perform("next")
precondition(Mock.commands.last == "Next@\(b)")
SonosRoom.save(nil, in: defaults)
blocked(try client().perform("next"))
print("Room identity checks passed.")
