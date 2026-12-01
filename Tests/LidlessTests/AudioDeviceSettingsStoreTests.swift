import Foundation
import XCTest

final class AudioDeviceSettingsStoreTests: XCTestCase {
    private let wireless = AudioDeviceSelection(
        uid: "AppleUSBAudioEngine:Wireless",
        lastKnownName: "Wireless microphone"
    )
    private let builtIn = AudioDeviceSelection(
        uid: "BuiltInMicrophoneDevice",
        lastKnownName: "MacBook Pro Microphone"
    )

    func testMissingMalformedAndOversizedPreferencesFallBackToDefaults() {
        withDefaults { store, defaults in
            XCTAssertEqual(
                store.loadAudioDeviceRoutingPreferences(for: .input),
                .defaults(for: .input)
            )
            XCTAssertEqual(
                store.loadAudioDeviceRoutingPreferences(for: .output),
                .defaults(for: .output)
            )

            defaults.set(Data("not-json".utf8), forKey: "audioInputRoutingPreferences")
            XCTAssertEqual(
                store.loadAudioDeviceRoutingPreferences(for: .input),
                .defaults(for: .input)
            )

            defaults.set(
                Data(repeating: 0x41, count: 16 * 1024 + 1),
                forKey: "audioInputRoutingPreferences"
            )
            XCTAssertEqual(
                store.loadAudioDeviceRoutingPreferences(for: .input),
                .defaults(for: .input)
            )
        }
    }

    func testInputAndOutputPreferencesPersistIndependently() {
        withDefaults { store, defaults in
            let input = AudioDeviceRoutingPreferences(
                priority: [wireless, builtIn],
                followsPriority: true,
                manualUID: builtIn.uid
            )
            let output = AudioDeviceRoutingPreferences(
                priority: [AudioDeviceSelection(uid: "bt:output", lastKnownName: "Headset")],
                followsPriority: false
            )

            store.saveAudioDeviceRoutingPreferences(input, for: .input)
            store.saveAudioDeviceRoutingPreferences(output, for: .output)

            let reloaded = SettingsStore(defaults: defaults)
            XCTAssertEqual(reloaded.loadAudioDeviceRoutingPreferences(for: .input), input)
            XCTAssertEqual(reloaded.loadAudioDeviceRoutingPreferences(for: .output), output)
        }
    }

    func testSavingDefaultsRemovesTheStoredValue() {
        withDefaults { store, defaults in
            store.saveAudioDeviceRoutingPreferences(
                AudioDeviceRoutingPreferences(priority: [wireless], followsPriority: true),
                for: .input
            )
            XCTAssertNotNil(defaults.data(forKey: "audioInputRoutingPreferences"))

            store.saveAudioDeviceRoutingPreferences(.defaults(for: .input), for: .input)

            XCTAssertNil(defaults.object(forKey: "audioInputRoutingPreferences"))
        }
    }

    func testRetiredInputSwitchSlotsBecomeRanksOneAndTwo() throws {
        try withDefaults { store, defaults in
            let legacy: [String: Any] = [
                "primary": ["uid": wireless.uid, "lastKnownName": wireless.lastKnownName],
                "secondary": ["uid": builtIn.uid, "lastKnownName": builtIn.lastKnownName],
            ]
            defaults.set(
                try JSONSerialization.data(withJSONObject: legacy),
                forKey: "audioInputSwitchConfiguration"
            )

            let expected = AudioDeviceRoutingPreferences(
                priority: [wireless, builtIn],
                followsPriority: true
            )
            XCTAssertEqual(store.loadAudioDeviceRoutingPreferences(for: .input), expected)
            XCTAssertNil(defaults.object(forKey: "audioInputSwitchConfiguration"))
            // The migrated value is stored, so it survives without the old key.
            XCTAssertEqual(
                SettingsStore(defaults: defaults)
                    .loadAudioDeviceRoutingPreferences(for: .input),
                expected
            )
            XCTAssertEqual(
                store.loadAudioDeviceRoutingPreferences(for: .output),
                .defaults(for: .output)
            )
        }
    }

    func testCorruptRetiredSwitchIsDiscardedInsteadOfRetried() {
        withDefaults { store, defaults in
            defaults.set(Data("not-json".utf8), forKey: "audioInputSwitchConfiguration")

            XCTAssertEqual(
                store.loadAudioDeviceRoutingPreferences(for: .input),
                .defaults(for: .input)
            )
            XCTAssertNil(defaults.object(forKey: "audioInputSwitchConfiguration"))
        }
    }

    private func withDefaults(
        _ body: (SettingsStore, UserDefaults) throws -> Void
    ) rethrows {
        let suite = "lidless.test.audio-device-settings.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }

        try body(SettingsStore(defaults: defaults), defaults)
    }
}
