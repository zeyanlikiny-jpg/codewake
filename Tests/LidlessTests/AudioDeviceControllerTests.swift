import Combine
import XCTest

@MainActor
final class AudioDeviceControllerTests: XCTestCase {
    private let primary = AudioDeviceSelection(uid: "uid-a", lastKnownName: "Primary")
    private let secondary = AudioDeviceSelection(uid: "uid-b", lastKnownName: "Secondary")

    func testRefreshFiltersDevicesThatCannotBeTheDefault() {
        let stub = StubAudioDeviceSystem(sample: AudioDeviceTopologySample(
            devices: [
                snapshot(id: 1, uid: "valid", name: " Valid "),
                snapshot(id: 2, uid: "output", name: "Output", hasStreams: false),
                snapshot(id: 3, uid: "dead", name: "Dead", isAlive: false),
                snapshot(id: 4, uid: "not-default", name: "No", canBeDefault: false),
                snapshot(id: 5, uid: "hidden", name: "Hidden", isHidden: true),
                snapshot(id: 6, uid: " ", name: "Missing UID"),
            ],
            defaultUID: "valid"
        ))

        let controller = makeController(stub: stub)

        XCTAssertEqual(controller.availableDevices, [
            AudioDeviceChoice(
                uid: "valid",
                displayName: "Valid",
                isAvailable: true
            ),
        ])
        XCTAssertEqual(controller.defaultUID, "valid")
        XCTAssertEqual(controller.topologyGeneration, 1)
    }

    func testDeviceNotificationsUseFixedTwoHundredMillisecondBatchWindow() async {
        let clock = ManualAudioClock()
        let stub = StubAudioDeviceSystem(sample: configuredSample(defaultUID: primary.uid))
        let controller = makeController(stub: stub, clock: clock, observes: true)
        XCTAssertEqual(stub.readCount, 1)

        stub.emit(.devicesChanged)
        stub.emit(.devicesChanged)
        stub.emit(.devicesChanged)
        await drainTasks()
        XCTAssertEqual(clock.requestedSleeps.filter { $0 == 0.2 }.count, 1)

        clock.advance(by: 0.199)
        await drainTasks()
        XCTAssertEqual(stub.readCount, 1)

        clock.advance(by: 0.001)
        await drainTasks()
        XCTAssertEqual(stub.readCount, 2)
        XCTAssertEqual(controller.topologyGeneration, 1, "identical samples are deduplicated")
    }

    func testPureDefaultChangePublishesAtArbitrationDeadline() async {
        let clock = ManualAudioClock()
        let stub = StubAudioDeviceSystem(sample: configuredSample(defaultUID: primary.uid))
        let controller = makeController(stub: stub, clock: clock, observes: true)

        stub.setDefaultWithoutRecording(secondary.uid)
        stub.emit(.defaultChanged)
        await drainTasks()
        XCTAssertEqual(controller.defaultUID, primary.uid)

        clock.advance(by: 0.2)
        await drainTasks()
        XCTAssertEqual(controller.defaultUID, secondary.uid)
        XCTAssertEqual(controller.topologyGeneration, 1)
    }

    func testDefaultBeforeDevicesDoesNotFlashAndUsesReconnectGrace() async {
        let clock = ManualAudioClock()
        let stub = StubAudioDeviceSystem(sample: configuredSample(defaultUID: primary.uid))
        let controller = makeController(stub: stub, clock: clock, observes: true)

        stub.sample = AudioDeviceTopologySample(
            devices: [snapshot(id: 20, uid: secondary.uid, name: "Secondary")],
            defaultUID: secondary.uid
        )
        stub.emit(.defaultChanged)
        await drainTasks()
        stub.emit(.devicesChanged)
        await drainTasks()

        clock.advance(by: 0.2)
        await drainTasks()
        XCTAssertEqual(controller.defaultUID, primary.uid)
        XCTAssertEqual(controller.availableDevices.first { $0.uid == primary.uid }?.stability, .reconnecting)

        clock.advance(by: 1.999)
        await drainTasks()
        XCTAssertEqual(controller.defaultUID, primary.uid)

        clock.advance(by: 0.001)
        await drainTasks()
        XCTAssertEqual(controller.defaultUID, secondary.uid)
    }

    func testDeviceReturningInsideReconnectWindowKeepsDefaultAndBecomesStable() async {
        let clock = ManualAudioClock()
        let stub = StubAudioDeviceSystem(sample: configuredSample(defaultUID: primary.uid))
        let controller = makeController(stub: stub, clock: clock, observes: true)

        stub.sample = AudioDeviceTopologySample(
            devices: [snapshot(id: 20, uid: secondary.uid, name: "Secondary")],
            defaultUID: secondary.uid
        )
        stub.emit(.defaultChanged)
        stub.emit(.devicesChanged)
        await drainTasks()
        clock.advance(by: 0.2)
        await drainTasks()
        XCTAssertEqual(controller.defaultUID, primary.uid)
        XCTAssertEqual(controller.availableDevices.first { $0.uid == primary.uid }?.stability, .reconnecting)

        clock.advance(by: 1)
        stub.sample = configuredSample(defaultUID: primary.uid)
        stub.emit(.devicesChanged)
        await drainTasks()
        clock.advance(by: 0.2)
        await drainTasks()

        XCTAssertEqual(controller.defaultUID, primary.uid)
        XCTAssertEqual(controller.availableDevices.first { $0.uid == primary.uid }?.stability, .stable)
        XCTAssertEqual(controller.availableDevices.first { $0.uid == primary.uid }?.isAvailable, true)
    }

    func testReadFailureDuringDeviceBatchDoesNotCreateAFlap() async {
        let clock = ManualAudioClock()
        let stub = StubAudioDeviceSystem(sample: configuredSample(defaultUID: primary.uid))
        let controller = makeController(stub: stub, clock: clock, observes: true)
        let generation = controller.topologyGeneration

        stub.failNextReads = 1
        stub.emit(.devicesChanged)
        await drainTasks()
        clock.advance(by: 0.2)
        await drainTasks()

        XCTAssertEqual(controller.topologyGeneration, generation)
        XCTAssertEqual(controller.availableDevices.first { $0.uid == secondary.uid }?.stability, .stable)
        XCTAssertEqual(controller.lastError, .refreshFailed)
    }

    func testTwoLossReappearanceCyclesWithinTwentySecondsMarkUIDUnstable() async {
        let clock = ManualAudioClock()
        let stub = StubAudioDeviceSystem(sample: configuredSample(defaultUID: primary.uid))
        let controller = makeController(stub: stub, clock: clock, observes: true)

        await flapSecondary(stub: stub, clock: clock)
        XCTAssertEqual(controller.availableDevices.first { $0.uid == secondary.uid }?.stability, .stable)
        await flapSecondary(stub: stub, clock: clock)

        let choice = controller.availableDevices.first { $0.uid == secondary.uid }
        XCTAssertEqual(choice?.stability, .unstable)
        XCTAssertEqual(choice?.isAvailable, true)
    }

    func testTwoDirectObjectIDChangesWithinWindowMarkUIDUnstable() async {
        let clock = ManualAudioClock()
        let stub = StubAudioDeviceSystem(sample: configuredSample(defaultUID: primary.uid))
        let controller = makeController(stub: stub, clock: clock, observes: true)

        stub.sample = sampleWithSecondaryObjectID(21)
        stub.emit(.devicesChanged)
        await drainTasks()
        clock.advance(by: 0.2)
        await drainTasks()
        XCTAssertEqual(controller.availableDevices.first { $0.uid == secondary.uid }?.stability, .stable)

        stub.sample = sampleWithSecondaryObjectID(22)
        stub.emit(.devicesChanged)
        await drainTasks()
        clock.advance(by: 0.2)
        await drainTasks()
        XCTAssertEqual(controller.availableDevices.first { $0.uid == secondary.uid }?.stability, .unstable)
    }

    func testSecondCycleAfterTwentySecondBoundaryDoesNotMarkUnstable() async {
        let clock = ManualAudioClock()
        let stub = StubAudioDeviceSystem(sample: configuredSample(defaultUID: primary.uid))
        let controller = makeController(stub: stub, clock: clock, observes: true)

        await flapSecondary(stub: stub, clock: clock)
        clock.advance(by: 20.001)
        await flapSecondary(stub: stub, clock: clock)

        XCTAssertEqual(controller.availableDevices.first { $0.uid == secondary.uid }?.stability, .stable)
    }

    func testUnstableUIDRecoversOnlyAfterQuietAndTwoProbes() async {
        let clock = ManualAudioClock()
        let stub = StubAudioDeviceSystem(sample: configuredSample(defaultUID: primary.uid))
        let controller = makeController(stub: stub, clock: clock, observes: true)
        await flapSecondary(stub: stub, clock: clock)
        await flapSecondary(stub: stub, clock: clock)
        XCTAssertEqual(controller.availableDevices.first { $0.uid == secondary.uid }?.stability, .unstable)

        clock.advance(by: 14.999)
        await drainTasks()
        XCTAssertEqual(controller.availableDevices.first { $0.uid == secondary.uid }?.stability, .unstable)

        clock.advance(by: 0.001)
        await drainTasks()
        XCTAssertTrue(clock.requestedSleeps.contains(0.5))
        XCTAssertEqual(controller.availableDevices.first { $0.uid == secondary.uid }?.stability, .unstable)

        clock.advance(by: 0.499)
        await drainTasks()
        XCTAssertEqual(controller.availableDevices.first { $0.uid == secondary.uid }?.stability, .unstable)

        clock.advance(by: 0.001)
        await drainTasks()
        XCTAssertEqual(controller.availableDevices.first { $0.uid == secondary.uid }?.stability, .stable)
    }

    func testFailedSecondRecoveryProbeSchedulesAnotherQuietWindow() async {
        let clock = ManualAudioClock()
        let stub = StubAudioDeviceSystem(sample: configuredSample(defaultUID: primary.uid))
        let controller = makeController(stub: stub, clock: clock, observes: true)
        await flapSecondary(stub: stub, clock: clock)
        await flapSecondary(stub: stub, clock: clock)

        clock.advance(by: 15)
        await drainTasks()
        stub.failNextReads = 1
        clock.advance(by: 0.5)
        await drainTasks()

        XCTAssertEqual(controller.availableDevices.first { $0.uid == secondary.uid }?.stability, .unstable)
        XCTAssertGreaterThanOrEqual(clock.requestedSleeps.filter { $0 == 15 }.count, 2)
    }

    func testSelectSetsTargetUsingSampledObjectIDAndUID() async throws {
        let stub = StubAudioDeviceSystem(sample: configuredSample(defaultUID: primary.uid))
        let events = AudioDeviceEventRecorder()
        let controller = makeController(stub: stub, recorder: events)

        try await controller.select(uid: secondary.uid)

        XCTAssertEqual(controller.defaultUID, secondary.uid)
        XCTAssertEqual(stub.setCalls, [AudioDeviceSetCall(objectID: 20, uid: secondary.uid)])
        XCTAssertEqual(events.values.filter { $0.kind == .setterIssued }.count, 1)
        XCTAssertEqual(events.values.filter { $0.kind == .switchSucceeded }.count, 1)
        XCTAssertTrue(events.values.allSatisfy { $0.direction == .input })
    }

    func testSelectingTheCurrentDefaultSucceedsWithoutCallingSetter() async throws {
        let stub = StubAudioDeviceSystem(sample: configuredSample(defaultUID: primary.uid))
        let events = AudioDeviceEventRecorder()
        let controller = makeController(stub: stub, recorder: events)

        try await controller.select(uid: primary.uid)

        XCTAssertTrue(stub.setCalls.isEmpty)
        XCTAssertNil(controller.lastError)
        XCTAssertEqual(events.values.filter { $0.kind == .switchSucceeded }.count, 1)
    }

    func testOfflineTargetRejectsWithoutCallingSetter() async {
        let stub = StubAudioDeviceSystem(sample: AudioDeviceTopologySample(
            devices: [snapshot(id: 10, uid: primary.uid, name: "Primary")],
            defaultUID: primary.uid
        ))
        let controller = makeController(stub: stub)

        await assertSwitchError(.targetUnavailable) {
            try await controller.select(uid: self.secondary.uid)
        }
        XCTAssertTrue(stub.setCalls.isEmpty)
    }

    func testUnstableTargetCanStillBeSelectedExplicitly() async throws {
        let clock = ManualAudioClock()
        let stub = StubAudioDeviceSystem(sample: configuredSample(defaultUID: primary.uid))
        let controller = makeController(stub: stub, clock: clock, observes: true)
        await flapSecondary(stub: stub, clock: clock)
        await flapSecondary(stub: stub, clock: clock)
        XCTAssertEqual(
            controller.availableDevices.first { $0.uid == secondary.uid }?.stability,
            .unstable
        )

        try await controller.select(uid: secondary.uid)

        XCTAssertEqual(stub.setCalls, [AudioDeviceSetCall(objectID: 20, uid: secondary.uid)])
        XCTAssertEqual(controller.defaultUID, secondary.uid)
    }

    func testDuplicateTargetUIDIsRejectedAsUnstable() async {
        let stub = StubAudioDeviceSystem(sample: AudioDeviceTopologySample(
            devices: [
                snapshot(id: 10, uid: primary.uid, name: "A"),
                snapshot(id: 20, uid: secondary.uid, name: "B1"),
                snapshot(id: 21, uid: secondary.uid, name: "B2"),
            ],
            defaultUID: primary.uid
        ))
        let controller = makeController(stub: stub)

        await assertSwitchError(.targetUnstable) {
            try await controller.select(uid: self.secondary.uid)
        }
        XCTAssertTrue(stub.setCalls.isEmpty)
    }

    func testSuccessRequiresFullFiveHundredMillisecondsOfStability() async throws {
        let clock = ManualAudioClock()
        let stub = StubAudioDeviceSystem(sample: configuredSample(defaultUID: primary.uid))
        let controller = makeController(
            stub: stub,
            clock: clock,
            policy: policy(successStability: 0.5)
        )

        let task = Task { try await controller.select(uid: self.secondary.uid) }
        await waitUntil { stub.setCalls.count == 1 }
        await drainTasks()
        XCTAssertTrue(controller.isSwitching)

        clock.advance(by: 0.499)
        await drainTasks()
        XCTAssertTrue(controller.isSwitching)

        clock.advance(by: 0.001)
        try await task.value
        XCTAssertFalse(controller.isSwitching)
        XCTAssertEqual(controller.defaultUID, secondary.uid)
        XCTAssertEqual(stub.setCalls.count, 1)
    }

    func testUnconfirmedSetUsesInjectedTwoSecondTimeoutAndNeverRetries() async {
        let clock = ManualAudioClock()
        let stub = StubAudioDeviceSystem(sample: configuredSample(defaultUID: primary.uid))
        stub.applySetToDefault = false
        let controller = makeController(stub: stub, clock: clock)

        let task = Task { try await controller.select(uid: self.secondary.uid) }
        await waitUntil { stub.setCalls.count == 1 }
        await drainTasks()
        XCTAssertTrue(clock.requestedSleeps.contains(2))

        clock.advance(by: 1.999)
        await drainTasks()
        XCTAssertTrue(controller.isSwitching)
        clock.advance(by: 0.001)
        await drainTasks()

        do {
            try await task.value
            XCTFail("Expected confirmation timeout")
        } catch let error as AudioDeviceControllerError {
            XCTAssertEqual(error, .confirmationTimedOut)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
        XCTAssertEqual(stub.setCalls.count, 1)
    }

    func testUnrelatedDeviceArrivingDuringSuccessWindowDoesNotFailSelection() async throws {
        let clock = ManualAudioClock()
        let stub = StubAudioDeviceSystem(sample: configuredSample(defaultUID: primary.uid))
        let controller = makeController(
            stub: stub,
            clock: clock,
            policy: policy(successStability: 0.5),
            observes: true
        )

        let task = Task { try await controller.select(uid: self.secondary.uid) }
        await waitUntil { stub.setCalls.count == 1 }
        stub.sample = configuredSampleWithThird(defaultUID: secondary.uid)
        stub.emit(.devicesChanged)
        await drainTasks()
        clock.advance(by: 0.5)
        await drainTasks()

        try await task.value
        XCTAssertEqual(controller.defaultUID, secondary.uid)
        XCTAssertTrue(controller.availableDevices.contains { $0.uid == "uid-c" })
        XCTAssertNil(controller.lastError)
        XCTAssertEqual(stub.setCalls.count, 1)
    }

    func testDefaultMovesToThirdDeviceDuringSuccessWindowFailsAfterOneSet() async {
        let clock = ManualAudioClock()
        let stub = StubAudioDeviceSystem(sample: configuredSampleWithThird(defaultUID: primary.uid))
        let controller = makeController(
            stub: stub,
            clock: clock,
            policy: policy(successStability: 0.5),
            observes: true
        )

        let task = Task { try await controller.select(uid: self.secondary.uid) }
        await waitUntil { stub.setCalls.count == 1 }
        stub.setDefaultWithoutRecording("uid-c")
        stub.emit(.defaultChanged)
        await drainTasks()
        clock.advance(by: 0.2)
        await drainTasks()
        clock.advance(by: 0.3)
        await drainTasks()

        do {
            try await task.value
            XCTFail("Expected topology drift")
        } catch let error as AudioDeviceControllerError {
            XCTAssertEqual(error, .topologyChanged)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
        XCTAssertEqual(stub.setCalls.count, 1)
    }

    func testIdenticalRefreshAndRepeatedSameErrorDoNotRepublish() {
        let stub = StubAudioDeviceSystem(sample: configuredSample(defaultUID: primary.uid))
        let controller = makeController(stub: stub)
        let generation = controller.topologyGeneration
        let choices = controller.availableDevices
        var devicePublications = 0
        var errorPublications: [AudioDeviceControllerError?] = []
        var cancellables: Set<AnyCancellable> = []
        controller.$availableDevices.dropFirst().sink { _ in
            devicePublications += 1
        }.store(in: &cancellables)
        controller.$lastError.dropFirst().sink { value in
            errorPublications.append(value)
        }.store(in: &cancellables)

        controller.refresh()
        XCTAssertEqual(controller.topologyGeneration, generation)
        XCTAssertEqual(controller.availableDevices, choices)
        XCTAssertEqual(devicePublications, 0)

        stub.failNextReads = 2
        controller.refresh()
        controller.refresh()
        XCTAssertEqual(errorPublications, [.refreshFailed])
    }

    func testSetterFailureIsLoggedOnceAndNeverRetried() async {
        let stub = StubAudioDeviceSystem(sample: configuredSample(defaultUID: primary.uid))
        stub.setError = AudioDeviceStubFailure.failed
        let events = AudioDeviceEventRecorder()
        let controller = makeController(stub: stub, recorder: events)

        await assertSwitchError(.setFailed) {
            try await controller.select(uid: self.secondary.uid)
        }
        XCTAssertEqual(stub.setCalls.count, 1)
        XCTAssertEqual(events.values.filter { $0.kind == .setterIssued }.count, 1)
        XCTAssertEqual(events.values.filter { $0.kind == .switchSucceeded }.count, 0)
    }

    func testDismissingASelectionFailureLeavesReadHealthErrorsInPlace() async {
        let stub = StubAudioDeviceSystem(sample: configuredSample(defaultUID: primary.uid))
        stub.setError = AudioDeviceStubFailure.failed
        let controller = makeController(stub: stub)

        await assertSwitchError(.setFailed) {
            try await controller.select(uid: self.secondary.uid)
        }
        controller.dismissSelectionFailure()
        XCTAssertNil(controller.lastError)

        stub.failNextReads = 1
        controller.refresh()
        XCTAssertEqual(controller.lastError, .refreshFailed)
        controller.dismissSelectionFailure()
        XCTAssertEqual(controller.lastError, .refreshFailed)
    }

    func testSettledCallbackFollowsRefreshAndCoalescedDeviceBatch() async {
        let clock = ManualAudioClock()
        let stub = StubAudioDeviceSystem(sample: configuredSample(defaultUID: primary.uid))
        let controller = makeController(stub: stub, clock: clock, observes: true)
        var settledDefaults: [String?] = []
        controller.onSettled = { settledDefaults.append(controller.defaultUID) }

        controller.refresh()
        XCTAssertEqual(settledDefaults, [primary.uid])

        stub.sample = configuredSampleWithThird(defaultUID: "uid-c")
        stub.emit(.devicesChanged)
        await drainTasks()
        XCTAssertEqual(settledDefaults.count, 1)
        clock.advance(by: 0.2)
        await drainTasks()
        XCTAssertEqual(settledDefaults, [primary.uid, "uid-c"])
    }

    private func flapSecondary(
        stub: StubAudioDeviceSystem,
        clock: ManualAudioClock
    ) async {
        stub.sample = AudioDeviceTopologySample(
            devices: [snapshot(id: 10, uid: primary.uid, name: "Primary")],
            defaultUID: primary.uid
        )
        stub.emit(.devicesChanged)
        await drainTasks()
        clock.advance(by: 0.2)
        await drainTasks()

        stub.sample = configuredSample(defaultUID: primary.uid)
        stub.emit(.devicesChanged)
        await drainTasks()
        clock.advance(by: 0.2)
        await drainTasks()
    }

    private func flapPrimary(
        stub: StubAudioDeviceSystem,
        clock: ManualAudioClock
    ) async {
        stub.sample = AudioDeviceTopologySample(
            devices: [snapshot(id: 20, uid: secondary.uid, name: "Secondary")],
            defaultUID: primary.uid
        )
        stub.emit(.devicesChanged)
        await drainTasks()
        clock.advance(by: 0.2)
        await drainTasks()

        stub.sample = configuredSample(defaultUID: primary.uid)
        stub.emit(.devicesChanged)
        await drainTasks()
        clock.advance(by: 0.2)
        await drainTasks()
    }

    private func configuredSample(defaultUID: String) -> AudioDeviceTopologySample {
        AudioDeviceTopologySample(
            devices: [
                snapshot(
                    id: 10,
                    uid: primary.uid,
                    name: primary.lastKnownName
                ),
                snapshot(
                    id: 20,
                    uid: secondary.uid,
                    name: secondary.lastKnownName
                ),
            ],
            defaultUID: defaultUID
        )
    }

    private func sampleWithSecondaryObjectID(_ objectID: UInt32) -> AudioDeviceTopologySample {
        AudioDeviceTopologySample(
            devices: [
                snapshot(id: 10, uid: primary.uid, name: "Primary"),
                snapshot(id: objectID, uid: secondary.uid, name: "Secondary"),
            ],
            defaultUID: primary.uid
        )
    }

    private func configuredSampleWithThird(defaultUID: String) -> AudioDeviceTopologySample {
        AudioDeviceTopologySample(
            devices: configuredSample(defaultUID: defaultUID).devices + [
                snapshot(id: 30, uid: "uid-c", name: "Third"),
            ],
            defaultUID: defaultUID
        )
    }

    private func snapshot(
        id: UInt32,
        uid: String,
        name: String,
        hasStreams: Bool = true,
        isAlive: Bool = true,
        canBeDefault: Bool = true,
        isHidden: Bool = false
    ) -> AudioDeviceSnapshot {
        AudioDeviceSnapshot(
            objectID: id,
            uid: uid,
            displayName: name,
            transportType: 0,
            hasStreams: hasStreams,
            isAlive: isAlive,
            canBeDefault: canBeDefault,
            isHidden: isHidden
        )
    }

    private func policy(successStability: TimeInterval = 0) -> AudioDeviceStabilityPolicy {
        AudioDeviceStabilityPolicy(
            eventCoalesce: 0.2,
            reconnectWindow: 2,
            flapWindow: 20,
            recoveryQuiet: 15,
            recoveryProbeGap: 0.5,
            confirmationTimeout: 2,
            successStability: successStability
        )
    }

    private func makeController(
        stub: StubAudioDeviceSystem,
        clock: ManualAudioClock? = nil,
        policy: AudioDeviceStabilityPolicy? = nil,
        recorder: AudioDeviceEventRecorder? = nil,
        observes: Bool = false
    ) -> AudioDeviceController {
        AudioDeviceController(
            client: stub.client,
            policy: policy ?? self.policy(),
            clock: clock?.controllerClock ?? AudioDeviceControllerClock(
                now: { 0 },
                sleep: { _ in }
            ),
            logger: AudioDeviceDiagnosticLogger { event in recorder?.values.append(event) },
            automaticallyObserves: observes
        )
    }

    private func assertSwitchError(
        _ expected: AudioDeviceControllerError,
        operation: () async throws -> Void
    ) async {
        do {
            try await operation()
            XCTFail("Expected \(expected)")
        } catch let error as AudioDeviceControllerError {
            XCTAssertEqual(error, expected)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    private func drainTasks(iterations: Int = 12) async {
        for _ in 0..<iterations { await Task.yield() }
    }

    private func waitUntil(
        _ condition: @escaping () -> Bool,
        iterations: Int = 200
    ) async {
        for _ in 0..<iterations where !condition() { await Task.yield() }
        XCTAssertTrue(condition())
    }
}
