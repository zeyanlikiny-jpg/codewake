import XCTest

@MainActor
final class AudioDeviceRoutingTests: XCTestCase {
    private let wireless = "usb-wireless"
    private let builtIn = "built-in"
    private let headset = "bt-headset:input"
    private let extra = "usb-extra"

    // MARK: Ranking

    func testLaunchSelectsTheHighestRankedConnectedDevice() async {
        let harness = makeHarness(
            connected: [wireless, builtIn, headset],
            current: builtIn,
            ranked: [wireless, builtIn]
        )
        await drainTasks()

        XCTAssertEqual(harness.stub.setCalls, [setCall(wireless)])
        XCTAssertEqual(harness.routing.currentUID, wireless)
        XCTAssertNil(harness.routing.manualUID)
    }

    func testPluggingInAHigherRankedDeviceSelectsIt() async {
        let harness = makeHarness(
            connected: [builtIn, headset],
            current: builtIn,
            ranked: [wireless, builtIn]
        )
        await drainTasks()
        XCTAssertTrue(harness.stub.setCalls.isEmpty)

        await harness.changeDevices(to: [wireless, builtIn, headset], current: builtIn)

        XCTAssertEqual(harness.stub.setCalls, [setCall(wireless)])
        XCTAssertEqual(harness.routing.currentUID, wireless)
    }

    func testLosingTheCurrentDeviceWaitsOutTheGraceThenUsesTheNextRank() async {
        let harness = makeHarness(
            connected: [wireless, builtIn, headset],
            current: wireless,
            ranked: [wireless, builtIn]
        )
        await drainTasks()

        // macOS falls back to the headset on its own.
        await harness.changeDevices(to: [builtIn, headset], current: headset)
        XCTAssertTrue(harness.stub.setCalls.isEmpty, "A brief dropout must not cause a switch")

        harness.clock.advance(by: 2)
        await drainTasks()

        XCTAssertEqual(harness.stub.setCalls, [setCall(builtIn)])
        XCTAssertEqual(harness.routing.currentUID, builtIn)
        XCTAssertNil(harness.routing.manualUID)
    }

    func testDeviceReturningInsideTheGraceIsTakenBackWithoutVisitingALowerRank() async {
        let harness = makeHarness(
            connected: [wireless, builtIn],
            current: wireless,
            ranked: [wireless, builtIn]
        )
        await drainTasks()

        await harness.changeDevices(to: [builtIn], current: builtIn)
        await harness.changeDevices(to: [wireless, builtIn], current: builtIn)

        XCTAssertEqual(harness.stub.setCalls, [setCall(wireless)])
    }

    func testHeadsetTakingOverTheInputOnConnectIsReverted() async {
        let harness = makeHarness(
            connected: [wireless, builtIn],
            current: wireless,
            ranked: [wireless, builtIn]
        )
        await drainTasks()
        harness.clock.advance(by: 60)

        await harness.changeDevices(to: [wireless, builtIn, headset], current: headset)

        XCTAssertEqual(harness.stub.setCalls, [setCall(wireless)])
        XCTAssertEqual(harness.routing.currentUID, wireless)
        XCTAssertNil(harness.routing.manualUID, "A system reaction is not a manual pick")
    }

    func testTakeoverArrivingShortlyAfterTheDeviceIsStillReverted() async {
        let harness = makeHarness(
            connected: [wireless, builtIn],
            current: wireless,
            ranked: [wireless, builtIn]
        )
        await drainTasks()
        harness.clock.advance(by: 60)

        await harness.changeDevices(to: [wireless, builtIn, headset], current: wireless)
        harness.clock.advance(by: 1)
        await harness.changeDefault(to: headset)

        XCTAssertEqual(harness.stub.setCalls, [setCall(wireless)])
        XCTAssertNil(harness.routing.manualUID)
    }

    func testReorderingTheListAppliesImmediately() async {
        let harness = makeHarness(
            connected: [wireless, builtIn],
            current: wireless,
            ranked: [wireless, builtIn]
        )
        await drainTasks()

        harness.routing.movePriority(uid: builtIn, by: -1)
        await drainTasks()

        XCTAssertEqual(harness.routing.priorityEntries.map(\.uid), [builtIn, wireless])
        XCTAssertEqual(harness.stub.setCalls, [setCall(builtIn)])
        XCTAssertEqual(harness.saved.last?.priority.map(\.uid), [builtIn, wireless])
    }

    // MARK: Manual picks

    func testPickingInTheMenuPinsTheDeviceUntilAutomaticIsResumed() async {
        let harness = makeHarness(
            connected: [wireless, builtIn],
            current: wireless,
            ranked: [wireless, builtIn]
        )
        await drainTasks()

        harness.routing.select(uid: builtIn)
        await drainTasks()
        XCTAssertEqual(harness.stub.setCalls, [setCall(builtIn)])
        XCTAssertEqual(harness.routing.manualUID, builtIn)
        XCTAssertEqual(harness.saved.last?.manualUID, builtIn)

        // Re-plugging the top-ranked device does not override the pin.
        await harness.changeDevices(to: [builtIn], current: builtIn)
        harness.clock.advance(by: 2)
        await drainTasks()
        await harness.changeDevices(to: [wireless, builtIn], current: builtIn)
        XCTAssertEqual(harness.stub.setCalls, [setCall(builtIn)])

        harness.routing.resumeAutomaticSelection()
        await drainTasks()
        XCTAssertEqual(harness.stub.setCalls, [setCall(builtIn), setCall(wireless)])
        XCTAssertNil(harness.routing.manualUID)
    }

    func testChoiceMadeInSystemSettingsCountsAsManualUntilThatDeviceDisconnects() async {
        let harness = makeHarness(
            connected: [wireless, builtIn, headset],
            current: wireless,
            ranked: [wireless, builtIn]
        )
        await drainTasks()
        harness.clock.advance(by: 60)

        await harness.changeDefault(to: headset)
        XCTAssertEqual(harness.routing.manualUID, headset)
        XCTAssertTrue(harness.stub.setCalls.isEmpty)

        harness.clock.advance(by: 60)
        await harness.changeDevices(to: [wireless, builtIn], current: builtIn)
        XCTAssertEqual(harness.routing.manualUID, headset, "Held while it may reconnect")
        XCTAssertTrue(harness.stub.setCalls.isEmpty)

        harness.clock.advance(by: 2)
        await drainTasks()
        XCTAssertNil(harness.routing.manualUID)
        XCTAssertEqual(harness.stub.setCalls, [setCall(wireless)])
    }

    func testFallbackReportedBeforeTheDeviceVanishesIsNotKeptAsAManualPick() async {
        let harness = makeHarness(
            connected: [wireless, builtIn],
            current: wireless,
            ranked: [wireless, builtIn]
        )
        await drainTasks()
        harness.clock.advance(by: 60)

        // The default moves first; the device list catches up a moment later.
        await harness.changeDefault(to: builtIn)
        XCTAssertEqual(harness.routing.manualUID, builtIn)
        await harness.changeDevices(to: [builtIn], current: builtIn)
        XCTAssertNil(harness.routing.manualUID)

        await harness.changeDevices(to: [wireless, builtIn], current: builtIn)
        XCTAssertEqual(harness.stub.setCalls, [setCall(wireless)])
    }

    // MARK: Staying out of the way

    func testWithoutARankingNothingIsEverChosenAutomatically() async {
        let harness = makeHarness(
            connected: [wireless, builtIn],
            current: wireless,
            ranked: []
        )
        await drainTasks()
        harness.clock.advance(by: 60)

        await harness.changeDevices(to: [wireless, builtIn, headset], current: headset)
        XCTAssertTrue(harness.stub.setCalls.isEmpty)
        XCTAssertEqual(harness.routing.currentUID, headset)

        harness.routing.select(uid: builtIn)
        await drainTasks()
        XCTAssertEqual(harness.stub.setCalls, [setCall(builtIn)])
        XCTAssertNil(harness.routing.manualUID, "A passive direction keeps no pin")
        XCTAssertTrue(harness.saved.isEmpty)
    }

    func testTurningAutomaticSelectionOffStopsCorrections() async {
        let harness = makeHarness(
            connected: [wireless, builtIn],
            current: wireless,
            ranked: [wireless, builtIn]
        )
        await drainTasks()

        harness.routing.setFollowsPriority(false)
        await harness.changeDevices(to: [wireless, builtIn, headset], current: headset)

        XCTAssertTrue(harness.stub.setCalls.isEmpty)
        XCTAssertEqual(harness.saved.last?.followsPriority, false)
    }

    func testStopsCompetingWhenSomethingKeepsOverridingTheDefault() async {
        let harness = makeHarness(
            connected: [wireless, builtIn, headset],
            current: wireless,
            ranked: [wireless, builtIn]
        )
        await drainTasks()

        for _ in 0..<7 {
            await harness.changeDefault(to: headset)
        }
        XCTAssertEqual(harness.stub.setCalls.count, 4)
        XCTAssertEqual(harness.routing.currentUID, headset)
        XCTAssertNil(harness.routing.manualUID)

        // A real device change is a fresh start.
        await harness.changeDevices(to: [wireless, builtIn, headset, extra], current: headset)
        XCTAssertEqual(harness.stub.setCalls.count, 5)
        XCTAssertEqual(harness.routing.currentUID, wireless)
    }

    func testFailedSelectionIsNotRetriedUntilSomethingChanges() async {
        let harness = makeHarness(
            connected: [builtIn],
            current: builtIn,
            ranked: [wireless, builtIn]
        )
        await drainTasks()
        harness.stub.setError = AudioDeviceStubFailure.failed

        await harness.changeDevices(to: [wireless, builtIn], current: builtIn)
        XCTAssertEqual(harness.stub.setCalls.count, 1)
        XCTAssertEqual(harness.routing.error, .setFailed)
        await drainTasks()
        XCTAssertEqual(harness.stub.setCalls.count, 1)

        harness.stub.setError = nil
        await harness.changeDevices(to: [wireless, builtIn, extra], current: builtIn)
        XCTAssertEqual(harness.stub.setCalls.count, 2)
        XCTAssertEqual(harness.routing.currentUID, wireless)
        XCTAssertNil(harness.routing.error)
    }

    // MARK: Settings list

    func testPriorityEntriesShowConnectionStateAndRefreshStoredNames() async {
        let harness = makeHarness(
            connected: [builtIn, headset],
            current: builtIn,
            priority: [
                AudioDeviceSelection(uid: wireless, lastKnownName: "Wireless microphone"),
                AudioDeviceSelection(uid: builtIn, lastKnownName: "Stale name"),
            ]
        )
        await drainTasks()

        XCTAssertEqual(harness.routing.priorityEntries, [
            AudioDevicePriorityEntry(
                uid: wireless,
                displayName: "Wireless microphone",
                isConnected: false,
                isCurrent: false
            ),
            AudioDevicePriorityEntry(
                uid: builtIn,
                displayName: "Name of built-in",
                isConnected: true,
                isCurrent: true
            ),
        ])
        XCTAssertEqual(harness.saved.last?.priority.last?.lastKnownName, "Name of built-in")
        XCTAssertEqual(harness.routing.unrankedDevices.map(\.uid), [headset])
    }

    func testAddingAndRemovingRankedDevices() async {
        let harness = makeHarness(
            connected: [wireless, builtIn, headset],
            current: headset,
            ranked: []
        )
        await drainTasks()

        harness.routing.addPriority(uid: builtIn)
        await drainTasks()
        XCTAssertEqual(harness.stub.setCalls, [setCall(builtIn)])

        harness.routing.addPriority(uid: wireless)
        harness.routing.addPriority(uid: wireless)
        harness.routing.addPriority(uid: "not-connected")
        await drainTasks()
        XCTAssertEqual(harness.routing.priorityEntries.map(\.uid), [builtIn, wireless])
        XCTAssertEqual(harness.stub.setCalls, [setCall(builtIn)])

        harness.routing.removePriority(uid: builtIn)
        await drainTasks()
        XCTAssertEqual(harness.routing.priorityEntries.map(\.uid), [wireless])
        XCTAssertEqual(harness.stub.setCalls, [setCall(builtIn), setCall(wireless)])
    }

    // MARK: Harness

    @MainActor
    private struct Harness {
        let routing: AudioDeviceRouting
        let stub: StubAudioDeviceSystem
        let clock: ManualAudioClock
        let recorder: PreferencesRecorder
        let sample: ([String], String?) -> AudioDeviceTopologySample

        var saved: [AudioDeviceRoutingPreferences] { recorder.values }

        /// The device list changes; the default may move with it.
        func changeDevices(to uids: [String], current: String?) async {
            stub.sample = sample(uids, current)
            stub.emit(.devicesChanged)
            stub.emit(.defaultChanged)
            await settle()
        }

        /// Only the default moves.
        func changeDefault(to uid: String?) async {
            stub.setDefaultWithoutRecording(uid)
            stub.emit(.defaultChanged)
            await settle()
        }

        private func settle() async {
            for _ in 0..<20 { await Task.yield() }
            clock.advance(by: 0.2)
            for _ in 0..<40 { await Task.yield() }
        }
    }

    private var objectIDs: [String: UInt32] {
        [wireless: 10, builtIn: 20, headset: 30, extra: 40]
    }

    private func setCall(_ uid: String) -> AudioDeviceSetCall {
        AudioDeviceSetCall(objectID: objectIDs[uid] ?? 0, uid: uid)
    }

    private func makeHarness(
        connected: [String],
        current: String?,
        ranked: [String]
    ) -> Harness {
        makeHarness(
            connected: connected,
            current: current,
            priority: ranked.map { AudioDeviceSelection(uid: $0, lastKnownName: "Name of \($0)") }
        )
    }

    private func makeHarness(
        connected: [String],
        current: String?,
        priority: [AudioDeviceSelection]
    ) -> Harness {
        let objectIDs = objectIDs
        let sample: ([String], String?) -> AudioDeviceTopologySample = { uids, current in
            AudioDeviceTopologySample(
                devices: uids.map { uid in
                    AudioDeviceSnapshot(
                        objectID: objectIDs[uid] ?? 0,
                        uid: uid,
                        displayName: "Name of \(uid)",
                        transportType: 0,
                        hasStreams: true,
                        isAlive: true,
                        canBeDefault: true,
                        isHidden: false
                    )
                },
                defaultUID: current
            )
        }
        let stub = StubAudioDeviceSystem(sample: sample(connected, current))
        let clock = ManualAudioClock()
        let recorder = PreferencesRecorder()
        let controller = AudioDeviceController(
            direction: .input,
            client: stub.client,
            policy: AudioDeviceStabilityPolicy(
                eventCoalesce: 0.2,
                reconnectWindow: 2,
                flapWindow: 20,
                recoveryQuiet: 15,
                recoveryProbeGap: 0.5,
                confirmationTimeout: 2,
                successStability: 0
            ),
            clock: clock.controllerClock,
            logger: AudioDeviceDiagnosticLogger { _ in },
            automaticallyObserves: true
        )
        let routing = AudioDeviceRouting(
            direction: .input,
            preferences: AudioDeviceRoutingPreferences(
                priority: priority,
                followsPriority: true
            ),
            persist: { recorder.values.append($0) },
            controller: controller,
            clock: clock.controllerClock
        )
        return Harness(
            routing: routing,
            stub: stub,
            clock: clock,
            recorder: recorder,
            sample: sample
        )
    }

    private func drainTasks() async {
        for _ in 0..<40 { await Task.yield() }
    }
}

@MainActor
private final class PreferencesRecorder {
    var values: [AudioDeviceRoutingPreferences] = []
}
