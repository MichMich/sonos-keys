import AppKit
import Combine
import ServiceManagement

final class AppModel: ObservableObject {
    @Published private(set) var enabled = false { didSet { updateStatusIcon() } }
    @Published private(set) var automaticControl: Bool
    @Published private(set) var selection: SonosRoom?
    var room: String { selection?.name ?? "" }
    var needsRoomConfirmation: Bool { selection == nil && defaults.string(forKey: "room")?.isEmpty == false }
    private var sonosSettings: SonosSettings {
        SonosSettings(room: selection, volumeStep: volumeStep, speakerIP: speakerIP)
    }
    @Published private(set) var speakerIP: String
    @Published private(set) var inverted: Bool
    @Published private(set) var volumeStep: Int
    @Published private(set) var error: String?
    @Published private(set) var modifiers: NSEvent.ModifierFlags
    @Published private(set) var rooms: [SonosRoom] = []
    @Published private(set) var discovering = false
    @Published private(set) var discoveryError: String?
    @Published private(set) var permissionPage: String?
    @Published private(set) var launchAtLogin = false
    @Published private(set) var loginApprovalRequired = false
    @Published private(set) var loginError: String?
    @Published private(set) var showTrackInfoInHUD: Bool { didSet { hud.trackInfo.enabled = showTrackInfoInHUD } }
    @Published private(set) var showTrackInfoInMenu: Bool
    @Published private(set) var volumeSoundEnabled: Bool
    var showTrackInfo: Bool { showTrackInfoInHUD || showTrackInfoInMenu }
    @Published private(set) var hudVisible = false
    @Published private(set) var menuVisible = false
    @Published private(set) var track: SonosTrack? { didSet { hud.trackInfo.track = track } }
    @Published private(set) var trackLoading = false
    @Published private(set) var trackError: String?
    @Published private(set) var audioOutput: AudioOutput?
    @Published private(set) var audioOutputs: [AudioOutput] = []
    /// The Mac output that feeds the Sonos room. Nil means any output.
    @Published private(set) var sonosOutput: AudioOutput?
    @Published private(set) var controls: SonosControls?
    @Published private(set) var controlsLoading = false
    @Published private(set) var controlsBusy = false
    @Published private(set) var controlsError: String?
    var closeMenu: ((@escaping () -> Void) -> Void)?

    var modifierTitle: String {
        MediaKeys.modifiers.filter { modifiers.contains($0.flag) }.map { $0.symbol }.joined(separator: " + ")
    }

    var audioOutputName: String { audioOutput?.name ?? "Mac" }

    private var sonosOutputActive: Bool { !inverted || sonosOutput == nil || sonosOutput?.uid == audioOutput?.uid }
    /// Where media keys go without modifiers. Another Mac output reverses "Control Sonos by default".
    var controlsSonosByDefault: Bool { inverted && sonosOutputActive }
    /// Through another output, the sound would not play at the Sonos level.
    private var playVolumeSound: Bool { volumeSoundEnabled && sonosOutputActive }
    var volumeSoundOutputName: String { inverted ? sonosOutput?.name ?? audioOutputName : audioOutputName }

    private let defaults = UserDefaults.standard
    private let hud = SonosHUD()
    private let volumeSound = VolumeSound()
    private let outputMonitor = AudioOutputMonitor()
    private var listener: MediaKeys?
    private var pendingCommands = 0
    private var trackTimer: Timer?
    private var trackClient: Sonos?
    private var trackRefreshPending = false
    private let trackWorker = DispatchQueue(label: "sonos-keys.track-info")
    private var controlsClient: Sonos?
    private var controlsTimer: Timer?
    private var controlsRevision = 0
    private let controlsWorker = DispatchQueue(label: "sonos-keys.menu-controls")
    private var availability: SonosAvailability?
    private var automaticOverride = false
    private weak var statusButton: NSStatusBarButton?

    init() {
        automaticControl = defaults.bool(forKey: "automaticControl")
        selection = SonosRoom.saved(in: defaults)
        speakerIP = defaults.string(forKey: "speakerIP") ?? ""
        volumeStep = min(20, max(1, defaults.object(forKey: "volumeStep") as? Int ?? 2))
        modifiers = NSEvent.ModifierFlags(rawValue: UInt(defaults.object(forKey: "modifiers") as? Int ?? Int(NSEvent.ModifierFlags.command.rawValue)))
        inverted = defaults.bool(forKey: "inverted")
        showTrackInfoInHUD = defaults.object(forKey: "showTrackInfoInHUD") as? Bool ?? false
        showTrackInfoInMenu = defaults.object(forKey: "showTrackInfoInMenu") as? Bool ?? false
        if let uid = defaults.string(forKey: "sonosOutputUID") {
            sonosOutput = AudioOutput(uid: uid, name: defaults.string(forKey: "sonosOutputName") ?? uid)
        }
        volumeSoundEnabled = defaults.object(forKey: "playVolumeSound") as? Bool ?? false
        hud.trackInfo.enabled = showTrackInfoInHUD
        hud.onVisibilityChange = { [weak self] visible in self?.setHUDVisible(visible) }
        hud.beforePresentation = { [weak self] present in
            if let closeMenu = self?.closeMenu { closeMenu(present) }
            else { present() }
        }
        outputMonitor.onChange = { [weak self] in self?.refreshAudioOutputs() }
        refreshAudioOutputs()
        refreshLoginStatus()
        updateTrackPolling()
        if automaticControl { startAvailability() }
        else if !room.isEmpty && defaults.object(forKey: "enabled") as? Bool != false {
            DispatchQueue.main.async { [weak self] in self?.enable() }
        }
    }

    func save(selection: SonosRoom?, speakerIP: String, volumeStep: Int, modifiers: NSEvent.ModifierFlags, inverted: Bool) {
        let speakerIP = speakerIP.trimmingCharacters(in: .whitespacesAndNewlines)
        let selectionChanged = self.selection?.id != selection?.id
        let roomChanged = selectionChanged || self.speakerIP != speakerIP
        let enableFirstRoom = self.selection == nil && selection != nil && defaults.object(forKey: "enabled") as? Bool != false
        let wasEnabled = enabled
        guard roomChanged
            || self.volumeStep != volumeStep || self.modifiers != modifiers || self.inverted != inverted else { return }
        self.inverted = inverted
        defaults.set(inverted, forKey: "inverted")
        self.modifiers = modifiers
        defaults.set(Int(modifiers.rawValue), forKey: "modifiers")
        self.selection = selection
        self.speakerIP = speakerIP
        self.volumeStep = volumeStep
        if selectionChanged { SonosRoom.save(selection, in: defaults) }
        defaults.set(self.speakerIP, forKey: "speakerIP")
        defaults.set(volumeStep, forKey: "volumeStep")
        if roomChanged {
            trackClient = nil
            controlsClient = nil
            controls = nil
            controlsLoading = false
            controlsBusy = false
            track = nil
            trackLoading = false
            trackRefreshPending = false
            updateTrackPolling()
            if menuVisible { refreshControls() }
            stop()
            if automaticControl {
                startAvailability()
                if automaticOverride && wasEnabled { enable() }
            }
            else if wasEnabled || enableFirstRoom { enable() }
        } else {
            updateListener()
        }
    }

    private func updateListener() {
        listener?.update(modifiers: modifiers, inverted: controlsSonosByDefault, volumeStep: volumeStep)
    }

    func setSonosOutput(_ output: AudioOutput?) {
        sonosOutput = output
        defaults.set(output?.uid, forKey: "sonosOutputUID")
        defaults.set(output?.name, forKey: "sonosOutputName")
        updateListener()
    }

    func setShowTrackInfo(inHUD: Bool, inMenu: Bool) {
        showTrackInfoInHUD = inHUD
        showTrackInfoInMenu = inMenu
        defaults.set(inHUD, forKey: "showTrackInfoInHUD")
        defaults.set(inMenu, forKey: "showTrackInfoInMenu")
        if !showTrackInfo {
            track = nil
            trackRefreshPending = false
        }
        updateTrackPolling()
    }

    func setPlayVolumeSound(_ value: Bool) {
        volumeSoundEnabled = value
        defaults.set(value, forKey: "playVolumeSound")
        if playVolumeSound { volumeSound.play() }
    }

    func setHUDVisible(_ visible: Bool) {
        guard hudVisible != visible else { return }
        hudVisible = visible
        updateTrackPolling(refresh: visible && showTrackInfoInHUD)
    }

    func setMenuVisible(_ visible: Bool) {
        menuVisible = visible
        controlsTimer?.invalidate()
        controlsTimer = nil
        if visible {
            refreshAudioOutputs()
            refreshControls()
            let timer = Timer(timeInterval: 5, repeats: true) { [weak self] _ in self?.refreshControls() }
            RunLoop.main.add(timer, forMode: .common)
            controlsTimer = timer
        }
        updateTrackPolling(refresh: visible && showTrackInfoInMenu)
    }

    func prepareMenu(_ present: @escaping () -> Void) {
        hud.hide(completion: present)
    }

    private func refreshControls() {
        guard !room.isEmpty, !controlsLoading, !controlsBusy else { return }
        if controlsClient == nil {
            controlsClient = Sonos(sonosSettings)
        }
        guard let client = controlsClient else { return }
        controlsLoading = true
        let revision = controlsRevision
        controlsWorker.async { [weak self] in
            let result = Result { try client.controls() }
            DispatchQueue.main.async {
                guard let self = self, self.controlsClient === client else { return }
                self.controlsLoading = false
                guard !self.controlsBusy else { return }
                // A media key changed the speaker during this read, so read again.
                guard self.controlsRevision == revision else { return self.refreshControls() }
                switch result {
                case .success(let controls):
                    self.controls = controls
                    self.controlsError = nil
                case .failure:
                    self.controls = nil
                    self.controlsError = "Controls unavailable. Check the Sonos connection."
                    self.controlsClient = nil
                }
            }
        }
    }

    /// Keeps the closed menu current after a media key, so it opens at the new state.
    func updateControls(after feedback: SonosFeedback) {
        controlsRevision += 1
        guard var controls = controls else { return refreshControls() }
        switch feedback {
        case .volume(let level):
            controls.volume = level
            controls.muted = false
        case .muted(let muted): controls.muted = muted
        case .playing: controls.playing = true
        case .paused: controls.playing = false
        default: return
        }
        self.controls = controls
    }

    func control(_ command: String, volume: Int? = nil) {
        guard !controlsBusy, let client = controlsClient, let state = controls else { return }
        switch command {
        case "play": guard state.canPlayPause else { return }
        case "previous": guard state.canPrevious else { return }
        case "next": guard state.canNext else { return }
        case "mute": guard state.muted != nil else { return }
        case "volume": guard state.volume != nil, volume != nil else { return }
        default: return
        }
        controlsBusy = true
        controlsError = nil
        if let volume = volume {
            // A media key during this command then builds on the new level, not on the old one.
            controls?.volume = volume
            controls?.muted = false
        }
        let revision = controlsRevision
        controlsWorker.async { [weak self] in
            let result = Result {
                if let volume = volume { try client.setVolume(volume) }
                else {
                    let feedback = try client.perform(command)
                    if case .previousUnavailable = feedback { throw Failure(message: "Previous is unavailable for this source.") }
                }
                return try client.controls()
            }
            DispatchQueue.main.async {
                guard let self = self, self.controlsClient === client else { return }
                self.controlsBusy = false
                // Keep what a media key changed during this command, and read again.
                let newer = self.controlsRevision == revision ? nil : self.controls
                switch result.map({ newer ?? $0 }) {
                case .success(let controls):
                    self.controls = controls
                    // A media key can have silenced the speaker since this command changed the volume.
                    if let volume = volume, volume > 0, controls.volume != 0, controls.muted != true,
                       self.playVolumeSound { self.volumeSound.play() }
                case .failure(let error):
                    self.controls = nil
                    self.controlsError = error.localizedDescription
                    self.controlsClient = nil
                }
                if newer != nil { self.refreshControls() }
                if self.showTrackInfo { self.refreshTrack() }
            }
        }
    }

    func refreshAudioOutputs() {
        audioOutput = AudioOutputMonitor.current
        audioOutputs = AudioOutputMonitor.all
        updateListener()
    }

    private func updateTrackPolling(refresh: Bool = true) {
        trackTimer?.invalidate()
        trackTimer = nil
        guard showTrackInfo && !room.isEmpty else { return }
        if refresh { refreshTrack() }
        let timer = Timer(timeInterval: (hudVisible && showTrackInfoInHUD) || (menuVisible && showTrackInfoInMenu) ? 5 : 15, repeats: true) { [weak self] _ in self?.refreshTrack(retryAfterCurrent: false) }
        RunLoop.main.add(timer, forMode: .common)
        trackTimer = timer
    }

    private func refreshTrack(retryAfterCurrent: Bool = true) {
        guard showTrackInfo, !room.isEmpty else { return }
        guard !trackLoading else {
            if retryAfterCurrent { trackRefreshPending = true }
            return
        }
        if trackClient == nil {
            trackClient = Sonos(sonosSettings)
        }
        guard let client = trackClient else { return }
        trackLoading = true
        trackWorker.async { [weak self] in
            let result = Result { try client.currentTrack() }
            DispatchQueue.main.async {
                guard let self = self, self.trackClient === client else { return }
                self.trackLoading = false
                let refreshPending = self.trackRefreshPending
                self.trackRefreshPending = false
                guard self.showTrackInfo else { return }
                switch result {
                case .success(let track):
                    self.track = track
                    self.trackError = nil
                case .failure:
                    self.track = nil
                    self.trackError = "Track info unavailable"
                    self.trackClient = nil
                }
                if refreshPending { self.refreshTrack() }
            }
        }
    }

    func discoverRooms(speakerIP: String) {
        guard !discovering else { return }
        discovering = true
        discoveryError = nil
        let sonos = Sonos(SonosSettings(room: selection, volumeStep: volumeStep, speakerIP: speakerIP.trimmingCharacters(in: .whitespacesAndNewlines)))
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            do {
                let rooms = try sonos.rooms()
                DispatchQueue.main.async {
                    self?.rooms = rooms
                    self?.discovering = false
                }
            } catch {
                let message = error.localizedDescription
                DispatchQueue.main.async {
                    self?.discoveryError = message
                    self?.discovering = false
                }
            }
        }
    }

    func toggle() {
        if automaticControl { automaticOverride = true }
        setControlEnabled(!enabled)
        defaults.set(enabled, forKey: "enabled")
    }

    private func setControlEnabled(_ value: Bool) {
        guard enabled != value else { return }
        if value { enable() }
        else { stop() }
        if enabled == value { hud.show(room: room, feedback: .enabled(value)) }
    }

    func setAutomaticControl(_ value: Bool) {
        automaticControl = value
        defaults.set(value, forKey: "automaticControl")
        automaticOverride = false
        startAvailability()
        if !value { defaults.set(enabled, forKey: "enabled") }
    }

    private func startAvailability() {
        availability?.stop()
        availability = nil
        guard automaticControl, !room.isEmpty else { return }
        let availability = SonosAvailability(settings: sonosSettings)
        availability.onNetworkChange = { [weak self, weak availability] in
            guard let self = self, self.availability === availability else { return }
            self.automaticOverride = false
        }
        availability.onChange = { [weak self, weak availability] reachable in
            guard let self = self, self.availability === availability, !self.automaticOverride else { return }
            self.setControlEnabled(reachable)
        }
        self.availability = availability
        availability.start()
    }

    private func enable() {
        guard !room.isEmpty else { return }
        error = nil
        permissionPage = nil
        let room = room
        let keys = MediaKeys(Sonos(sonosSettings), modifiers: modifiers, inverted: controlsSonosByDefault, volumeStep: volumeStep)
        keys.onDiscoveryError = { [weak self, weak keys] message in
            guard let self = self, let keys = keys, self.listener === keys else { return }
            self.error = message
        }
        keys.onPending = { [weak self, weak keys] volume in
            guard let self = self, let keys = keys, self.listener === keys else { return }
            self.pendingCommands += 1
            if volume && self.playVolumeSound { self.volumeSound.prepare() }
            self.hud.show(room: room, feedback: .loading(volume: volume))
        }
        keys.onFeedback = { [weak self, weak keys] feedback in
            guard let self = self, let keys = keys, self.listener === keys else { return }
            self.pendingCommands -= 1
            self.error = nil
            if case .volume(let level) = feedback, level > 0, self.playVolumeSound { self.volumeSound.play() }
            if self.showTrackInfo {
                switch feedback {
                case .next, .previous, .restarted: self.refreshTrack()
                default: break
                }
            }
            if self.pendingCommands == 0 { self.hud.show(room: room, feedback: feedback) }
            self.updateControls(after: feedback)
        }
        keys.onError = { [weak self, weak keys] message in
            guard let self = self, let keys = keys, self.listener === keys else { return }
            self.pendingCommands -= 1
            self.error = message
            if self.pendingCommands == 0 { self.hud.show(room: room, feedback: .failed) }
        }
        do {
            try keys.start()
            listener = keys
            enabled = true
            defaults.set(true, forKey: "enabled")
        } catch {
            keys.stop()
            permissionPage = MediaKeys.permissionPage
            if permissionPage == "Privacy_Accessibility" {
                self.error = "Accessibility access is missing for this build. Allow Sonos Keys, then retry."
            } else if permissionPage == "Privacy_ListenEvent" {
                self.error = "Input Monitoring access is missing for this build. Allow Sonos Keys, then restart the app."
            } else {
                self.error = error.localizedDescription
            }
            if permissionPage != nil { openPermissionSettings() }
        }
    }

    func openPermissionSettings() {
        guard let page = permissionPage,
              let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?" + page) else { return }
        NSWorkspace.shared.open(url)
    }

    func retryMediaKeys() {
        stop()
        enable()
    }

    func refreshLoginStatus() {
        let status = SMAppService.mainApp.status
        launchAtLogin = status == .enabled || status == .requiresApproval
        loginApprovalRequired = status == .requiresApproval
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        loginError = nil
        do {
            if enabled { try SMAppService.mainApp.register() }
            else { try SMAppService.mainApp.unregister() }
        } catch {
            loginError = error.localizedDescription
        }
        refreshLoginStatus()
        if loginApprovalRequired { SMAppService.openSystemSettingsLoginItems() }
    }

    func openLoginSettings() { SMAppService.openSystemSettingsLoginItems() }

    func attachStatusButton(_ button: NSStatusBarButton) {
        statusButton = button
        updateStatusIcon()
        hud.anchorRect = { [weak button] in
            guard let button = button, let window = button.window else { return nil }
            return window.convertToScreen(button.convert(button.bounds, to: nil))
        }
    }

    private func updateStatusIcon() {
        let title = enabled ? "Sonos Keys — Enabled" : "Sonos Keys — Disabled"
        let speaker = NSImage(systemSymbolName: "hifispeaker.fill", accessibilityDescription: title)
        if enabled { statusButton?.image = speaker }
        else {
            let image = NSImage(size: NSSize(width: 18, height: 18), flipped: false) { rect in
                speaker?.draw(in: rect.insetBy(dx: 3, dy: 1))
                let slash = NSBezierPath()
                slash.move(to: NSPoint(x: 2, y: 16))
                slash.line(to: NSPoint(x: 16, y: 2))
                NSGraphicsContext.saveGraphicsState()
                NSGraphicsContext.current?.compositingOperation = .clear
                slash.lineWidth = 5
                slash.stroke()
                NSGraphicsContext.restoreGraphicsState()
                slash.lineWidth = 2
                NSColor.black.setStroke()
                slash.stroke()
                return true
            }
            image.isTemplate = true
            image.accessibilityDescription = title
            statusButton?.image = image
        }
        statusButton?.toolTip = title
    }

    func stop() {
        listener?.stop()
        listener = nil
        pendingCommands = 0
        hud.hide()
        enabled = false
    }

    func quit() {
        availability?.stop()
        stop()
        NSApp.terminate(nil)
    }
}
