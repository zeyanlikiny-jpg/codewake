import Combine
import Foundation
import OSLog

/// One ranked row of the Settings priority list.
struct AudioDevicePriorityEntry: Identifiable, Equatable {
    let uid: String
    let displayName: String
    let isConnected: Bool
    let isCurrent: Bool

    var id: String { uid }
}

struct AudioDeviceRoutingPolicy: Equatable, Sendable {
    /// macOS moves the default device by itself when a device connects or
    /// disconnects. A default change this soon after the device list changed is
    /// treated as that reaction, not as the user choosing a device. Erring long
    /// is deliberate: mistaking a system takeover for a manual pick would pin
    /// the wrong device, while the opposite mistake only undoes one choice.
    let systemReactionWindow: TimeInterval
    /// A default change can be reported just before the device list catches up.
    /// If the old default vanishes this soon after a change that looked manual,
    /// the change is reclassified as the system falling back.
    let fallbackHindsightWindow: TimeInterval
    /// More automatic corrections than this inside `correctionBurstWindow`,
    /// with no device list change and no user action in between, means
    /// something else keeps overriding the default. CodeWake then stops
    /// competing until the device list changes or the user acts.
    let correctionBurstLimit: Int
    let correctionBurstWindow: TimeInterval

    static let `default` = AudioDeviceRoutingPolicy(
        systemReactionWindow: 10,
        fallbackHindsightWindow: 2,
        correctionBurstLimit: 4,
        correctionBurstWindow: 10
    )
}

/// Owns one direction of sound routing: the devices the user can pick, the
/// ranking the user configured, and the rule that applies it.
///
/// The rule, in order: a device the user picked by hand stays selected until it
/// disconnects; otherwise the first connected device of the ranking is used;
/// devices outside the ranking are never chosen automatically. Input and
/// output each get their own instance and never influence one another.
@MainActor
final class AudioDeviceRouting: ObservableObject {
    let direction: AudioDeviceDirection

    @Published private(set) var preferences: AudioDeviceRoutingPreferences
    @Published private(set) var devices: [AudioDeviceChoice] = []
    @Published private(set) var currentUID: String?
    @Published private(set) var error: AudioDeviceControllerError?

    private struct ExternalPin {
        let uid: String
        let previousUID: String?
        let at: TimeInterval
    }

    private static let diagnostics = Logger(
        subsystem: "com.kenny.lidlessai",
        category: "audio-routing"
    )

    private let controller: AudioDeviceController
    private let clock: AudioDeviceControllerClock
    private let policy: AudioDeviceRoutingPolicy
    private let persist: (AudioDeviceRoutingPreferences) -> Void
    private var cancellables = Set<AnyCancellable>()

    private var selectionTask: Task<Void, Never>?
    private var queuedManualUID: String?
    private var needsEvaluation = false
    private var observedDefaultUID: String?
    private var observedGeneration: UInt64
    private var lastTopologyChangeAt: TimeInterval
    private var recentExternalPin: ExternalPin?
    private var lastOwnTargetUID: String?
    private var lastOwnSelectionEndedAt: TimeInterval?
    private var automaticCorrections: [TimeInterval] = []
    private var automationSuspended = false

    init(
        direction: AudioDeviceDirection,
        preferences: AudioDeviceRoutingPreferences,
        persist: @escaping (AudioDeviceRoutingPreferences) -> Void,
        controller: AudioDeviceController? = nil,
        clock: AudioDeviceControllerClock = .system,
        policy: AudioDeviceRoutingPolicy = .default
    ) {
        let controller = controller ?? AudioDeviceController(direction: direction)
        self.direction = direction
        self.preferences = preferences.sanitized()
        self.persist = persist
        self.controller = controller
        self.clock = clock
        self.policy = policy
        observedDefaultUID = controller.defaultUID
        observedGeneration = controller.topologyGeneration
        // Launch counts as a device list change: whatever default macOS chose
        // while CodeWake was not running is not a manual choice made now.
        lastTopologyChangeAt = clock.now()
        devices = controller.availableDevices
        currentUID = controller.defaultUID
        error = controller.lastError

        controller.$availableDevices
            .removeDuplicates()
            .sink { [weak self] devices in
                guard let self else { return }
                self.devices = devices
                self.refreshLastKnownNames(from: devices)
            }
            .store(in: &cancellables)
        controller.$defaultUID
            .removeDuplicates()
            .sink { [weak self] uid in self?.currentUID = uid }
            .store(in: &cancellables)
        controller.$lastError
            .removeDuplicates()
            .sink { [weak self] error in self?.error = error }
            .store(in: &cancellables)
        controller.onSettled = { [weak self] in self?.controllerDidSettle() }

        refreshLastKnownNames(from: controller.availableDevices)
        evaluate()
    }

    deinit {
        selectionTask?.cancel()
    }

    // MARK: Presentation

    var isAutomationActive: Bool { preferences.isAutomationActive }

    /// The connected device the user pinned by hand, if any.
    var manualUID: String? { preferences.manualUID }

    /// Devices that can be chosen right now, in display order.
    var selectableDevices: [AudioDeviceChoice] {
        devices.filter(\.isAvailable)
    }

    var currentDisplayName: String? {
        guard let currentUID else { return nil }
        return displayName(for: currentUID)
    }

    var priorityEntries: [AudioDevicePriorityEntry] {
        preferences.priority.map { selection in
            let live = devices.first { $0.uid == selection.uid && $0.isAvailable }
            return AudioDevicePriorityEntry(
                uid: selection.uid,
                displayName: live?.displayName
                    ?? (selection.lastKnownName.isEmpty
                        ? selection.uid
                        : selection.lastKnownName),
                isConnected: live != nil,
                isCurrent: selection.uid == currentUID
            )
        }
    }

    /// Connected devices that are not ranked yet.
    var unrankedDevices: [AudioDeviceChoice] {
        let ranked = Set(preferences.priority.map(\.uid))
        return selectableDevices.filter { !ranked.contains($0.uid) }
    }

    var canAddPriority: Bool {
        preferences.priority.count < AudioDeviceRoutingPreferences.maximumPriorityCount
    }

    func displayName(for uid: String) -> String? {
        if let known = devices.first(where: { $0.uid == uid }) {
            return known.displayName
        }
        guard let stored = preferences.priority.first(where: { $0.uid == uid }),
              !stored.lastKnownName.isEmpty else { return nil }
        return stored.lastKnownName
    }

    // MARK: User actions

    func refresh() {
        if selectionTask == nil { controller.dismissSelectionFailure() }
        controller.refresh()
    }

    /// The user picked a device. It takes effect immediately and, while the
    /// ranking is being applied, outranks the whole list until it disconnects.
    func select(uid: String) {
        let uid = uid.trimmingCharacters(in: .whitespacesAndNewlines)
        guard controller.availableDevices.contains(where: {
            $0.uid == uid && $0.isAvailable
        }) else { return }

        noteUserAction()
        if preferences.isAutomationActive {
            updatePreferences { $0.manualUID = uid }
        }
        startSelection(uid, automatic: false)
    }

    /// Drops the manual pin and goes back to the ranking.
    func resumeAutomaticSelection() {
        guard preferences.manualUID != nil else { return }
        noteUserAction()
        updatePreferences { $0.manualUID = nil }
        evaluate()
    }

    func setFollowsPriority(_ enabled: Bool) {
        guard preferences.followsPriority != enabled else { return }
        noteUserAction()
        updatePreferences { $0.followsPriority = enabled }
        evaluate()
    }

    func addPriority(uid: String) {
        guard canAddPriority,
              !preferences.priority.contains(where: { $0.uid == uid }),
              let device = controller.availableDevices.first(where: {
                  $0.uid == uid && $0.isAvailable
              }) else { return }
        noteUserAction()
        updatePreferences {
            $0.priority.append(AudioDeviceSelection(
                uid: device.uid,
                lastKnownName: device.displayName
            ))
        }
        evaluate()
    }

    func removePriority(uid: String) {
        guard preferences.priority.contains(where: { $0.uid == uid }) else { return }
        noteUserAction()
        updatePreferences { $0.priority.removeAll { $0.uid == uid } }
        evaluate()
    }

    /// Moves a ranked device up (`offset < 0`) or down (`offset > 0`).
    func movePriority(uid: String, by offset: Int) {
        guard let index = preferences.priority.firstIndex(where: { $0.uid == uid }) else {
            return
        }
        let destination = min(
            max(index + offset, 0),
            preferences.priority.count - 1
        )
        guard destination != index else { return }
        noteUserAction()
        updatePreferences {
            let moved = $0.priority.remove(at: index)
            $0.priority.insert(moved, at: destination)
        }
        evaluate()
    }

    // MARK: Applying the rule

    private func controllerDidSettle() {
        let now = safeNow()
        let generation = controller.topologyGeneration
        if generation != observedGeneration {
            observedGeneration = generation
            lastTopologyChangeAt = now
            automaticCorrections.removeAll()
            automationSuspended = false
        }
        guard selectionTask == nil else {
            needsEvaluation = true
            return
        }

        let current = controller.defaultUID
        if current != observedDefaultUID {
            let previous = observedDefaultUID
            observedDefaultUID = current
            noteDefaultChangedElsewhere(from: previous, to: current, at: now)
        }
        reconsiderRecentExternalPin(at: now)
        evaluate()
    }

    /// The default moved without CodeWake asking. When nothing about the
    /// device list explains it, the user chose it in System Settings or Control
    /// Center, and that counts as a manual pick just like one made here.
    private func noteDefaultChangedElsewhere(
        from previous: String?,
        to current: String?,
        at now: TimeInterval
    ) {
        guard preferences.isAutomationActive, let current else { return }
        let devices = controller.availableDevices
        let live = Set(devices.lazy.filter(\.isAvailable).map(\.uid))
        guard live.contains(current) else { return }
        guard now - lastTopologyChangeAt >= policy.systemReactionWindow,
              !devices.contains(where: { $0.stability == .reconnecting }) else { return }
        if let previous, !live.contains(previous) { return }
        // A late confirmation of CodeWake's own selection is not a user choice.
        if current == lastOwnTargetUID,
           let endedAt = lastOwnSelectionEndedAt,
           now - endedAt < policy.systemReactionWindow {
            return
        }

        updatePreferences { $0.manualUID = current }
        recentExternalPin = ExternalPin(uid: current, previousUID: previous, at: now)
        automaticCorrections.removeAll()
        automationSuspended = false
    }

    private func reconsiderRecentExternalPin(at now: TimeInterval) {
        guard let pin = recentExternalPin else { return }
        guard now - pin.at <= policy.fallbackHindsightWindow else {
            recentExternalPin = nil
            return
        }
        guard let previous = pin.previousUID,
              !controller.availableDevices.contains(where: {
                  $0.uid == previous && $0.isAvailable
              }) else { return }
        recentExternalPin = nil
        if preferences.manualUID == pin.uid {
            updatePreferences { $0.manualUID = nil }
        }
    }

    private func evaluate() {
        guard selectionTask == nil else {
            needsEvaluation = true
            return
        }
        let devices = controller.availableDevices
        let resolution = AudioDevicePriorityResolver.resolve(
            preferences: preferences,
            currentUID: controller.defaultUID,
            liveUIDs: Set(devices.lazy.filter(\.isAvailable).map(\.uid)),
            reconnectingUIDs: Set(devices.lazy.filter {
                !$0.isAvailable && $0.stability == .reconnecting
            }.map(\.uid)),
            unstableUIDs: Set(devices.lazy.filter {
                $0.isAvailable && $0.stability == .unstable
            }.map(\.uid))
        )
        if resolution.releasesManualSelection {
            updatePreferences { $0.manualUID = nil }
        }

        switch resolution.decision {
        case .hold:
            return
        case .keep:
            // The default is where the rule wants it, so an earlier failed
            // attempt no longer describes anything the user can see.
            if preferences.isAutomationActive { controller.dismissSelectionFailure() }
        case .select(let uid):
            guard allowsAutomaticCorrection(at: safeNow()) else { return }
            startSelection(uid, automatic: true)
        }
    }

    private func allowsAutomaticCorrection(at now: TimeInterval) -> Bool {
        guard !automationSuspended else { return false }
        automaticCorrections.removeAll {
            now - $0 > policy.correctionBurstWindow || now < $0
        }
        guard automaticCorrections.count < policy.correctionBurstLimit else {
            automationSuspended = true
            Self.diagnostics.notice(
                "event=automation_suspended direction=\(self.direction.rawValue, privacy: .public)"
            )
            return false
        }
        automaticCorrections.append(now)
        return true
    }

    private func startSelection(_ uid: String, automatic: Bool) {
        guard selectionTask == nil else {
            if automatic {
                needsEvaluation = true
            } else {
                queuedManualUID = uid
            }
            return
        }

        lastOwnTargetUID = uid
        let controller = controller
        selectionTask = Task { @MainActor [weak self] in
            let succeeded: Bool
            do {
                try await controller.select(uid: uid)
                succeeded = true
            } catch {
                // The controller publishes a stable error category; routing
                // only needs to know whether the default is where it asked.
                succeeded = false
            }
            self?.finishSelection(succeeded: succeeded)
        }
    }

    private func finishSelection(succeeded: Bool) {
        let now = safeNow()
        selectionTask = nil
        lastOwnSelectionEndedAt = now
        observedDefaultUID = controller.defaultUID
        if controller.topologyGeneration != observedGeneration {
            observedGeneration = controller.topologyGeneration
            lastTopologyChangeAt = now
        }

        if let queued = queuedManualUID {
            queuedManualUID = nil
            startSelection(queued, automatic: false)
            return
        }
        // A failure is not retried on its own. Something has to change first,
        // which arrives here as a settle that happened during the attempt.
        guard succeeded || needsEvaluation else { return }
        needsEvaluation = false
        evaluate()
    }

    private func noteUserAction() {
        automaticCorrections.removeAll()
        automationSuspended = false
        recentExternalPin = nil
    }

    // MARK: Preferences

    private func updatePreferences(
        _ mutate: (inout AudioDeviceRoutingPreferences) -> Void
    ) {
        var updated = preferences
        mutate(&updated)
        updated = updated.sanitized()
        guard updated != preferences else { return }
        preferences = updated
        persist(updated)
    }

    private func refreshLastKnownNames(from devices: [AudioDeviceChoice]) {
        updatePreferences { preferences in
            for index in preferences.priority.indices {
                guard let live = devices.first(where: {
                    $0.uid == preferences.priority[index].uid && $0.isAvailable
                }) else { continue }
                preferences.priority[index].lastKnownName = live.displayName
            }
        }
    }

    private func safeNow() -> TimeInterval {
        let value = clock.now()
        return value.isFinite && value >= 0 ? value : 0
    }
}

/// Canonical English text for a routing problem. The catalog key is the English
/// sentence, matching the rest of the app's notices.
enum AudioDeviceNotice {
    static func canonical(for error: AudioDeviceControllerError?) -> String? {
        switch error {
        case nil, .switchAlreadyInProgress:
            return nil
        case .targetUnavailable:
            return "The selected device is no longer available."
        case .targetBecameUnavailable:
            return "The device became unavailable before switching."
        case .targetUnstable:
            return "The device is unstable. Try again when it is ready."
        case .topologyChanged:
            return "Sound devices changed. Please try again."
        case .refreshFailed:
            return "Couldn’t read the available sound devices."
        case .observationFailed:
            return "Couldn’t monitor sound device changes. The list refreshes when the menu opens."
        case .setFailed:
            return "Couldn’t switch the sound device."
        case .confirmationTimedOut:
            return "macOS didn’t confirm the device change."
        }
    }
}
