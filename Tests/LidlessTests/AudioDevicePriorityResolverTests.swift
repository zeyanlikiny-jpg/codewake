import XCTest

final class AudioDevicePriorityResolverTests: XCTestCase {
    private let wireless = AudioDeviceSelection(uid: "usb-wireless", lastKnownName: "Wireless microphone")
    private let builtIn = AudioDeviceSelection(uid: "built-in", lastKnownName: "MacBook Pro Microphone")
    private let headset = "bt-headset:input"

    func testHighestRankedConnectedDeviceWins() {
        let resolution = resolve(
            current: builtIn.uid,
            live: [wireless.uid, builtIn.uid, headset]
        )

        XCTAssertEqual(resolution.decision, .select(wireless.uid))
        XCTAssertFalse(resolution.releasesManualSelection)
    }

    func testFallsToNextRankWhenTheFirstIsAway() {
        XCTAssertEqual(
            resolve(current: headset, live: [builtIn.uid, headset]).decision,
            .select(builtIn.uid)
        )
    }

    func testKeepsTheDefaultThatAlreadyMatchesTheRanking() {
        XCTAssertEqual(
            resolve(current: wireless.uid, live: [wireless.uid, builtIn.uid]).decision,
            .keep
        )
    }

    func testUnrankedDeviceIsNeverChosenAndRevertsToARankedOne() {
        // macOS hands the input to a headset that just connected.
        XCTAssertEqual(
            resolve(current: headset, live: [wireless.uid, builtIn.uid, headset]).decision,
            .select(wireless.uid)
        )
        // With no ranked device connected, the system's choice stands.
        XCTAssertEqual(resolve(current: headset, live: [headset]).decision, .keep)
    }

    func testManualPickOutranksTheListWhileConnected() {
        let resolution = resolve(
            manual: builtIn.uid,
            current: wireless.uid,
            live: [wireless.uid, builtIn.uid]
        )

        XCTAssertEqual(resolution.decision, .select(builtIn.uid))
        XCTAssertFalse(resolution.releasesManualSelection)
        XCTAssertEqual(
            resolve(
                manual: builtIn.uid,
                current: builtIn.uid,
                live: [wireless.uid, builtIn.uid]
            ).decision,
            .keep
        )
    }

    func testManualPickMayBeADeviceOutsideTheRanking() {
        XCTAssertEqual(
            resolve(
                manual: headset,
                current: wireless.uid,
                live: [wireless.uid, builtIn.uid, headset]
            ).decision,
            .select(headset)
        )
    }

    func testManualPickHoldsWhileItsDeviceIsReconnecting() {
        let resolution = resolve(
            manual: headset,
            current: builtIn.uid,
            live: [wireless.uid, builtIn.uid],
            reconnecting: [headset]
        )

        XCTAssertEqual(resolution.decision, .hold)
        XCTAssertFalse(resolution.releasesManualSelection)
    }

    func testManualPickIsReleasedOnceItsDeviceIsGone() {
        let resolution = resolve(
            manual: headset,
            current: builtIn.uid,
            live: [wireless.uid, builtIn.uid]
        )

        XCTAssertEqual(resolution.decision, .select(wireless.uid))
        XCTAssertTrue(resolution.releasesManualSelection)
    }

    func testHoldsWhileAHigherRankIsReconnecting() {
        XCTAssertEqual(
            resolve(
                current: headset,
                live: [builtIn.uid, headset],
                reconnecting: [wireless.uid]
            ).decision,
            .hold
        )
    }

    func testUnstableRankedDeviceSitsOutButUnstableManualPickIsHonoured() {
        XCTAssertEqual(
            resolve(
                current: headset,
                live: [wireless.uid, builtIn.uid, headset],
                unstable: [wireless.uid]
            ).decision,
            .select(builtIn.uid)
        )
        XCTAssertEqual(
            resolve(
                manual: wireless.uid,
                current: builtIn.uid,
                live: [wireless.uid, builtIn.uid],
                unstable: [wireless.uid]
            ).decision,
            .select(wireless.uid)
        )
    }

    func testNothingIsChosenWhileAutomationIsOffOrTheListIsEmpty() {
        let off = AudioDevicePriorityResolver.resolve(
            preferences: AudioDeviceRoutingPreferences(
                priority: [wireless, builtIn],
                followsPriority: false,
                manualUID: builtIn.uid
            ),
            currentUID: headset,
            liveUIDs: [wireless.uid, builtIn.uid, headset],
            reconnectingUIDs: [],
            unstableUIDs: []
        )
        XCTAssertEqual(off.decision, .keep)
        XCTAssertTrue(off.releasesManualSelection)

        let empty = AudioDevicePriorityResolver.resolve(
            preferences: AudioDeviceRoutingPreferences(followsPriority: true),
            currentUID: headset,
            liveUIDs: [wireless.uid, headset],
            reconnectingUIDs: [],
            unstableUIDs: []
        )
        XCTAssertEqual(empty.decision, .keep)
        XCTAssertFalse(empty.releasesManualSelection)
    }

    func testPreferencesSanitizeDuplicatesBlanksAndOrphanedManualPick() {
        let messy = AudioDeviceRoutingPreferences(
            priority: [
                AudioDeviceSelection(uid: " usb-wireless ", lastKnownName: " Wireless "),
                AudioDeviceSelection(uid: "", lastKnownName: "Nameless"),
                AudioDeviceSelection(uid: "usb-wireless", lastKnownName: "Duplicate"),
                builtIn,
            ],
            followsPriority: true,
            manualUID: "  built-in "
        )

        XCTAssertEqual(messy.sanitized(), AudioDeviceRoutingPreferences(
            priority: [
                AudioDeviceSelection(uid: "usb-wireless", lastKnownName: "Wireless"),
                builtIn,
            ],
            followsPriority: true,
            manualUID: "built-in"
        ))

        var passive = messy
        passive.followsPriority = false
        XCTAssertNil(passive.sanitized().manualUID)
        XCTAssertFalse(passive.sanitized().isAutomationActive)
    }

    func testPriorityListIsCappedAndDefaultsDifferByDirection() {
        let many = AudioDeviceRoutingPreferences(
            priority: (0..<40).map {
                AudioDeviceSelection(uid: "uid-\($0)", lastKnownName: "Device \($0)")
            },
            followsPriority: true
        )
        XCTAssertEqual(
            many.sanitized().priority.count,
            AudioDeviceRoutingPreferences.maximumPriorityCount
        )
        XCTAssertEqual(many.sanitized().priority.first?.uid, "uid-0")

        XCTAssertTrue(AudioDeviceRoutingPreferences.defaults(for: .input).followsPriority)
        XCTAssertFalse(AudioDeviceRoutingPreferences.defaults(for: .output).followsPriority)
        XCTAssertFalse(AudioDeviceRoutingPreferences.defaults(for: .input).isAutomationActive)
    }

    private func resolve(
        manual: String? = nil,
        current: String?,
        live: Set<String>,
        reconnecting: Set<String> = [],
        unstable: Set<String> = []
    ) -> AudioDevicePriorityResolution {
        AudioDevicePriorityResolver.resolve(
            preferences: AudioDeviceRoutingPreferences(
                priority: [wireless, builtIn],
                followsPriority: true,
                manualUID: manual
            ),
            currentUID: current,
            liveUIDs: live,
            reconnectingUIDs: reconnecting,
            unstableUIDs: unstable
        )
    }
}
