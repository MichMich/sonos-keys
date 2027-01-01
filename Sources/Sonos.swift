import Foundation
import Darwin

enum SonosFeedback {
    case enabled(Bool)
    case loading(volume: Bool)
    case failed
    case volume(Int)
    case playing
    case paused
    case next
    case previous
    case previousUnavailable
    case restarted
    case muted(Bool)
}

struct SonosRoom: Identifiable, Equatable {
    let id: String // Sonos UUID, not the room name or its current IP
    let name: String
    let host: String?

    func label(in rooms: [SonosRoom]) -> String {
        let duplicates = rooms.filter { $0.id != id && $0.name.caseInsensitiveCompare(name) == .orderedSame }
        guard !duplicates.isEmpty else { return name }
        let address = duplicates.contains { $0.host == host } ? id : (host ?? id)
        return "\(name) (\(address))"
    }

    static func saved(in defaults: UserDefaults) -> SonosRoom? {
        // Old versions only stored a name. Even a single name match could be another household.
        guard let id = defaults.string(forKey: "roomUUID"), !id.isEmpty,
              let name = defaults.string(forKey: "room"), !name.isEmpty else { return nil }
        return SonosRoom(id: id, name: name, host: nil)
    }

    static func save(_ room: SonosRoom?, in defaults: UserDefaults) {
        defaults.set(room?.id, forKey: "roomUUID")
        defaults.set(room?.name, forKey: "room")
    }
}

struct SonosSettings {
    let room: SonosRoom?
    let volumeStep: Int
    let speakerIP: String
}

struct SonosTrack {
    let title: String
    let artist: String
    let album: String
    let artworkURL: URL?
}

struct SonosControls {
    let volume: Int?
    let muted: Bool?
    let playing: Bool
    let canPlayPause: Bool
    let canPrevious: Bool
    let canNext: Bool
}

struct Failure: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

struct Service {
    let type: String
    let url: URL
}

struct Speaker {
    let uuid: String
    let room: String
    let location: URL
    let services: [Service]
}

final class Sonos {
    private let settings: SonosSettings
    private var speakers: [Speaker] = []
    private var selectedRoom: Speaker?
    private var cachedTopology: Element?
    private var topologyFetchedAt = Date.distantPast

    private let discovery: (() -> [URL])?

    init(_ settings: SonosSettings, discovery: (() -> [URL])? = nil) {
        self.settings = settings
        self.discovery = discovery
    }

    private func request(_ url: URL, body: String? = nil, action: String? = nil) throws -> Data {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 5)
        if let body = body {
            request.httpMethod = "POST"
            request.httpBody = Data(body.utf8)
            request.setValue("text/xml; charset=utf-8", forHTTPHeaderField: "Content-Type")
            request.setValue(action, forHTTPHeaderField: "SOAPAction")
        }
        let done = DispatchSemaphore(value: 0)
        var result: Result<Data, Error> = .failure(Failure(message: "Sonos request did not complete."))
        URLSession.shared.dataTask(with: request) { data, response, error in
            defer { done.signal() }
            if let error = error { result = .failure(error); return }
            guard let response = response as? HTTPURLResponse, let data = data else {
                result = .failure(Failure(message: "Sonos returned no HTTP response.")); return
            }
            guard (200..<300).contains(response.statusCode) else {
                result = .failure(Failure(message: "Sonos HTTP \(response.statusCode): \(String(decoding: data, as: UTF8.self))")); return
            }
            result = .success(data)
        }.resume()
        done.wait()
        return try result.get()
    }

    private func describe(_ location: URL) throws -> Speaker {
        let xml = try XML.parse(request(location))
        guard xml.value("deviceType") == "urn:schemas-upnp-org:device:ZonePlayer:1" else {
            throw Failure(message: "The address returned no Sonos device description.")
        }
        let services = xml.all("service").compactMap { element -> Service? in
            guard let url = URL(string: element.value("controlURL"), relativeTo: location)?.absoluteURL else { return nil }
            return Service(type: element.value("serviceType"), url: url)
        }
        return Speaker(uuid: xml.value("UDN").replacingOccurrences(of: "uuid:", with: ""), room: xml.value("roomName"), location: location, services: services)
    }

    private func discover() throws {
        if !settings.speakerIP.isEmpty {
            var address = in_addr()
            guard inet_pton(AF_INET, settings.speakerIP, &address) == 1 else {
                throw Failure(message: "Enter a valid IPv4 address for Speaker IP.")
            }
            let location = URL(string: "http://\(settings.speakerIP):1400/xml/device_description.xml")!
            speakers = [try describe(location)]
            return
        }
        let locations = discovery?() ?? Array((try? ssdpLocations()) ?? [])
        speakers = locations.compactMap { try? describe($0) }
        if speakers.isEmpty && discovery == nil {
            speakers = BonjourDiscovery().locations().compactMap { try? describe($0) }
        }
        guard !speakers.isEmpty else {
            throw Failure(message: "No Sonos speakers responded to SSDP or Bonjour. Check the network and firewall, or use Manual IP.")
        }
        // Discovery returns speakers in random order.
        speakers.sort { $0.uuid < $1.uuid }
    }

    private func ssdpLocations() throws -> Set<URL> {
        // A VPN can own the default multicast route, so search on every interface.
        // Each needs its own socket: switching one socket between interfaces loses replies.
        var sockets = multicastInterfaces().compactMap { ssdpSearch(on: $0) }.map { pollfd(fd: $0, events: Int16(POLLIN), revents: 0) }
        let descriptors = sockets.map { $0.fd }
        defer { descriptors.forEach { close($0) } }
        guard !sockets.isEmpty else { throw Failure(message: "Cannot send the SSDP discovery request.") }
        let deadline = Date().addingTimeInterval(2.5)
        var locations = Set<URL>()
        var buffer = [UInt8](repeating: 0, count: 8192)
        while Date() < deadline {
            if poll(&sockets, nfds_t(sockets.count), 250) < 0 {
                if errno == EINTR { continue }
                throw Failure(message: "Cannot receive SSDP responses.")
            }
            for index in sockets.indices where sockets[index].revents != 0 {
                let count = recv(sockets[index].fd, &buffer, buffer.count, MSG_DONTWAIT)
                if count < 0 {
                    // poll skips negative descriptors, so a failed interface does not stop the others.
                    if errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR { sockets[index].fd = -1 }
                    continue
                }
                let response = String(decoding: buffer.prefix(count), as: UTF8.self)
                for line in response.components(separatedBy: "\r\n") {
                    guard let colon = line.firstIndex(of: ":"), line[..<colon].lowercased() == "location" else { continue }
                    if let url = URL(string: line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)) { locations.insert(url) }
                }
            }
        }
        return locations
    }

    private func ssdpSearch(on interface: in_addr) -> Int32? {
        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { return nil }
        var interface = interface
        var destination = sockaddr_in()
        destination.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        destination.sin_family = sa_family_t(AF_INET)
        destination.sin_port = UInt16(1900).bigEndian
        inet_pton(AF_INET, "239.255.255.250", &destination.sin_addr)
        let search = Data("M-SEARCH * HTTP/1.1\r\nHOST: 239.255.255.250:1900\r\nMAN: \"ssdp:discover\"\r\nMX: 1\r\nST: urn:schemas-upnp-org:device:ZonePlayer:1\r\n\r\n".utf8)
        guard setsockopt(fd, IPPROTO_IP, IP_MULTICAST_IF, &interface, socklen_t(MemoryLayout<in_addr>.size)) == 0,
              search.withUnsafeBytes({ bytes in
                  withUnsafePointer(to: &destination) { pointer in
                      pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sendto(fd, bytes.baseAddress, bytes.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
                  }
              }) == search.count else {
            close(fd)
            return nil
        }
        return fd
    }

    private func multicastInterfaces() -> [in_addr] {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0 else { return [] }
        defer { freeifaddrs(list) }
        var addresses: [in_addr] = []
        var next = list
        while let interface = next?.pointee {
            next = interface.ifa_next
            let flags = Int32(bitPattern: interface.ifa_flags)
            guard flags & IFF_UP != 0, flags & IFF_MULTICAST != 0, flags & IFF_LOOPBACK == 0,
                  let address = interface.ifa_addr, address.pointee.sa_family == sa_family_t(AF_INET) else { continue }
            addresses.append(address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr })
        }
        return addresses
    }

    private func soap(_ speaker: Speaker, _ name: String, _ action: String, _ arguments: [(String, String)] = []) throws -> Element {
        let type = "urn:schemas-upnp-org:service:\(name):1"
        guard let service = speaker.services.first(where: { $0.type == type }) else {
            let services = speaker.services.map { $0.type }.joined(separator: ", ")
            throw Failure(message: "Sonos service \(name) is absent on \(speaker.room) (\(speaker.location.host ?? speaker.uuid)). Available services: \(services)")
        }
        let fields = arguments.map { "<\($0.0)>\($0.1)</\($0.0)>" }.joined()
        let body = "<?xml version=\"1.0\"?><s:Envelope xmlns:s=\"http://schemas.xmlsoap.org/soap/envelope/\" s:encodingStyle=\"http://schemas.xmlsoap.org/soap/encoding/\"><s:Body><u:\(action) xmlns:u=\"\(type)\">\(fields)</u:\(action)></s:Body></s:Envelope>"
        let xml = try XML.parse(request(service.url, body: body, action: "\"\(type)#\(action)\""))
        if !xml.all("Fault").isEmpty { throw Failure(message: "Sonos SOAP fault: \(xml.value("errorCode")) \(xml.value("errorDescription"))") }
        return xml
    }

    private func invalidateCache() {
        cachedTopology = nil
        topologyFetchedAt = .distantPast
        speakers = []
        selectedRoom = nil
    }

    func refreshTopology() throws {
        cachedTopology = nil
        _ = try target()
    }

    func checkAvailability() throws {
        _ = try verifiedRoom()
    }

    // A cached IP is only a hint. Check it before every volume/mute operation,
    // including the media-key fast path, and rediscover if DHCP moved the room.
    private func verifiedRoom() throws -> Speaker {
        if let selectedRoom = selectedRoom {
            if let device = try? describe(selectedRoom.location), device.uuid == settings.room?.id {
                return device
            }
            invalidateCache()
        }
        return try target().0
    }

    private func topology() throws -> Element {
        if let cachedTopology = cachedTopology, Date().timeIntervalSince(topologyFetchedAt) < 5 {
            return cachedTopology
        }
        let systems = try topologies(stopAtRoom: true)
        let topology = systems.first { !roomMembers(in: $0).isEmpty } ?? systems[0]
        cachedTopology = topology
        topologyFetchedAt = Date()
        return topology
    }

    /// Several Sonos systems can be reachable at once, and each speaker only knows its own system.
    /// Reads every system once, starting with the selected room's speaker.
    private func topologies(stopAtRoom: Bool) throws -> [Element] {
        do {
            if speakers.isEmpty { try discover() }
            let type = "urn:schemas-upnp-org:service:ZoneGroupTopology:1"
            let seeds = speakers.filter { speaker in speaker.services.contains(where: { $0.type == type }) }
            guard !seeds.isEmpty else {
                let devices = speakers.map { "\($0.room) (\($0.location.host ?? $0.uuid))" }.joined(separator: ", ")
                throw Failure(message: "No discovered Sonos device offers ZoneGroupTopology. Devices: \(devices)")
            }
            let inRoom = seeds.filter { $0.uuid == settings.room?.id }
            let others = seeds.filter { $0.uuid != settings.room?.id }
            let started = Date()
            var systems: [Element] = []
            var known = Set<String>()
            var failure: Error?
            for seed in inRoom + others where !known.contains(seed.uuid) {
                do {
                    let system = try topology(from: seed)
                    systems.append(system)
                    if stopAtRoom && !roomMembers(in: system).isEmpty { return systems }
                    known.formUnion((system.all("ZoneGroupMember") + system.all("Satellite")).compactMap { $0.attributes["UUID"] })
                } catch {
                    failure = error
                    // A request times out after 5 seconds. Do not wait that long for every speaker.
                    if Date().timeIntervalSince(started) >= 5 { break }
                }
            }
            // The selected room can be in the system that failed.
            if let failure = failure, stopAtRoom || systems.isEmpty { throw failure }
            return systems
        } catch {
            invalidateCache()
            throw error
        }
    }

    private func topology(from seed: Speaker) throws -> Element {
        let state = try soap(seed, "ZoneGroupTopology", "GetZoneGroupState").value("ZoneGroupState")
        let topology = try XML.parse(Data(state.utf8))
        guard !topology.all("ZoneGroup").isEmpty else {
            throw Failure(message: "Sonos returned no groups from \(seed.room) (\(seed.location.host ?? seed.uuid)).")
        }
        return topology
    }

    private func roomMembers(in topology: Element) -> [Element] {
        guard let id = settings.room?.id else { return [] }
        return topology.all("ZoneGroupMember").filter {
            $0.attributes["Invisible"] != "1" && $0.attributes["UUID"] == id
        }
    }

    func rooms() throws -> [SonosRoom] {
        let members = try topologies(stopAtRoom: false).flatMap { $0.all("ZoneGroupMember") }
        var seen = Set<String>()
        return members.compactMap { member -> SonosRoom? in
            guard member.attributes["Invisible"] != "1",
                  let id = member.attributes["UUID"], !id.isEmpty,
                  let name = member.attributes["ZoneName"], !name.isEmpty,
                  seen.insert(id).inserted else { return nil }
            let host = member.attributes["Location"].flatMap { URL(string: $0)?.host }
            return SonosRoom(id: id, name: name, host: host)
        }.sorted {
            let order = $0.name.localizedStandardCompare($1.name)
            return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
        }
    }

    private func target(refreshGroup: Bool = false) throws -> (Speaker, Speaker) {
        guard let room = settings.room, !room.id.isEmpty else {
            throw Failure(message: "Choose a Sonos room in Settings.")
        }
        if refreshGroup { cachedTopology = nil }
        let hadCache = !speakers.isEmpty
        do {
            return try resolve(room)
        } catch {
            // Retry discovery only, never replay a command.
            invalidateCache()
            guard hadCache else { throw error }
            return try resolve(room)
        }
    }

    private func resolve(_ selection: SonosRoom) throws -> (Speaker, Speaker) {
        let topology = try topology()
        let matches = roomMembers(in: topology)
        guard matches.count == 1, let member = matches.first else {
            throw Failure(message: "The selected Sonos room (\(selection.name)) is unavailable.")
        }
        let uuid = selection.id
        guard let group = topology.all("ZoneGroup").first(where: { $0.all("ZoneGroupMember").contains(where: { $0.attributes["UUID"] == uuid }) }),
              let coordinatorID = group.attributes["Coordinator"],
              let coordinatorMember = group.all("ZoneGroupMember").first(where: { $0.attributes["UUID"] == coordinatorID }) else {
            throw Failure(message: "The Sonos group coordinator is absent.")
        }
        func speaker(_ member: Element) throws -> Speaker {
            guard let id = member.attributes["UUID"], !id.isEmpty,
                  let location = member.attributes["Location"], let url = URL(string: location) else {
                throw Failure(message: "The Sonos speaker location is absent.")
            }
            let device = try describe(url)
            guard device.uuid == id else {
                throw Failure(message: "The Sonos speaker at this address changed.")
            }
            return device
        }
        let room = try speaker(member)
        let coordinator = coordinatorID == uuid ? room : try speaker(coordinatorMember)
        selectedRoom = room
        return (room, coordinator)
    }

    func currentTrack() throws -> SonosTrack? {
        let (_, coordinator) = try target()
        let position = try soap(coordinator, "AVTransport", "GetPositionInfo", [("InstanceID", "0")])
        let metadata = position.value("TrackMetaData")
        guard !metadata.isEmpty && metadata != "NOT_IMPLEMENTED" else { return nil }
        let track = try XML.parse(Data(metadata.utf8))
        var title = track.value("title")
        var artist = track.value("creator").isEmpty ? track.value("artist") : track.value("creator")
        let album = track.value("album")
        var artwork = track.value("albumArtURI")
        if artist.isEmpty && album.isEmpty,
           let media = try? soap(coordinator, "AVTransport", "GetMediaInfo", [("InstanceID", "0")]),
           let station = try? XML.parse(Data(media.value("CurrentURIMetaData").utf8)),
           !station.value("title").isEmpty {
            let stream = track.value("streamContent")
            title = stream.isEmpty ? station.value("title") : stream
            if !stream.isEmpty { artist = station.value("title") }
            if artwork.isEmpty { artwork = station.value("albumArtURI") }
        }
        guard !title.isEmpty || !artist.isEmpty || !album.isEmpty else { return nil }
        let url = artwork.isEmpty ? nil : URL(string: artwork, relativeTo: coordinator.location)?.absoluteURL
        return SonosTrack(title: title, artist: artist, album: album,
                          artworkURL: url?.scheme == "http" || url?.scheme == "https" ? url : nil)
    }

    func controls() throws -> SonosControls {
        let (room, coordinator) = try target()
        let instance = [("InstanceID", "0")]
        let rendering = instance + [("Channel", "Master")]
        let volume = try? soap(room, "RenderingControl", "GetVolume", rendering).value("CurrentVolume")
        let mute = try? soap(room, "RenderingControl", "GetMute", rendering).value("CurrentMute")
        let state = try soap(coordinator, "AVTransport", "GetTransportInfo", instance).value("CurrentTransportState")
        let actions = try soap(coordinator, "AVTransport", "GetCurrentTransportActions", instance)
            .value("Actions").split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        var canRestart = false
        if !actions.contains("Previous"), actions.contains("Seek") || actions.contains("X_DLNA_SeekTime"),
           let position = try? soap(coordinator, "AVTransport", "GetPositionInfo", instance),
           let seconds = positionSeconds(position) {
            canRestart = seconds > 3
        }
        return SonosControls(volume: volume.flatMap(Int.init), muted: mute == "0" ? false : mute == "1" ? true : nil,
                             playing: state == "PLAYING", canPlayPause: actions.contains(state == "PLAYING" ? "Pause" : "Play"),
                             canPrevious: actions.contains("Previous") || canRestart, canNext: actions.contains("Next"))
    }

    func setVolume(_ volume: Int) throws {
        do {
            let room = try verifiedRoom()
            _ = try soap(room, "RenderingControl", "SetVolume",
                         [("InstanceID", "0"), ("Channel", "Master"), ("DesiredVolume", String(min(100, max(0, volume))))])
            _ = try soap(room, "RenderingControl", "SetMute",
                         [("InstanceID", "0"), ("Channel", "Master"), ("DesiredMute", "0")])
        } catch {
            invalidateCache()
            throw error
        }
    }

    /// TV input has no transport controls. The Mac may be what plays through it.
    /// An idle soundbar reports an empty source until the TV input has sound again.
    func playsTVInput() throws -> Bool {
        do {
            let (_, coordinator) = try target(refreshGroup: true)
            guard let media = try? soap(coordinator, "AVTransport", "GetMediaInfo", [("InstanceID", "0")]) else { return false }
            let source = media.value("CurrentURI")
            let hasTVInput = coordinator.services.contains { $0.type.contains(":HTControl:") }
            return source.hasPrefix("x-sonos-htastream:") || (source.isEmpty && hasTVInput)
        } catch {
            invalidateCache()
            throw error
        }
    }

    func perform(_ command: String, volumeStep: Int? = nil) throws -> SonosFeedback {
        do {
            let instance = [("InstanceID", "0")]
            if command == "up" || command == "down" || command == "mute" {
                let room = try verifiedRoom()
                let rendering = instance + [("Channel", "Master")]
                if command == "mute" {
                    let muted = try soap(room, "RenderingControl", "GetMute", rendering).value("CurrentMute")
                    _ = try soap(room, "RenderingControl", "SetMute", rendering + [("DesiredMute", muted == "1" ? "0" : "1")])
                    return .muted(muted != "1")
                }
                let amount = (volumeStep ?? settings.volumeStep) * (command == "up" ? 1 : -1)
                let response = try soap(room, "RenderingControl", "SetRelativeVolume", rendering + [("Adjustment", String(amount))])
                guard let level = Int(response.value("NewVolume")) else { throw Failure(message: "Sonos returned no volume level.") }
                _ = try soap(room, "RenderingControl", "SetMute", rendering + [("DesiredMute", "0")])
                return .volume(level)
            }

            let (_, coordinator) = try target(refreshGroup: true)
            switch command {
            case "play":
                let state = try soap(coordinator, "AVTransport", "GetTransportInfo", instance).value("CurrentTransportState")
                if state == "PLAYING" {
                    _ = try soap(coordinator, "AVTransport", "Pause", instance)
                    return .paused
                }
                _ = try soap(coordinator, "AVTransport", "Play", instance + [("Speed", "1")])
                return .playing
            case "next":
                _ = try soap(coordinator, "AVTransport", "Next", instance)
                return .next
            case "previous":
                let actions = try soap(coordinator, "AVTransport", "GetCurrentTransportActions", instance)
                    .value("Actions").split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
                if actions.contains("Seek") || actions.contains("X_DLNA_SeekTime"),
                   let position = try? soap(coordinator, "AVTransport", "GetPositionInfo", instance) {
                    if let before = positionSeconds(position), before > 3 {
                        let started = Date()
                        if (try? soap(coordinator, "AVTransport", "Seek", instance + [("Unit", "REL_TIME"), ("Target", "00:00:00")])) != nil,
                           let after = try? soap(coordinator, "AVTransport", "GetPositionInfo", instance),
                           after.value("TrackURI") == position.value("TrackURI"),
                           let seconds = positionSeconds(after), seconds < before,
                           seconds <= max(3, Int(Date().timeIntervalSince(started)) + 1) {
                            return .restarted
                        }
                    }
                }
                guard actions.contains("Previous") else { return .previousUnavailable }
                _ = try soap(coordinator, "AVTransport", "Previous", instance)
                return .previous
            default: throw Failure(message: "Unknown Sonos command: \(command)")
            }
        } catch {
            invalidateCache()
            throw error
        }
    }

    private func positionSeconds(_ position: Element) -> Int? {
        let fields = position.value("RelTime").split(separator: ":", omittingEmptySubsequences: false)
        let time = fields.compactMap { Int($0) }
        guard fields.count == 3, time.count == 3, time.allSatisfy({ $0 >= 0 }), time[1] < 60, time[2] < 60 else { return nil }
        return time[0] * 3600 + time[1] * 60 + time[2]
    }
}

private final class BonjourDiscovery: NSObject, NetServiceBrowserDelegate, NetServiceDelegate {
    private let browser = NetServiceBrowser()
    private var services: [NetService] = []
    private var found = Set<URL>()

    func locations() -> Set<URL> {
        browser.delegate = self
        browser.searchForServices(ofType: "_sonos._tcp.", inDomain: "local.")
        let deadline = Date().addingTimeInterval(2.5)
        while Date() < deadline {
            if !RunLoop.current.run(mode: .default, before: deadline) { break }
        }
        browser.stop()
        services.forEach { $0.stop() }
        return found
    }

    func netServiceBrowser(_ browser: NetServiceBrowser, didFind service: NetService, moreComing: Bool) {
        services.append(service)
        service.delegate = self
        service.resolve(withTimeout: 2)
    }

    func netServiceDidResolveAddress(_ sender: NetService) {
        guard let host = sender.hostName else { return }
        var url = URLComponents()
        url.scheme = "http"
        url.host = host
        // Bonjour can advertise another API port. SOAP uses the device description on port 1400.
        url.port = 1400
        url.path = "/xml/device_description.xml"
        if let location = url.url { found.insert(location) }
    }
}
