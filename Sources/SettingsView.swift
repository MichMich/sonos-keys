import SwiftUI
import AppKit
import Darwin

struct SettingsView: View {
    @ObservedObject var model: AppModel
    var onClose: (() -> Void)? = nil
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @State private var loaded = false
    @State private var speakerIP = ""
    @State private var manual = false
    @State private var inverted = false
    @State private var volumeStep = 2
    @State private var modifiers: NSEvent.ModifierFlags = .command

    private var roomID: Binding<String> {
        Binding(get: { model.selection?.id ?? "" }, set: { id in
            guard id.isEmpty || model.rooms.contains(where: { $0.id == id }) else { return }
            applySettings(selection: model.rooms.first { $0.id == id })
        })
    }

    /// Keeps the chosen output in the list while it is disconnected.
    private var outputChoices: [AudioOutput] {
        guard let chosen = model.sonosOutput, !model.audioOutputs.contains(where: { $0.uid == chosen.uid }) else { return model.audioOutputs }
        return model.audioOutputs + [chosen]
    }

    private func close() {
        if let onClose = onClose { onClose() }
        else { dismiss() }
    }

    private func applySettings() { applySettings(selection: model.selection) }

    private func applySettings(selection: SonosRoom?) {
        guard loaded else { return }
        var ip = ""
        if manual {
            ip = speakerIP.trimmingCharacters(in: .whitespacesAndNewlines)
            var address = in_addr()
            if inet_pton(AF_INET, ip, &address) != 1 { ip = model.speakerIP }
        }
        model.save(selection: selection, speakerIP: ip, volumeStep: volumeStep, modifiers: modifiers, inverted: inverted)
    }

    private var volumeBar: some View {
        GeometryReader { geometry in
            HStack(spacing: 3) {
                ForEach(1...20, id: \.self) { step in
                    RoundedRectangle(cornerRadius: 3)
                        .fill(step <= volumeStep ? Color.accentColor : Color.secondary.opacity(0.2))
                }
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { value in
                volumeStep = min(20, max(1, Int(value.location.x / geometry.size.width * 20) + 1))
            })
        }
        .frame(height: 24)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Volume step")
        .accessibilityValue("\(volumeStep)")
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: volumeStep = min(20, volumeStep + 1)
            case .decrement: volumeStep = max(1, volumeStep - 1)
            @unknown default: break
            }
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: 20) {
                    HStack(spacing: 14) {
                        IconTile { Image(systemName: "hifispeaker.fill") }
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Sonos Keys").font(.system(size: 19, weight: .semibold))
                            Text("Your media keys, your Sonos room.")
                                .font(.system(size: 12)).foregroundStyle(.secondary)
                        }
                    }

                    SettingsCard(title: "Sonos room", icon: "hifispeaker.fill") {
                        VStack(alignment: .leading, spacing: 12) {
                            HStack {
                                Toggle("Manual", isOn: $manual)
                                    .toggleStyle(SettingsToggleStyle(checkbox: true))
                                if model.discovering { ProgressView().controlSize(.small) }
                                Button { model.discoverRooms(speakerIP: manual ? speakerIP : "") } label: {
                                    Image(systemName: "arrow.clockwise")
                                }
                                .help("Refresh Sonos rooms")
                                .disabled(model.discovering || (manual && speakerIP.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty))
                            }
                            if manual {
                                HStack {
                                    Text("Speaker IP")
                                    TextField("192.168.1.100", text: $speakerIP)
                                        .textFieldStyle(.roundedBorder)
                                        .accessibilityLabel("Speaker IP")
                                }
                                Text("Enter any Sonos speaker's IPv4 address, then click Refresh.")
                                    .font(.caption).foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            Picker("Sonos room", selection: roomID) {
                                Text("Choose a room").tag("")
                                if let saved = model.selection, !model.rooms.contains(where: { $0.id == saved.id }) {
                                    Text("\(saved.name) (not found)").tag(saved.id).disabled(true)
                                }
                                ForEach(model.rooms) { Text($0.label(in: model.rooms)).tag($0.id) }
                            }
                            .labelsHidden()
                            .frame(maxWidth: .infinity)
                            if model.needsRoomConfirmation {
                                Text("Choose your room again to confirm the speaker after upgrading.")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            if let error = model.discoveryError {
                                Text(error).font(.caption).foregroundStyle(.red)
                            } else if !model.discovering && model.rooms.isEmpty {
                                Text("No rooms found. Check that Sonos is on your local network.")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            Divider()
                            HStack {
                                Text("Volume step").fontWeight(.medium)
                                Spacer()
                                Text("\(volumeStep)")
                                    .monospacedDigit()
                                    .foregroundStyle(.secondary)
                            }
                            volumeBar
                            HStack {
                                Text("1")
                                Spacer()
                                Text("Drag to change the step")
                                Spacer()
                                Text("20")
                            }
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        }
                    }

                    SettingsCard(title: "Volume sound", icon: "speaker.wave.2.fill") {
                        VStack(alignment: .leading, spacing: 8) {
                            Toggle("Play a sound when volume changes", isOn: Binding(
                                get: { model.volumeSoundEnabled },
                                set: { model.setPlayVolumeSound($0) }
                            ))
                            .toggleStyle(SettingsToggleStyle())
                            Text("Plays the macOS volume sound through \(model.volumeSoundOutputName).")
                                .font(.caption).foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }

                    SettingsCard(title: "Media keys", icon: "keyboard") {
                        VStack(alignment: .leading, spacing: 12) {
                            Text("Modifier keys").font(.system(size: 12, weight: .medium))
                            Text(model.controlsSonosByDefault
                                 ? "Hold all selected keys with a media key to control your Mac."
                                 : "Hold all selected keys with a media key to control Sonos.")
                                .font(.caption).foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                            LazyVGrid(columns: [GridItem(.flexible(), alignment: .leading), GridItem(.flexible(), alignment: .leading)], alignment: .leading, spacing: 12) {
                                ForEach(MediaKeys.modifiers.indices, id: \.self) { index in
                                    let key = MediaKeys.modifiers[index]
                                    Toggle("\(key.symbol)  \(key.name)", isOn: Binding(
                                        get: { modifiers.contains(key.flag) },
                                        set: { selected in
                                            if selected { modifiers.insert(key.flag) }
                                            else if MediaKeys.modifiers.filter({ modifiers.contains($0.flag) }).count > 1 { modifiers.remove(key.flag) }
                                        }
                                    ))
                                    .toggleStyle(SettingsToggleStyle(checkbox: true))
                                }
                            }
                            Divider()
                            Toggle("Control Sonos by default", isOn: $inverted)
                                .toggleStyle(SettingsToggleStyle())
                            if inverted {
                                HStack {
                                    Text("When Mac output is")
                                    Spacer()
                                    Picker("When Mac output is", selection: Binding(
                                        get: { model.sonosOutput?.uid },
                                        set: { uid in model.setSonosOutput(outputChoices.first { $0.uid == uid }) }
                                    )) {
                                        Text("Any output").tag(String?.none)
                                        ForEach(outputChoices, id: \.uid) { Text($0.name).tag(String?.some($0.uid)) }
                                    }
                                    .labelsHidden()
                                    .fixedSize()
                                }
                                Text(model.sonosOutput == nil
                                     ? "Choose the output that feeds your Sonos room to keep media keys on your Mac for other outputs, such as headphones."
                                     : "With any other output, media keys control your Mac. Hold the modifier keys to control Sonos.")
                                    .font(.caption).foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            PanelSection(background: .black.opacity(0.08), padding: 12) {
                                ShortcutRoutingView(room: model.room.isEmpty ? "Choose a room" : model.room,
                                                    audioOutput: model.audioOutputName,
                                                    modifier: model.modifierTitle, inverted: model.controlsSonosByDefault)
                            }
                            .clipShape(RoundedRectangle(cornerRadius: 12))
                            Text("Select at least one key. Caps Lock uses its on/off state. Fn depends on your keyboard.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }

                    SettingsCard(title: "Track info", icon: "music.note") {
                        VStack(alignment: .leading, spacing: 8) {
                            Toggle("Show in media-key HUD", isOn: Binding(
                                get: { model.showTrackInfoInHUD },
                                set: { model.setShowTrackInfo(inHUD: $0, inMenu: model.showTrackInfoInMenu) }
                            ))
                            .toggleStyle(SettingsToggleStyle())
                            Toggle("Show in menu", isOn: Binding(
                                get: { model.showTrackInfoInMenu },
                                set: { model.setShowTrackInfo(inHUD: model.showTrackInfoInHUD, inMenu: $0) }
                            ))
                            .toggleStyle(SettingsToggleStyle())
                            Text("Choose where to show the cover and track details. Turn both off to stop updates.")
                                .font(.caption).foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }

                    SettingsCard(title: "Automatic enable/disable", icon: "network") {
                        VStack(alignment: .leading, spacing: 8) {
                            Toggle("Automatically enable when Sonos is available", isOn: Binding(
                                get: { model.automaticControl },
                                set: { model.setAutomaticControl($0) }
                            ))
                            .toggleStyle(SettingsToggleStyle())
                            Text("Turn media-key control on when your Sonos room is available, and off when it is unavailable.")
                                .font(.caption).foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                            Text("You can still use the menu toggle. Your choice lasts until you change networks.")
                                .font(.caption).foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }

                    SettingsCard(title: "Startup", icon: "power") {
                        VStack(alignment: .leading, spacing: 8) {
                            Toggle("Launch at login", isOn: Binding(
                                get: { model.launchAtLogin },
                                set: { model.setLaunchAtLogin($0) }
                            ))
                            .toggleStyle(SettingsToggleStyle())
                            Text("Open Sonos Keys when you sign in to your Mac.")
                                .font(.caption).foregroundStyle(.secondary)
                            if model.loginApprovalRequired {
                                Button("Allow in Login Items…") { model.openLoginSettings() }
                            }
                            if let error = model.loginError {
                                Text(error).font(.caption).foregroundStyle(.red)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }

                    if let error = model.error {
                        PanelSection(background: .orange.opacity(0.05)) {
                            ErrorView(
                                title: model.permissionPage == nil ? "Sonos Keys needs attention" : "Allow media-key access",
                                message: error,
                                actions: model.permissionPage == nil ? [] : [
                                    .init(title: "Privacy Settings", icon: "lock.shield", perform: model.openPermissionSettings),
                                    .init(title: "Retry media keys", icon: "arrow.clockwise", perform: model.retryMediaKeys)
                                ]
                            )
                        }
                        .clipShape(RoundedRectangle(cornerRadius: 20))
                    }
                }
                .padding(24)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            Divider()
            HStack {
                Text("Changes apply immediately.")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Close") { close() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 16)
        }
        .frame(width: 440, height: min(640, (NSScreen.main?.visibleFrame.height ?? 740) - 100))
        .onChange(of: scenePhase) { phase in
            if phase == .active { model.refreshLoginStatus(); model.refreshAudioOutputs() }
        }
        .onChange(of: speakerIP) { _ in applySettings() }
        .onChange(of: manual) { _ in applySettings() }
        .onChange(of: volumeStep) { _ in applySettings() }
        .onChange(of: modifiers) { _ in applySettings() }
        .onChange(of: inverted) { _ in applySettings() }
        .onAppear {
            speakerIP = model.speakerIP
            manual = !model.speakerIP.isEmpty
            volumeStep = model.volumeStep
            modifiers = model.modifiers
            inverted = model.inverted
            model.refreshLoginStatus()
            model.refreshAudioOutputs()
            loaded = true
            model.discoverRooms(speakerIP: speakerIP)
        }
    }
}
