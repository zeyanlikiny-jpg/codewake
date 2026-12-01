import Combine
import CoreAudio
import Foundation
import OSLog

enum AudioDeviceStability: String, Equatable, Sendable {
    case stable
    case reconnecting
    case unstable
}

struct AudioDeviceChoice: Identifiable, Equatable, Sendable {
    let uid: String
    let displayName: String
    let isAvailable: Bool
    let stability: AudioDeviceStability

    init(
        uid: String,
        displayName: String,
        isAvailable: Bool,
        stability: AudioDeviceStability = .stable
    ) {
        self.uid = uid
        self.displayName = displayName
        self.isAvailable = isAvailable
        self.stability = stability
    }

    var id: String { uid }
}

enum AudioDeviceControllerError: Error, Equatable {
    case switchAlreadyInProgress
    case targetUnavailable
    case targetBecameUnavailable
    case targetUnstable
    case topologyChanged
    case refreshFailed
    case setFailed
    case confirmationTimedOut
    case observationFailed

    /// Whether this describes one selection attempt rather than the standing
    /// health of device reading and observation.
    var isSelectionFailure: Bool {
        switch self {
        case .switchAlreadyInProgress, .targetUnavailable,
             .targetBecameUnavailable, .targetUnstable, .topologyChanged,
             .setFailed, .confirmationTimedOut:
            return true
        case .refreshFailed, .observationFailed:
            return false
        }
    }
}

struct AudioDeviceSnapshot: Equatable, Sendable {
    /// HAL object IDs are transient and valid only in the sampled generation.
    let objectID: UInt32
    let uid: String
    let displayName: String
    let transportType: UInt32
    let hasStreams: Bool
    let isAlive: Bool
    let canBeDefault: Bool
    let isHidden: Bool
}

struct AudioDeviceTopologySample: Equatable, Sendable {
    let devices: [AudioDeviceSnapshot]
    let defaultUID: String?
}

enum AudioDeviceSystemEvent: Hashable, Sendable {
    case devicesChanged
    case defaultChanged
}

final class AudioDeviceObservation {
    private var cancellation: (() -> Void)?

    init(cancellation: @escaping () -> Void) {
        self.cancellation = cancellation
    }

    func cancel() {
        cancellation?()
        cancellation = nil
    }

    deinit { cancel() }
}

/// The setter is bound to one transient object ID and verifies its UID before
/// writing. A re-enumerated device is never selected by an implicit remap.
struct AudioDeviceClient {
    let readTopology: () throws -> AudioDeviceTopologySample
    let setDefault: (_ objectID: UInt32, _ expectedUID: String) throws -> Void
    let observeChanges: (@escaping (AudioDeviceSystemEvent) -> Void) throws
        -> AudioDeviceObservation

    static func system(_ direction: AudioDeviceDirection) -> AudioDeviceClient {
        AudioDeviceClient(
            readTopology: { try CoreAudioDeviceSystem.readTopology(direction) },
            setDefault: { objectID, expectedUID in
                try CoreAudioDeviceSystem.setDefault(
                    objectID: objectID,
                    expectedUID: expectedUID,
                    direction: direction
                )
            },
            observeChanges: { handler in
                try CoreAudioDeviceSystem.observeChanges(direction, handler)
            }
        )
    }
}

struct AudioDeviceControllerClock {
    let now: () -> TimeInterval
    let sleep: (TimeInterval) async -> Void

    static let system = AudioDeviceControllerClock(
        now: { ProcessInfo.processInfo.systemUptime },
        sleep: { seconds in
            let bounded = min(max(seconds, 0), Double(UInt64.max) / 1_000_000_000)
            try? await Task.sleep(nanoseconds: UInt64(bounded * 1_000_000_000))
        }
    )
}

struct AudioDeviceStabilityPolicy: Equatable, Sendable {
    let eventCoalesce: TimeInterval
    let reconnectWindow: TimeInterval
    let flapWindow: TimeInterval
    let recoveryQuiet: TimeInterval
    let recoveryProbeGap: TimeInterval
    let confirmationTimeout: TimeInterval
    let successStability: TimeInterval

    static let `default` = AudioDeviceStabilityPolicy(
        eventCoalesce: 0.2,
        reconnectWindow: 2,
        flapWindow: 20,
        recoveryQuiet: 15,
        recoveryProbeGap: 0.5,
        confirmationTimeout: 2,
        successStability: 0.5
    )
}

struct AudioDeviceDiagnosticEvent: Equatable, Sendable {
    enum Kind: String, Equatable, Sendable {
        case observationStarted
        case observationFailed
        case topologyBatch
        case reconnecting
        case unstable
        case recovered
        case switchStarted
        case setterIssued
        case switchSucceeded
        case switchFailed
    }

    enum Reason: String, Equatable, Sendable {
        case none
        case devicesChanged
        case objectReenumerated
        case duplicateUID
        case readFailed
        case topologyDrift
        case unavailable
        case setFailed
        case confirmationTimedOut
    }

    let kind: Kind
    let reason: Reason
    let generation: UInt64
    let attempt: UInt64?
    let direction: AudioDeviceDirection
    let flapCount: Int?
}

struct AudioDeviceDiagnosticLogger {
    let emit: (AudioDeviceDiagnosticEvent) -> Void

    static let system: AudioDeviceDiagnosticLogger = {
        let logger = Logger(subsystem: "com.kenny.lidlessai", category: "audio-device")
        return AudioDeviceDiagnosticLogger { event in
            // Never log names, UIDs, object IDs, or raw OSStatus values.
            logger.info(
                "event=\(event.kind.rawValue, privacy: .public) reason=\(event.reason.rawValue, privacy: .public) direction=\(event.direction.rawValue, privacy: .public) generation=\(event.generation, privacy: .public) attempt=\(event.attempt ?? 0, privacy: .public) flap_count=\(event.flapCount ?? 0, privacy: .public)"
            )
        }
    }()
}

@MainActor
final class AudioDeviceController: ObservableObject {
    @Published private(set) var availableDevices: [AudioDeviceChoice] = []
    @Published private(set) var defaultUID: String?
    @Published private(set) var topologyGeneration: UInt64 = 0
    @Published private(set) var isSwitching = false
    @Published private(set) var lastError: AudioDeviceControllerError?

    let direction: AudioDeviceDirection

    /// Called after the controller finishes digesting a system change, once
    /// `availableDevices` and `defaultUID` agree with each other. It can fire
    /// while `select(uid:)` is suspended, so a caller awaiting a selection
    /// should look again when that selection returns.
    var onSettled: (() -> Void)?

    private struct LiveDevice: Equatable {
        let objectID: UInt32
        let uid: String
        let displayName: String

        var choice: AudioDeviceChoice {
            AudioDeviceChoice(uid: uid, displayName: displayName, isAvailable: true)
        }
    }

    private struct NormalizedTopology {
        let uniqueDevices: [String: LiveDevice]
        let ambiguousUIDs: Set<String>
        let namesByUID: [String: String]
    }

    private struct PendingConfirmation {
        let attempt: UInt64
        let targetUID: String
        let continuation: CheckedContinuation<Bool, Never>
    }

    private let client: AudioDeviceClient
    private let policy: AudioDeviceStabilityPolicy
    private let clock: AudioDeviceControllerClock
    private let logger: AudioDeviceDiagnosticLogger
    private let automaticallyObserves: Bool

    private var observation: AudioDeviceObservation?
    private var observationFailed = false
    private var hasInitialTopology = false
    private var liveDevices: [String: LiveDevice] = [:]
    private var ambiguousUIDs: Set<String> = []
    private var knownChoices: [String: AudioDeviceChoice] = [:]
    private var reconnectingUIDs: Set<String> = []
    private var cycleOpenUIDs: Set<String> = []
    private var cycleCompletions: [String: [TimeInterval]] = [:]
    private var unstableUIDs: Set<String> = []
    private var topologyEventEpoch: UInt64 = 0
    private var defaultRevision: UInt64 = 0
    private var nextAttempt: UInt64 = 0

    private var deviceBatchToken: UUID?
    private var deviceBatchTask: Task<Void, Never>?
    private var defaultArbitrationToken: UUID?
    private var defaultArbitrationTask: Task<Void, Never>?
    private var deferredDefaultCandidate: String??
    private var lossTokens: [String: UUID] = [:]
    private var lossTasks: [String: Task<Void, Never>] = [:]
    private var recoveryTokens: [String: UUID] = [:]
    private var recoveryTasks: [String: Task<Void, Never>] = [:]
    private var confirmationTask: Task<Void, Never>?
    private var pendingConfirmation: PendingConfirmation?

    init(
        direction: AudioDeviceDirection = .input,
        client: AudioDeviceClient? = nil,
        policy: AudioDeviceStabilityPolicy = .default,
        clock: AudioDeviceControllerClock = .system,
        logger: AudioDeviceDiagnosticLogger = .system,
        automaticallyObserves: Bool = true
    ) {
        self.direction = direction
        self.client = client ?? .system(direction)
        self.policy = policy
        self.clock = clock
        self.logger = logger
        self.automaticallyObserves = automaticallyObserves

        if automaticallyObserves { startObservationIfNeeded() }
        refresh()
    }

    deinit {
        observation?.cancel()
        deviceBatchTask?.cancel()
        defaultArbitrationTask?.cancel()
        confirmationTask?.cancel()
        lossTasks.values.forEach { $0.cancel() }
        recoveryTasks.values.forEach { $0.cancel() }
    }

    func refresh() {
        startObservationIfNeeded()
        do {
            let sample = try client.readTopology()
            applyTopology(sample)
            publishDefault(sample.defaultUID, respectingReconnectGrace: true)
            restoreReadHealthError()
        } catch {
            publishError(.refreshFailed)
            log(.topologyBatch, reason: .readFailed)
            return
        }
        onSettled?()
    }

    /// Forgets the outcome of the last failed selection. Standing problems
    /// with reading or observing devices are left in place.
    func dismissSelectionFailure() {
        guard !isSwitching, lastError?.isSelectionFailure == true else { return }
        publishError(observationFailed ? .observationFailed : nil)
    }

    /// Makes `targetUID` the default device for this direction. It never
    /// retries and never falls back to another device; the caller decides what
    /// happens after a failure. Whether some app is using the current device
    /// is deliberately not consulted: like System Settings, a selection takes
    /// effect immediately.
    func select(uid targetUID: String) async throws {
        guard !isSwitching else { throw record(.switchAlreadyInProgress) }

        nextAttempt &+= 1
        if nextAttempt == 0 { nextAttempt = 1 }
        let attempt = nextAttempt
        publishSwitching(true)
        log(.switchStarted, attempt: attempt)
        defer { publishSwitching(false) }

        let preflight: AudioDeviceTopologySample
        do {
            preflight = try client.readTopology()
            applyTopology(preflight)
            publishDefault(preflight.defaultUID, respectingReconnectGrace: true)
        } catch {
            throw fail(.refreshFailed, attempt: attempt, reason: .readFailed)
        }

        let normalized = normalize(preflight)
        if normalized.ambiguousUIDs.contains(targetUID) {
            throw fail(.targetUnstable, attempt: attempt, reason: .topologyDrift)
        }
        guard let target = normalized.uniqueDevices[targetUID] else {
            throw fail(.targetUnavailable, attempt: attempt, reason: .unavailable)
        }
        if preflight.defaultUID == targetUID {
            publishDefault(targetUID, respectingReconnectGrace: false)
            publishError(observationFailed ? .observationFailed : nil)
            log(.switchSucceeded, attempt: attempt)
            return
        }

        log(.setterIssued, attempt: attempt)
        do {
            try client.setDefault(target.objectID, targetUID)
        } catch {
            throw fail(.setFailed, attempt: attempt, reason: .setFailed)
        }

        let initiallyConfirmed: Bool
        if let sample = try? client.readTopology(), sample.defaultUID == targetUID {
            applyTopology(sample)
            publishDefault(targetUID, respectingReconnectGrace: false)
            initiallyConfirmed = true
        } else {
            initiallyConfirmed = await waitForConfirmation(
                attempt: attempt,
                targetUID: targetUID
            )
        }
        guard initiallyConfirmed else {
            if liveDevices[targetUID] == nil {
                throw fail(
                    .targetBecameUnavailable,
                    attempt: attempt,
                    reason: .unavailable
                )
            }
            throw fail(
                .confirmationTimedOut,
                attempt: attempt,
                reason: .confirmationTimedOut
            )
        }

        let first = try readAndValidateTarget(
            uid: targetUID,
            objectID: target.objectID,
            attempt: attempt
        )
        applyTopology(first)
        publishDefault(first.defaultUID, respectingReconnectGrace: false)
        let stableDefaultRevision = defaultRevision

        await clock.sleep(policy.successStability)
        guard !Task.isCancelled else {
            throw fail(.topologyChanged, attempt: attempt, reason: .topologyDrift)
        }

        let second = try readAndValidateTarget(
            uid: targetUID,
            objectID: target.objectID,
            attempt: attempt
        )
        guard defaultRevision == stableDefaultRevision else {
            throw fail(.topologyChanged, attempt: attempt, reason: .topologyDrift)
        }
        applyTopology(second)
        publishDefault(second.defaultUID, respectingReconnectGrace: false)
        publishError(observationFailed ? .observationFailed : nil)
        log(.switchSucceeded, attempt: attempt)
    }

    /// The selection holds only while the same device instance is still the
    /// default. Unrelated devices coming and going do not invalidate it.
    private func readAndValidateTarget(
        uid: String,
        objectID: UInt32,
        attempt: UInt64
    ) throws -> AudioDeviceTopologySample {
        let sample: AudioDeviceTopologySample
        do {
            sample = try client.readTopology()
        } catch {
            throw fail(.refreshFailed, attempt: attempt, reason: .readFailed)
        }
        let normalized = normalize(sample)
        guard let target = normalized.uniqueDevices[uid] else {
            throw fail(.targetBecameUnavailable, attempt: attempt, reason: .unavailable)
        }
        guard !normalized.ambiguousUIDs.contains(uid),
              target.objectID == objectID,
              sample.defaultUID == uid else {
            throw fail(.topologyChanged, attempt: attempt, reason: .topologyDrift)
        }
        return sample
    }

    private func handleSystemEvent(_ event: AudioDeviceSystemEvent) {
        switch event {
        case .devicesChanged:
            topologyEventEpoch &+= 1
            restartRecoveryTimers()
            if defaultArbitrationTask != nil {
                defaultArbitrationTask?.cancel()
                defaultArbitrationTask = nil
                defaultArbitrationToken = nil
            }
            scheduleDeviceBatchIfNeeded()
        case .defaultChanged:
            if deviceBatchTask == nil { scheduleDefaultArbitrationIfNeeded() }
        }
    }

    /// Fixed window: later events join it rather than resetting it, so a
    /// notification storm cannot starve the topology read.
    private func scheduleDeviceBatchIfNeeded() {
        guard deviceBatchTask == nil else { return }
        let token = UUID()
        deviceBatchToken = token
        deviceBatchTask = Task { [weak self, clock, policy] in
            await clock.sleep(policy.eventCoalesce)
            guard !Task.isCancelled else { return }
            self?.consumeDeviceBatch(token: token)
        }
    }

    private func consumeDeviceBatch(token: UUID) {
        guard deviceBatchToken == token else { return }
        deviceBatchToken = nil
        deviceBatchTask = nil
        do {
            let sample = try client.readTopology()
            applyTopology(sample)
            publishDefault(sample.defaultUID, respectingReconnectGrace: true)
            restoreReadHealthError()
            log(.topologyBatch, reason: .devicesChanged)
            onSettled?()
        } catch {
            publishError(.refreshFailed)
            log(.topologyBatch, reason: .readFailed)
        }
    }

    /// Pure default changes wait at most 200ms. A devices event arriving in
    /// that window cancels this path and owns the joint topology publication.
    private func scheduleDefaultArbitrationIfNeeded() {
        guard defaultArbitrationTask == nil else { return }
        let token = UUID()
        defaultArbitrationToken = token
        defaultArbitrationTask = Task { [weak self, clock, policy] in
            await clock.sleep(policy.eventCoalesce)
            guard !Task.isCancelled else { return }
            self?.consumeDefaultArbitration(token: token)
        }
    }

    private func consumeDefaultArbitration(token: UUID) {
        guard defaultArbitrationToken == token else { return }
        defaultArbitrationToken = nil
        defaultArbitrationTask = nil
        do {
            let sample = try client.readTopology()
            applyTopology(sample)
            publishDefault(sample.defaultUID, respectingReconnectGrace: true)
            restoreReadHealthError()
            onSettled?()
        } catch {
            publishError(.refreshFailed)
        }
    }

    private func applyTopology(_ sample: AudioDeviceTopologySample) {
        let normalized = normalize(sample)
        let previousDevices = liveDevices
        let previousAmbiguous = ambiguousUIDs

        if !hasInitialTopology {
            liveDevices = normalized.uniqueDevices
            ambiguousUIDs = normalized.ambiguousUIDs
            normalized.uniqueDevices.values.forEach { knownChoices[$0.uid] = $0.choice }
            normalized.namesByUID.forEach { uid, name in
                if knownChoices[uid] == nil {
                    knownChoices[uid] = AudioDeviceChoice(
                        uid: uid,
                        displayName: name,
                        isAvailable: false,
                        stability: .unstable
                    )
                }
            }
            hasInitialTopology = true
            advanceTopologyGeneration()
            rebuildPublishedChoices()
            return
        }

        let now = safeNow()
        var topologyChanged = previousAmbiguous != normalized.ambiguousUIDs

        for (uid, oldDevice) in previousDevices {
            guard let newDevice = normalized.uniqueDevices[uid] else {
                topologyChanged = true
                knownChoices[uid] = oldDevice.choice
                cycleOpenUIDs.insert(uid)
                if normalized.ambiguousUIDs.contains(uid) {
                    beginReconnectGrace(uid: uid)
                    log(.unstable, reason: .duplicateUID)
                } else {
                    beginReconnectGrace(uid: uid)
                }
                continue
            }
            if oldDevice.objectID != newDevice.objectID {
                topologyChanged = true
                completeFlapCycle(uid: uid, at: now, reason: .objectReenumerated)
            }
        }

        // An ambiguous UID can subsequently disappear without an intermediate
        // unique sample. Preserve the original grace instead of dropping the
        // published device immediately.
        for uid in previousAmbiguous
        where normalized.uniqueDevices[uid] == nil
            && !normalized.ambiguousUIDs.contains(uid) {
            beginReconnectGrace(uid: uid)
        }

        for (uid, newDevice) in normalized.uniqueDevices {
            knownChoices[uid] = newDevice.choice
            if previousDevices[uid] == nil, cycleOpenUIDs.remove(uid) != nil {
                topologyChanged = true
                completeFlapCycle(uid: uid, at: now, reason: .devicesChanged)
            } else if previousDevices[uid] == nil {
                topologyChanged = true
            }
            reconnectingUIDs.remove(uid)
            cancelLossTimer(uid: uid)
        }

        for uid in normalized.ambiguousUIDs {
            if let name = normalized.namesByUID[uid], knownChoices[uid] == nil {
                knownChoices[uid] = AudioDeviceChoice(
                    uid: uid,
                    displayName: name,
                    isAvailable: false,
                    stability: .unstable
                )
            }
        }

        if previousDevices.count != normalized.uniqueDevices.count { topologyChanged = true }
        liveDevices = normalized.uniqueDevices
        ambiguousUIDs = normalized.ambiguousUIDs
        if topologyChanged {
            advanceTopologyGeneration()
            restartRecoveryTimers()
        }
        rebuildPublishedChoices()
    }

    private func normalize(_ sample: AudioDeviceTopologySample) -> NormalizedTopology {
        var groups: [String: [AudioDeviceSnapshot]] = [:]
        var names: [String: String] = [:]
        for snapshot in sample.devices {
            let uid = snapshot.uid.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !uid.isEmpty else { continue }
            groups[uid, default: []].append(snapshot)
            let name = snapshot.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
            names[uid] = name.isEmpty ? uid : name
        }

        var unique: [String: LiveDevice] = [:]
        var ambiguous: Set<String> = []
        for (uid, snapshots) in groups {
            guard snapshots.count == 1, let snapshot = snapshots.first else {
                ambiguous.insert(uid)
                continue
            }
            guard snapshot.hasStreams,
                  snapshot.isAlive,
                  snapshot.canBeDefault,
                  !snapshot.isHidden else { continue }
            unique[uid] = LiveDevice(
                objectID: snapshot.objectID,
                uid: uid,
                displayName: names[uid] ?? uid
            )
        }
        return NormalizedTopology(
            uniqueDevices: unique,
            ambiguousUIDs: ambiguous,
            namesByUID: names
        )
    }

    private func beginReconnectGrace(uid: String) {
        guard !reconnectingUIDs.contains(uid) else { return }
        reconnectingUIDs.insert(uid)
        let token = UUID()
        lossTokens[uid] = token
        lossTasks[uid] = Task { [weak self, clock, policy] in
            await clock.sleep(policy.reconnectWindow)
            guard !Task.isCancelled else { return }
            self?.expireReconnectGrace(uid: uid, token: token)
        }
        log(.reconnecting, reason: .devicesChanged)
    }

    private func expireReconnectGrace(uid: String, token: UUID) {
        guard lossTokens[uid] == token, liveDevices[uid] == nil else { return }
        lossTokens[uid] = nil
        lossTasks[uid] = nil
        reconnectingUIDs.remove(uid)
        rebuildPublishedChoices()
        defer { onSettled?() }

        // A non-default device can share the same timer deadline. It must not
        // release a deferred default while the actual old default is still in
        // its own reconnect window.
        if defaultUID.map(reconnectingUIDs.contains) == true { return }
        if let deferredDefaultCandidate {
            publishDefault(deferredDefaultCandidate, respectingReconnectGrace: false)
            self.deferredDefaultCandidate = nil
        } else if let sample = try? client.readTopology() {
            publishDefault(sample.defaultUID, respectingReconnectGrace: false)
        }
    }

    private func cancelLossTimer(uid: String) {
        lossTasks[uid]?.cancel()
        lossTasks[uid] = nil
        lossTokens[uid] = nil
    }

    private func completeFlapCycle(
        uid: String,
        at now: TimeInterval,
        reason: AudioDeviceDiagnosticEvent.Reason
    ) {
        var completions = cycleCompletions[uid, default: []]
        completions.removeAll { now - $0 > policy.flapWindow || now < $0 }
        completions.append(now)
        cycleCompletions[uid] = completions
        guard completions.count >= 2 else { return }
        if unstableUIDs.insert(uid).inserted {
            advanceTopologyGeneration()
            log(.unstable, reason: reason, flapCount: completions.count)
            scheduleRecovery(uid: uid)
        }
    }

    private func restartRecoveryTimers() {
        for uid in unstableUIDs { scheduleRecovery(uid: uid) }
    }

    private func scheduleRecovery(uid: String) {
        recoveryTasks[uid]?.cancel()
        let token = UUID()
        recoveryTokens[uid] = token
        recoveryTasks[uid] = Task { [weak self, clock, policy] in
            await clock.sleep(policy.recoveryQuiet)
            guard !Task.isCancelled else { return }
            await self?.attemptRecovery(uid: uid, token: token)
        }
    }

    private func attemptRecovery(uid: String, token: UUID) async {
        guard recoveryTokens[uid] == token, unstableUIDs.contains(uid) else { return }
        let epoch = topologyEventEpoch
        guard let first = recoveryProbe(uid: uid) else {
            scheduleRecovery(uid: uid)
            return
        }
        await clock.sleep(policy.recoveryProbeGap)
        guard !Task.isCancelled, recoveryTokens[uid] == token else { return }
        guard topologyEventEpoch == epoch,
              let second = recoveryProbe(uid: uid),
              second.objectID == first.objectID else {
            // A failed second proof is not terminal. Keep fail-closed and start
            // a fresh quiet interval even if Core Audio sends no later event.
            scheduleRecovery(uid: uid)
            return
        }
        guard liveDevices[uid]?.objectID == second.objectID else {
            scheduleRecovery(uid: uid)
            return
        }

        unstableUIDs.remove(uid)
        recoveryTokens[uid] = nil
        recoveryTasks[uid] = nil
        cycleCompletions[uid] = []
        liveDevices[uid] = second
        knownChoices[uid] = second.choice
        advanceTopologyGeneration()
        rebuildPublishedChoices()
        if case .targetUnstable = lastError { publishError(nil) }
        log(.recovered)
        onSettled?()
    }

    private func recoveryProbe(uid: String) -> LiveDevice? {
        guard let sample = try? client.readTopology() else { return nil }
        let normalized = normalize(sample)
        guard !normalized.ambiguousUIDs.contains(uid) else { return nil }
        return normalized.uniqueDevices[uid]
    }

    private func rebuildPublishedChoices() {
        var choices: [AudioDeviceChoice] = liveDevices.map { uid, device in
            AudioDeviceChoice(
                uid: uid,
                displayName: device.displayName,
                isAvailable: true,
                stability: unstableUIDs.contains(uid) ? .unstable : .stable
            )
        }
        for uid in reconnectingUIDs
        where liveDevices[uid] == nil && !ambiguousUIDs.contains(uid) {
            guard let known = knownChoices[uid] else { continue }
            choices.append(AudioDeviceChoice(
                uid: uid,
                displayName: known.displayName,
                isAvailable: false,
                stability: unstableUIDs.contains(uid) ? .unstable : .reconnecting
            ))
        }
        for uid in ambiguousUIDs where liveDevices[uid] == nil {
            guard let known = knownChoices[uid] else { continue }
            choices.append(AudioDeviceChoice(
                uid: uid,
                displayName: known.displayName,
                isAvailable: false,
                stability: .unstable
            ))
        }
        let sorted = Self.sortedChoices(choices)
        if availableDevices != sorted { availableDevices = sorted }
    }

    private static func sortedChoices(_ choices: [AudioDeviceChoice]) -> [AudioDeviceChoice] {
        choices.sorted { lhs, rhs in
            let comparison = lhs.displayName.localizedStandardCompare(rhs.displayName)
            if comparison == .orderedSame { return lhs.uid < rhs.uid }
            return comparison == .orderedAscending
        }
    }

    private func publishDefault(
        _ candidate: String?,
        respectingReconnectGrace: Bool
    ) {
        if respectingReconnectGrace,
           candidate != defaultUID,
           defaultUID.map(reconnectingUIDs.contains) == true {
            deferredDefaultCandidate = .some(candidate)
            return
        }
        deferredDefaultCandidate = nil
        guard defaultUID != candidate else {
            completeConfirmationIfMatched(candidate)
            return
        }
        defaultUID = candidate
        defaultRevision &+= 1
        completeConfirmationIfMatched(candidate)
    }

    private func waitForConfirmation(attempt: UInt64, targetUID: String) async -> Bool {
        await withTaskCancellationHandler(operation: {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled else {
                    continuation.resume(returning: false)
                    return
                }
                pendingConfirmation = PendingConfirmation(
                    attempt: attempt,
                    targetUID: targetUID,
                    continuation: continuation
                )
                confirmationTask = Task { [weak self, clock, policy] in
                    await clock.sleep(policy.confirmationTimeout)
                    guard !Task.isCancelled else { return }
                    self?.handleConfirmationTimeout(attempt: attempt)
                }
            }
        }, onCancel: {
            Task { @MainActor [weak self] in
                self?.completeConfirmation(attempt: attempt, confirmed: false)
            }
        })
    }

    private func handleConfirmationTimeout(attempt: UInt64) {
        guard pendingConfirmation?.attempt == attempt else { return }
        let confirmed: Bool
        if let sample = try? client.readTopology() {
            applyTopology(sample)
            publishDefault(sample.defaultUID, respectingReconnectGrace: false)
            confirmed = sample.defaultUID == pendingConfirmation?.targetUID
        } else {
            confirmed = false
        }
        completeConfirmation(attempt: attempt, confirmed: confirmed)
    }

    private func completeConfirmationIfMatched(_ uid: String?) {
        guard let pendingConfirmation, pendingConfirmation.targetUID == uid else { return }
        completeConfirmation(attempt: pendingConfirmation.attempt, confirmed: true)
    }

    private func completeConfirmation(attempt: UInt64, confirmed: Bool) {
        guard let pendingConfirmation, pendingConfirmation.attempt == attempt else { return }
        self.pendingConfirmation = nil
        confirmationTask?.cancel()
        confirmationTask = nil
        pendingConfirmation.continuation.resume(returning: confirmed)
    }

    private func startObservationIfNeeded() {
        guard automaticallyObserves, observation == nil else { return }
        do {
            observation = try client.observeChanges { [weak self] event in
                Task { @MainActor in self?.handleSystemEvent(event) }
            }
            observationFailed = false
            if lastError == .observationFailed { publishError(nil) }
            log(.observationStarted)
        } catch {
            observationFailed = true
            publishError(.observationFailed)
            log(.observationFailed, reason: .readFailed)
        }
    }

    private func restoreReadHealthError() {
        if observationFailed {
            publishError(.observationFailed)
        } else if lastError == .refreshFailed || lastError == .observationFailed {
            publishError(nil)
        }
    }

    private func advanceTopologyGeneration() {
        topologyGeneration &+= 1
        if topologyGeneration == 0 { topologyGeneration = 1 }
    }

    private func safeNow() -> TimeInterval {
        let value = clock.now()
        return value.isFinite && value >= 0 ? value : 0
    }

    private func publishSwitching(_ value: Bool) {
        if isSwitching != value { isSwitching = value }
    }

    private func publishError(_ value: AudioDeviceControllerError?) {
        if lastError != value { lastError = value }
    }

    private func record(
        _ error: AudioDeviceControllerError
    ) -> AudioDeviceControllerError {
        publishError(error)
        return error
    }

    private func fail(
        _ error: AudioDeviceControllerError,
        attempt: UInt64,
        reason: AudioDeviceDiagnosticEvent.Reason
    ) -> AudioDeviceControllerError {
        publishError(error)
        log(.switchFailed, reason: reason, attempt: attempt)
        return error
    }

    private func log(
        _ kind: AudioDeviceDiagnosticEvent.Kind,
        reason: AudioDeviceDiagnosticEvent.Reason = .none,
        attempt: UInt64? = nil,
        flapCount: Int? = nil
    ) {
        logger.emit(AudioDeviceDiagnosticEvent(
            kind: kind,
            reason: reason,
            generation: topologyGeneration,
            attempt: attempt,
            direction: direction,
            flapCount: flapCount
        ))
    }
}

private struct AudioDeviceCoreAudioError: Error {
    let operation: String
    let status: OSStatus
}

private enum CoreAudioDeviceSystem {
    private static let systemObject = AudioObjectID(kAudioObjectSystemObject)
    private static let mainElement = AudioObjectPropertyElement(kAudioObjectPropertyElementMain)
    private static let listenerQueue = DispatchQueue(
        label: "com.kenny.lidlessai.audio-device-observer",
        qos: .userInitiated
    )

    private static func streamScope(
        for direction: AudioDeviceDirection
    ) -> AudioObjectPropertyScope {
        switch direction {
        case .input: return kAudioObjectPropertyScopeInput
        case .output: return kAudioObjectPropertyScopeOutput
        }
    }

    private static func defaultSelector(
        for direction: AudioDeviceDirection
    ) -> AudioObjectPropertySelector {
        switch direction {
        case .input: return kAudioHardwarePropertyDefaultInputDevice
        case .output: return kAudioHardwarePropertyDefaultOutputDevice
        }
    }

    static func readTopology(
        _ direction: AudioDeviceDirection
    ) throws -> AudioDeviceTopologySample {
        // Required-property failures invalidate the whole sample instead of
        // masquerading as a disappearance.
        let scope = streamScope(for: direction)
        let snapshots = try readDeviceIDs().map { deviceID in
            let uid = try stringProperty(
                object: deviceID,
                selector: kAudioDevicePropertyDeviceUID
            )
            let name = (try? stringProperty(
                object: deviceID,
                selector: kAudioObjectPropertyName
            )) ?? uid
            let transport = (try? uint32Property(
                object: deviceID,
                selector: kAudioDevicePropertyTransportType
            )) ?? 0
            let streamBytes = try propertyDataSize(
                object: deviceID,
                selector: kAudioDevicePropertyStreams,
                scope: scope
            )
            let alive = try uint32Property(
                object: deviceID,
                selector: kAudioDevicePropertyDeviceIsAlive
            )
            let canDefault = try uint32Property(
                object: deviceID,
                selector: kAudioDevicePropertyDeviceCanBeDefaultDevice,
                scope: scope
            )
            let hidden = try uint32Property(
                object: deviceID,
                selector: kAudioDevicePropertyIsHidden
            )
            return AudioDeviceSnapshot(
                objectID: UInt32(deviceID),
                uid: uid,
                displayName: name,
                transportType: transport,
                hasStreams: streamBytes > 0,
                isAlive: alive == 1,
                canBeDefault: canDefault == 1,
                isHidden: hidden != 0
            )
        }
        return AudioDeviceTopologySample(
            devices: snapshots,
            defaultUID: try readDefaultUID(direction)
        )
    }

    static func setDefault(
        objectID: UInt32,
        expectedUID: String,
        direction: AudioDeviceDirection
    ) throws {
        let targetID = AudioObjectID(objectID)
        guard try readDeviceIDs().contains(targetID),
              try stringProperty(
                object: targetID,
                selector: kAudioDevicePropertyDeviceUID
              ) == expectedUID else {
            throw AudioDeviceCoreAudioError(
                operation: "validate-device-instance",
                status: kAudioHardwareBadDeviceError
            )
        }

        // Alert sounds have their own default device. When it was riding along
        // with the main output, keep it riding along; when the user pointed it
        // somewhere else, leave it there.
        var alertsFollowOutput = false
        if direction == .output,
           let output = try? readDeviceID(
               selector: kAudioHardwarePropertyDefaultOutputDevice
           ),
           let alerts = try? readDeviceID(
               selector: kAudioHardwarePropertyDefaultSystemOutputDevice
           ) {
            alertsFollowOutput = output == alerts
        }

        try writeDeviceID(
            targetID,
            selector: defaultSelector(for: direction),
            operation: "set-default-device"
        )
        if alertsFollowOutput {
            try? writeDeviceID(
                targetID,
                selector: kAudioHardwarePropertyDefaultSystemOutputDevice,
                operation: "set-default-alert-device"
            )
        }
    }

    static func observeChanges(
        _ direction: AudioDeviceDirection,
        _ handler: @escaping (AudioDeviceSystemEvent) -> Void
    ) throws -> AudioDeviceObservation {
        let selector = defaultSelector(for: direction)
        let block: AudioObjectPropertyListenerBlock = { count, addresses in
            var events = Set<AudioDeviceSystemEvent>()
            for index in 0..<Int(count) {
                let changed = addresses[index].mSelector
                if changed == kAudioHardwarePropertyDevices {
                    events.insert(.devicesChanged)
                } else if changed == selector {
                    events.insert(.defaultChanged)
                }
            }
            events.forEach(handler)
        }

        var devicesAddress = globalAddress(kAudioHardwarePropertyDevices)
        var status = AudioObjectAddPropertyListenerBlock(
            systemObject,
            &devicesAddress,
            listenerQueue,
            block
        )
        try requireSuccess(status, operation: "observe-audio-devices")

        var defaultAddress = globalAddress(selector)
        status = AudioObjectAddPropertyListenerBlock(
            systemObject,
            &defaultAddress,
            listenerQueue,
            block
        )
        if status != noErr {
            _ = AudioObjectRemovePropertyListenerBlock(
                systemObject,
                &devicesAddress,
                listenerQueue,
                block
            )
            try requireSuccess(status, operation: "observe-default-device")
        }

        return AudioDeviceObservation {
            var devicesAddress = devicesAddress
            var defaultAddress = defaultAddress
            _ = AudioObjectRemovePropertyListenerBlock(
                systemObject,
                &devicesAddress,
                listenerQueue,
                block
            )
            _ = AudioObjectRemovePropertyListenerBlock(
                systemObject,
                &defaultAddress,
                listenerQueue,
                block
            )
        }
    }

    private static func globalAddress(
        _ selector: AudioObjectPropertySelector
    ) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: mainElement
        )
    }

    private static func readDefaultUID(
        _ direction: AudioDeviceDirection
    ) throws -> String? {
        guard let deviceID = try readDeviceID(
            selector: defaultSelector(for: direction)
        ) else { return nil }
        return try stringProperty(
            object: deviceID,
            selector: kAudioDevicePropertyDeviceUID
        )
    }

    private static func readDeviceID(
        selector: AudioObjectPropertySelector
    ) throws -> AudioObjectID? {
        var address = globalAddress(selector)
        var deviceID = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = AudioObjectGetPropertyData(
            systemObject,
            &address,
            0,
            nil,
            &size,
            &deviceID
        )
        try requireSuccess(status, operation: "read-default-device")
        return deviceID == kAudioObjectUnknown ? nil : deviceID
    }

    private static func writeDeviceID(
        _ deviceID: AudioObjectID,
        selector: AudioObjectPropertySelector,
        operation: String
    ) throws {
        var address = globalAddress(selector)
        var writableDeviceID = deviceID
        let status = AudioObjectSetPropertyData(
            systemObject,
            &address,
            0,
            nil,
            UInt32(MemoryLayout<AudioObjectID>.size),
            &writableDeviceID
        )
        try requireSuccess(status, operation: operation)
    }

    private static func readDeviceIDs() throws -> [AudioObjectID] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: mainElement
        )
        var size: UInt32 = 0
        var status = AudioObjectGetPropertyDataSize(
            systemObject,
            &address,
            0,
            nil,
            &size
        )
        try requireSuccess(status, operation: "size-audio-devices")
        guard size > 0 else { return [] }

        var deviceIDs = [AudioObjectID](
            repeating: kAudioObjectUnknown,
            count: Int(size) / MemoryLayout<AudioObjectID>.size
        )
        status = deviceIDs.withUnsafeMutableBytes { buffer in
            AudioObjectGetPropertyData(
                systemObject,
                &address,
                0,
                nil,
                &size,
                buffer.baseAddress!
            )
        }
        try requireSuccess(status, operation: "read-audio-devices")
        return Array(deviceIDs.prefix(Int(size) / MemoryLayout<AudioObjectID>.size))
    }

    private static func propertyDataSize(
        object: AudioObjectID,
        selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
    ) throws -> UInt32 {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: scope,
            mElement: mainElement
        )
        var size: UInt32 = 0
        let status = AudioObjectGetPropertyDataSize(
            object,
            &address,
            0,
            nil,
            &size
        )
        try requireSuccess(status, operation: "read-property-size")
        return size
    }

    private static func uint32Property(
        object: AudioObjectID,
        selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
    ) throws -> UInt32 {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: scope,
            mElement: mainElement
        )
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        let status = AudioObjectGetPropertyData(
            object,
            &address,
            0,
            nil,
            &size,
            &value
        )
        try requireSuccess(status, operation: "read-uint32-property")
        return value
    }

    private static func stringProperty(
        object: AudioObjectID,
        selector: AudioObjectPropertySelector
    ) throws -> String {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: mainElement
        )
        var value: CFString = "" as CFString
        var size = UInt32(MemoryLayout<CFString>.size)
        let status = withUnsafeMutablePointer(to: &value) { pointer in
            AudioObjectGetPropertyData(
                object,
                &address,
                0,
                nil,
                &size,
                pointer
            )
        }
        try requireSuccess(status, operation: "read-string-property")
        return value as String
    }

    private static func requireSuccess(_ status: OSStatus, operation: String) throws {
        guard status == noErr else {
            throw AudioDeviceCoreAudioError(operation: operation, status: status)
        }
    }
}
