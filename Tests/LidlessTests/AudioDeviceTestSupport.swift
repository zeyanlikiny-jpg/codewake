import Foundation

// Deterministic stand-ins for Core Audio and time, shared by the audio
// device controller and routing tests.

@MainActor
final class ManualAudioClock {
    private struct Sleeper {
        let deadline: TimeInterval
        let continuation: CheckedContinuation<Void, Never>
    }

    private(set) var now: TimeInterval = 0
    private(set) var requestedSleeps: [TimeInterval] = []
    private var sleepers: [UUID: Sleeper] = [:]

    var controllerClock: AudioDeviceControllerClock {
        AudioDeviceControllerClock(
            now: { self.now },
            sleep: { seconds in await self.sleep(seconds) }
        )
    }

    func advance(by interval: TimeInterval) {
        now += interval
        let ready = sleepers.filter { $0.value.deadline <= now }
        for (id, sleeper) in ready {
            sleepers[id] = nil
            sleeper.continuation.resume()
        }
    }

    private func sleep(_ interval: TimeInterval) async {
        requestedSleeps.append(interval)
        guard interval > 0 else { return }
        let id = UUID()
        await withTaskCancellationHandler(operation: {
            await withCheckedContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume()
                } else {
                    sleepers[id] = Sleeper(
                        deadline: now + interval,
                        continuation: continuation
                    )
                }
            }
        }, onCancel: {
            Task { @MainActor [weak self] in self?.cancel(id: id) }
        })
    }

    private func cancel(id: UUID) {
        guard let sleeper = sleepers.removeValue(forKey: id) else { return }
        sleeper.continuation.resume()
    }
}

@MainActor
final class StubAudioDeviceSystem {
    var sample: AudioDeviceTopologySample
    var failNextReads = 0
    var setError: Error?
    var applySetToDefault = true
    private(set) var readCount = 0
    private(set) var setCalls: [AudioDeviceSetCall] = []
    private var observer: ((AudioDeviceSystemEvent) -> Void)?

    init(sample: AudioDeviceTopologySample) {
        self.sample = sample
    }

    var client: AudioDeviceClient {
        AudioDeviceClient(
            readTopology: {
                self.readCount += 1
                if self.failNextReads > 0 {
                    self.failNextReads -= 1
                    throw AudioDeviceStubFailure.failed
                }
                return self.sample
            },
            setDefault: { objectID, uid in
                self.setCalls.append(AudioDeviceSetCall(objectID: objectID, uid: uid))
                if let setError = self.setError { throw setError }
                guard self.sample.devices.contains(where: {
                    $0.objectID == objectID && $0.uid == uid
                }) else { throw AudioDeviceStubFailure.failed }
                if self.applySetToDefault { self.setDefaultWithoutRecording(uid) }
            },
            observeChanges: { handler in
                self.observer = handler
                return AudioDeviceObservation { [weak self] in self?.observer = nil }
            }
        )
    }

    func setDefaultWithoutRecording(_ uid: String?) {
        sample = AudioDeviceTopologySample(
            devices: sample.devices,
            defaultUID: uid
        )
    }

    func emit(_ event: AudioDeviceSystemEvent) {
        observer?(event)
    }
}

struct AudioDeviceSetCall: Equatable {
    let objectID: UInt32
    let uid: String
}

@MainActor
final class AudioDeviceEventRecorder {
    var values: [AudioDeviceDiagnosticEvent] = []
}

enum AudioDeviceStubFailure: Error {
    case failed
}
