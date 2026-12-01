import Foundation

/// The two independent halves of the macOS sound routing. Core Audio exposes a
/// separate default device for each, so changing one never moves the other.
public enum AudioDeviceDirection: String, Codable, CaseIterable, Sendable {
    case input
    case output
}

/// A persisted reference to an audio device. Core Audio object IDs are process-
/// local and transient, so only the device UID is used as identity.
public struct AudioDeviceSelection: Codable, Equatable, Sendable {
    public var uid: String
    public var lastKnownName: String

    public init(uid: String, lastKnownName: String) {
        self.uid = uid
        self.lastKnownName = lastKnownName
    }

    func sanitized() -> AudioDeviceSelection? {
        let cleanUID = uid.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanUID.isEmpty else { return nil }

        return AudioDeviceSelection(
            uid: cleanUID,
            lastKnownName: lastKnownName.trimmingCharacters(in: .whitespacesAndNewlines)
        )
    }
}

/// One direction's routing preferences: the user's ranked devices, whether the
/// ranking is applied automatically, and the device the user picked by hand.
public struct AudioDeviceRoutingPreferences: Codable, Equatable, Sendable {
    public static let maximumPriorityCount = 16

    /// Most preferred first. Offline devices stay in the list so they regain
    /// their rank when they reconnect.
    public var priority: [AudioDeviceSelection]
    public var followsPriority: Bool
    /// A device the user chose explicitly. It outranks the whole list until it
    /// disconnects, at which point it is forgotten.
    public var manualUID: String?

    public init(
        priority: [AudioDeviceSelection] = [],
        followsPriority: Bool,
        manualUID: String? = nil
    ) {
        self.priority = priority
        self.followsPriority = followsPriority
        self.manualUID = manualUID
    }

    /// Input ranking is on as soon as the user builds a list. Output ranking is
    /// opt-in because most people already steer output from the system menu.
    public static func defaults(
        for direction: AudioDeviceDirection
    ) -> AudioDeviceRoutingPreferences {
        AudioDeviceRoutingPreferences(followsPriority: direction == .input)
    }

    private enum CodingKeys: String, CodingKey {
        case priority
        case followsPriority
        case manualUID
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        priority = try container.decodeIfPresent(
            [AudioDeviceSelection].self,
            forKey: .priority
        ) ?? []
        followsPriority = try container.decodeIfPresent(
            Bool.self,
            forKey: .followsPriority
        ) ?? false
        manualUID = try container.decodeIfPresent(String.self, forKey: .manualUID)
    }

    /// CodeWake stays passive until the user both ranks a device and leaves
    /// automatic selection on. A passive direction never overrides macOS.
    public var isAutomationActive: Bool {
        followsPriority && !priority.isEmpty
    }

    /// Repairs preferences loaded from disk without guessing replacement
    /// devices. The first entry wins when the same UID appears twice, and a
    /// manual pin cannot outlive the automation that enforces it.
    public func sanitized() -> AudioDeviceRoutingPreferences {
        var seen = Set<String>()
        var cleanPriority: [AudioDeviceSelection] = []
        for selection in priority {
            guard let clean = selection.sanitized(),
                  seen.insert(clean.uid).inserted else { continue }
            cleanPriority.append(clean)
            if cleanPriority.count == Self.maximumPriorityCount { break }
        }

        let cleanManual = manualUID?.trimmingCharacters(in: .whitespacesAndNewlines)
        let automationActive = followsPriority && !cleanPriority.isEmpty
        return AudioDeviceRoutingPreferences(
            priority: cleanPriority,
            followsPriority: followsPriority,
            manualUID: automationActive && cleanManual?.isEmpty == false
                ? cleanManual
                : nil
        )
    }
}

enum AudioDevicePriorityDecision: Equatable, Sendable {
    /// The current default is already right, or CodeWake has no opinion.
    case keep
    /// A preferred device dropped a moment ago and may come straight back.
    /// Choosing a lower rank now would only cause a second switch.
    case hold
    case select(String)
}

struct AudioDevicePriorityResolution: Equatable, Sendable {
    let decision: AudioDevicePriorityDecision
    /// The manually chosen device is gone, so its pin must be forgotten.
    let releasesManualSelection: Bool
}

enum AudioDevicePriorityResolver {
    /// Picks the device one direction should use.
    ///
    /// A connected manual choice always wins. Otherwise the first connected,
    /// stable entry of the ranking wins. Devices outside the ranking are never
    /// chosen automatically, and nothing is chosen while automation is off.
    static func resolve(
        preferences: AudioDeviceRoutingPreferences,
        currentUID: String?,
        liveUIDs: Set<String>,
        reconnectingUIDs: Set<String>,
        unstableUIDs: Set<String>
    ) -> AudioDevicePriorityResolution {
        let trimmedManual = preferences.manualUID?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let hadManual = trimmedManual?.isEmpty == false
        let preferences = preferences.sanitized()
        guard preferences.isAutomationActive else {
            return AudioDevicePriorityResolution(
                decision: .keep,
                releasesManualSelection: hadManual
            )
        }

        var releasesManualSelection = false
        if let manualUID = preferences.manualUID {
            if liveUIDs.contains(manualUID) {
                return AudioDevicePriorityResolution(
                    decision: manualUID == currentUID ? .keep : .select(manualUID),
                    releasesManualSelection: false
                )
            }
            if reconnectingUIDs.contains(manualUID) {
                return AudioDevicePriorityResolution(
                    decision: .hold,
                    releasesManualSelection: false
                )
            }
            releasesManualSelection = true
        }

        for selection in preferences.priority {
            let uid = selection.uid
            if liveUIDs.contains(uid) {
                // A device that keeps dropping would drag the default back and
                // forth, so it sits out until the controller trusts it again.
                if unstableUIDs.contains(uid) { continue }
                return AudioDevicePriorityResolution(
                    decision: uid == currentUID ? .keep : .select(uid),
                    releasesManualSelection: releasesManualSelection
                )
            }
            if reconnectingUIDs.contains(uid) {
                return AudioDevicePriorityResolution(
                    decision: .hold,
                    releasesManualSelection: releasesManualSelection
                )
            }
        }
        return AudioDevicePriorityResolution(
            decision: .keep,
            releasesManualSelection: releasesManualSelection
        )
    }
}
