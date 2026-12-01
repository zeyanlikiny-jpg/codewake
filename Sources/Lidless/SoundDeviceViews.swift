import SwiftUI

// MARK: - Menu

/// Two independent pickers, one for the system input and one for the system
/// output. Choosing a device in one never touches the other.
struct SoundDeviceQuickPick: View {
    @EnvironmentObject var state: AppState

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Sound")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.secondary)

            SoundDevicePickerRow(routing: state.audioInputRouting)
            SoundDevicePickerRow(routing: state.audioOutputRouting)
        }
    }
}

private struct SoundDevicePickerRow: View {
    /// Longest device name shown on the collapsed picker. The open menu always
    /// lists full names.
    private static let collapsedNameLimit = 26

    @EnvironmentObject var state: AppState
    @ObservedObject var routing: AudioDeviceRouting

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Image(systemName: iconName)
                    .foregroundStyle(.secondary)
                    .frame(width: 16)
                Text(title)
                    .font(.callout)
                if routing.isAutomationActive {
                    Text(routing.manualUID == nil
                         ? LocalizedStringKey("Auto")
                         : LocalizedStringKey("Manual"))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Capsule().fill(.quaternary))
                }
                Spacer(minLength: 8)
                Menu {
                    menuItems
                } label: {
                    Text(verbatim: collapsedName)
                        .font(.callout)
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .accessibilityLabel(Text(verbatim: accessibilityLabel))
            }

            if let notice {
                Label {
                    Text(verbatim: notice)
                        .fixedSize(horizontal: false, vertical: true)
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill")
                }
                .font(.caption)
                .foregroundStyle(.orange)
            }
        }
    }

    @ViewBuilder
    private var menuItems: some View {
        ForEach(routing.selectableDevices) { device in
            // A toggle renders as a checkmarked menu item. Choosing the device
            // that is already current is still a manual pick.
            Toggle(isOn: Binding(
                get: { device.uid == routing.currentUID },
                set: { _ in routing.select(uid: device.uid) }
            )) {
                Text(verbatim: device.displayName)
            }
        }
        if routing.isAutomationActive {
            Divider()
            Button("Follow Priority Order") {
                routing.resumeAutomaticSelection()
            }
            .disabled(routing.manualUID == nil)
        }
        Divider()
        Button("Set Device Priority…") {
            MenuBarExtraPanel.dismiss()
            state.showSettings()
        }
    }

    private var title: LocalizedStringKey {
        routing.direction == .input ? "Input" : "Output"
    }

    private var iconName: String {
        routing.direction == .input ? "mic.fill" : "speaker.wave.2.fill"
    }

    private var currentName: String {
        routing.currentDisplayName ?? localized("No device")
    }

    private var collapsedName: String {
        let name = currentName
        guard name.count > Self.collapsedNameLimit else { return name }
        let head = name.prefix(Self.collapsedNameLimit / 2)
        let tail = name.suffix(Self.collapsedNameLimit / 2 - 1)
        return "\(head)…\(tail)"
    }

    private var accessibilityLabel: String {
        switch routing.direction {
        case .input:
            return L10n.format(
                "audio.device.current.input",
                defaultValue: "Input device: %@",
                language: state.appLanguage,
                currentName
            )
        case .output:
            return L10n.format(
                "audio.device.current.output",
                defaultValue: "Output device: %@",
                language: state.appLanguage,
                currentName
            )
        }
    }

    private var notice: String? {
        AudioDeviceNotice.canonical(for: routing.error).map(localized)
    }

    private func localized(_ value: String) -> String {
        L10n.string(value, defaultValue: value, language: state.appLanguage)
    }
}

// MARK: - Settings

/// The ranked device list for one direction. Rank one is the device CodeWake
/// prefers; lower ranks take over only while every device above is away.
struct SoundDevicePrioritySection: View {
    @EnvironmentObject var state: AppState
    @ObservedObject var routing: AudioDeviceRouting

    var body: some View {
        Section(sectionTitle) {
            Toggle(toggleTitle, isOn: Binding(
                get: { routing.preferences.followsPriority },
                set: { routing.setFollowsPriority($0) }
            ))

            let entries = routing.priorityEntries
            if entries.isEmpty {
                Text("No devices yet. Add the ones you prefer, most preferred first.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(Array(entries.enumerated()), id: \.element.id) { index, entry in
                    priorityRow(entry, index: index, count: entries.count)
                }
            }

            Menu(addTitle) {
                ForEach(routing.unrankedDevices) { device in
                    Button {
                        routing.addPriority(uid: device.uid)
                    } label: {
                        Text(verbatim: device.displayName)
                    }
                }
            }
            .disabled(routing.unrankedDevices.isEmpty || !routing.canAddPriority)

            if routing.isAutomationActive, let manualName {
                HStack(spacing: 8) {
                    Text(verbatim: L10n.format(
                        "audio.device.manual.pinned",
                        defaultValue: "Manually selected: %@",
                        language: state.appLanguage,
                        manualName
                    ))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    Spacer(minLength: 8)
                    Button("Use Priority Order") {
                        routing.resumeAutomaticSelection()
                    }
                }
                .font(.callout)
            }

            Text(explanation)
                .font(.callout)
                .foregroundStyle(.secondary)

            if routing.direction == .output {
                Text("CodeWake changes only the macOS default devices. Apps that use a fixed device may not follow.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func priorityRow(
        _ entry: AudioDevicePriorityEntry,
        index: Int,
        count: Int
    ) -> some View {
        HStack(spacing: 8) {
            Text(verbatim: "\(index + 1)")
                .font(.callout.monospacedDigit().weight(.semibold))
                .foregroundStyle(.secondary)
                .frame(width: 20, alignment: .trailing)

            VStack(alignment: .leading, spacing: 1) {
                Text(verbatim: entry.displayName)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .foregroundStyle(entry.isConnected ? .primary : .secondary)
                if entry.isCurrent {
                    Text("In use")
                        .font(.caption)
                        .foregroundStyle(.green)
                } else if !entry.isConnected {
                    Text("Not connected")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Spacer(minLength: 8)

            Button {
                routing.movePriority(uid: entry.uid, by: -1)
            } label: {
                Image(systemName: "chevron.up")
            }
            .disabled(index == 0)
            .help("Move up")
            .accessibilityLabel("Move up")

            Button {
                routing.movePriority(uid: entry.uid, by: 1)
            } label: {
                Image(systemName: "chevron.down")
            }
            .disabled(index == count - 1)
            .help("Move down")
            .accessibilityLabel("Move down")

            Button {
                routing.removePriority(uid: entry.uid)
            } label: {
                Image(systemName: "minus.circle")
            }
            .help("Remove from list")
            .accessibilityLabel("Remove from list")
        }
        .buttonStyle(.borderless)
    }

    private var manualName: String? {
        routing.manualUID.flatMap(routing.displayName(for:))
    }

    private var sectionTitle: LocalizedStringKey {
        routing.direction == .input ? "Input priority" : "Output priority"
    }

    private var toggleTitle: LocalizedStringKey {
        routing.direction == .input
            ? "Automatically use the highest-priority input"
            : "Automatically use the highest-priority output"
    }

    private var addTitle: LocalizedStringKey {
        routing.direction == .input ? "Add Input Device…" : "Add Output Device…"
    }

    private var explanation: LocalizedStringKey {
        routing.direction == .input
            ? "The first connected device in the list is used. A device you pick by hand stays selected until it disconnects. Changing the input never changes the output."
            : "Works the same way as the input list, and independently of it."
    }
}
