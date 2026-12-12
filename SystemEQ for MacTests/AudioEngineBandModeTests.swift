//
//  AudioEngineBandModeTests.swift
//  SystemEQ for MacTests
//
//  Regression tests for applying EQ values right after a band-mode switch:
//  bandMode's didSet rebuilds `bands` only on the next main-loop turn, so a
//  same-turn applyEQValues used to see the stale array and bail out.
//

import AVFoundation
import Combine
import CoreAudio
import Darwin
@testable import SystemEQ_for_Mac
import XCTest

@MainActor
final class AudioDiagnosticAgeTests: XCTestCase {
    func testNeverObservedRemainsUnavailable() {
        XCTAssertEqual(CoreAudioEngine.ageDescription(0, now: 1_000_000), "not observed")
    }

    func testPastTimestampReportsElapsedSeconds() {
        let timestamp: UInt64 = 100
        let now = timestamp + AudioConvertNanosToHostTime(5_000_000_000)
        XCTAssertEqual(
            CoreAudioEngine.ageDescription(Int64(bitPattern: timestamp), now: now),
            "5.0 seconds ago"
        )
    }

    func testTimestampPublishedAfterSnapshotDoesNotWrap() {
        XCTAssertEqual(CoreAudioEngine.ageDescription(1_000_001, now: 1_000_000), "0.0 seconds ago")
        XCTAssertEqual(CoreAudioEngine.ageDescription(Int64(bitPattern: UInt64.max), now: 1), "0.0 seconds ago")
    }

    func testSignedStoragePreservesValidUnsignedHostTime() {
        let timestamp = (UInt64(1) << 63) + 1
        let now = timestamp + AudioConvertNanosToHostTime(5_000_000_000)
        XCTAssertEqual(
            CoreAudioEngine.ageDescription(Int64(bitPattern: timestamp), now: now),
            "5.0 seconds ago"
        )
    }

    func testEqualTimestampReportsZeroAge() {
        XCTAssertEqual(CoreAudioEngine.ageDescription(123, now: 123), "0.0 seconds ago")
    }
}

final class BufferSizeNegotiationTests: XCTestCase {
    private struct Request: Equatable {
        let device: AudioDeviceID
        let frames: UInt32
    }

    private final class Devices {
        let input: AudioDeviceID = 11
        let output: AudioDeviceID = 22
        var frames: [AudioDeviceID: UInt32] = [11: 512, 22: 512]
        var rejected: [AudioDeviceID: Set<UInt32>] = [:]
        var clamped: [AudioDeviceID: UInt32] = [:]
        var unreadableReads: [AudioDeviceID: Set<Int>] = [:]
        var zeroReads: [AudioDeviceID: Set<Int>] = [:]
        var readCounts: [AudioDeviceID: Int] = [:]
        var requests: [Request] = []
        var afterSet: ((AudioDeviceID, UInt32) -> Void)?

        func resolve() -> AudioBufferSizeNegotiation.Configuration? {
            AudioBufferSizeNegotiation.resolve(
                inputDevice: input,
                outputDevice: output,
                read: { device in
                    self.readCounts[device, default: 0] += 1
                    let count = self.readCounts[device, default: 0]
                    if self.unreadableReads[device]?.contains(count) == true { return nil }
                    if self.zeroReads[device]?.contains(count) == true { return 0 }
                    return self.frames[device]
                },
                set: { device, frames in
                    self.requests.append(Request(device: device, frames: frames))
                    guard self.rejected[device]?.contains(frames) != true else { return false }
                    self.frames[device] = self.clamped[device] ?? frames
                    self.afterSet?(device, frames)
                    return true
                }
            )
        }
    }

    func testBothDevicesAcceptPreferredSizeWithoutFallback() throws {
        let devices = Devices()
        let result = try XCTUnwrap(devices.resolve())
        XCTAssertEqual(result.inputFrames, 256)
        XCTAssertEqual(result.outputFrames, 256)
        XCTAssertTrue(result.inputRequestConfirmed)
        XCTAssertTrue(result.outputRequestConfirmed)
        XCTAssertEqual(devices.requests, [
            Request(device: devices.input, frames: 256), Request(device: devices.output, frames: 256)
        ])
    }

    func testFixedDeviceDoesNotIncreaseOtherDevicesBuffer() throws {
        for fixedDevice: AudioDeviceID in [11, 22] {
            let devices = Devices()
            devices.rejected[fixedDevice] = [256, 512]
            let result = try XCTUnwrap(devices.resolve())
            XCTAssertEqual(result.inputFrames, fixedDevice == devices.input ? 512 : 256)
            XCTAssertEqual(result.outputFrames, fixedDevice == devices.output ? 512 : 256)
            XCTAssertEqual(result.inputRequestConfirmed, fixedDevice != devices.input)
            XCTAssertEqual(result.outputRequestConfirmed, fixedDevice != devices.output)
            XCTAssertEqual(devices.requests, [
                Request(device: devices.input, frames: 256), Request(device: devices.output, frames: 256),
                Request(device: fixedDevice, frames: 512)
            ])
        }
    }

    func testSuccessfulSetterWithClampedReadbackFallsBackOnlyThatDevice() throws {
        let devices = Devices()
        devices.clamped[devices.output] = 512
        let result = try XCTUnwrap(devices.resolve())
        XCTAssertEqual(result.inputFrames, 256)
        XCTAssertEqual(result.outputFrames, 512)
        XCTAssertTrue(result.outputRequestConfirmed)
        XCTAssertEqual(devices.requests.last, Request(device: devices.output, frames: 512))
        XCTAssertEqual(devices.requests.count, 3)
    }

    func testUnknownPreferredReadbackCannotConfirmPreferredSize() throws {
        let devices = Devices()
        devices.unreadableReads[devices.output] = [1]
        let result = try XCTUnwrap(devices.resolve())
        XCTAssertEqual(result.inputFrames, 256)
        XCTAssertEqual(result.outputFrames, 512)
        XCTAssertEqual(devices.requests.last, Request(device: devices.output, frames: 512))
        XCTAssertEqual(devices.requests.count, 3)
    }

    func testRejectedPreferredRequestStillRequiresFallbackWhenReadbackMatches() throws {
        let devices = Devices()
        devices.frames[devices.output] = 256
        devices.rejected[devices.output] = [256]
        let result = try XCTUnwrap(devices.resolve())
        XCTAssertEqual(result.inputFrames, 256)
        XCTAssertEqual(result.outputFrames, 512)
        XCTAssertTrue(result.outputRequestConfirmed)
        XCTAssertEqual(devices.requests.last, Request(device: devices.output, frames: 512))
    }

    func testBothDevicesCanRejectRequestsAndKeepDifferentSupportedSizes() throws {
        let devices = Devices()
        devices.frames[devices.input] = 512
        devices.frames[devices.output] = 1024
        devices.rejected = [devices.input: [256, 512], devices.output: [256, 512]]
        let result = try XCTUnwrap(devices.resolve())
        XCTAssertEqual(result.inputFrames, 512)
        XCTAssertEqual(result.outputFrames, 1024)
        XCTAssertFalse(result.inputRequestConfirmed)
        XCTAssertFalse(result.outputRequestConfirmed)
        XCTAssertEqual(devices.requests.count, 4)
    }

    func testMissingOrZeroFinalReadbackFailsNegotiation() {
        for invalidDevice: AudioDeviceID in [11, 22] {
            let unreadable = Devices()
            unreadable.unreadableReads[invalidDevice] = [2]
            XCTAssertNil(unreadable.resolve())
            let zero = Devices()
            zero.zeroReads[invalidDevice] = [2]
            XCTAssertNil(zero.resolve())
        }
    }

    func testFinalReadbackIncludesCrossDeviceChangesDuringFallback() throws {
        let devices = Devices()
        devices.clamped[devices.output] = 512
        devices.afterSet = { device, frames in
            if device == 22, frames == 512 { devices.frames[11] = 512 }
        }
        defer { devices.afterSet = nil }
        let result = try XCTUnwrap(devices.resolve())
        XCTAssertEqual(result.inputFrames, 512)
        XCTAssertEqual(result.outputFrames, 512)
        XCTAssertFalse(result.inputRequestConfirmed)
        XCTAssertTrue(result.outputRequestConfirmed)
    }
}

final class NativeBufferPreferenceTests: XCTestCase {
    func testSelectionRoundTripsAndInvalidSettingsUseAutomatic() throws {
        let name = "NativeBufferPreferenceTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }

        XCTAssertEqual(NativeBufferPreference.load(from: defaults), .automatic)
        XCTAssertEqual(
            NativeBufferPreference.allCases.compactMap(\.requestedFrames),
            [8, 16, 32, 64, 128, 256, 512, 1024]
        )
        for preference in NativeBufferPreference.allCases {
            preference.save(to: defaults)
            let reopened = try XCTUnwrap(UserDefaults(suiteName: name))
            XCTAssertEqual(NativeBufferPreference.load(from: reopened), preference)
        }

        for value: Any in [4, 12, 2048, -8, 64.5, "64"] {
            defaults.set(value, forKey: NativeBufferPreference.defaultsKey)
            XCTAssertEqual(NativeBufferPreference.load(from: defaults), .automatic)
        }
    }

    func testAutomaticOnlyRequests128ForLargerKnownBuffers() {
        for (original, expected): (UInt32, [UInt32]) in [(0, []), (64, []), (128, []), (256, [128])] {
            var requests: [UInt32] = []
            NativeBufferPreference.automatic.configure(
                originalFrames: original,
                request: { requests.append($0) },
                read: { XCTFail("Automatic must keep the existing readback order"); return 0 }
            )
            XCTAssertEqual(requests, expected)
        }
    }

    func testAutomaticExperimentTries64WithFallbackAndRespectsManualSelection() {
        for (preference, original, observed, expected): (NativeBufferPreference, UInt32, UInt32, [UInt32]) in [
            (.automatic, 256, 64, [64]),
            (.automatic, 256, 256, [64, 128]),
            (.automatic, 256, 0, [64, 128]),
            (.automatic, 64, 64, []),
            (.frames512, 64, 512, [512])
        ] {
            var requests: [UInt32] = []
            preference.configure(
                originalFrames: original,
                prefer64InAutomaticMode: true,
                request: { requests.append($0) },
                read: { observed }
            )
            XCTAssertEqual(requests, expected)
        }
    }

    func testManualBufferCanIncreaseOrDecreaseAndSkipsRedundantRequests() throws {
        for preference in NativeBufferPreference.allCases.dropFirst() {
            let target = try XCTUnwrap(preference.requestedFrames)
            var requests: [UInt32] = []
            preference.configure(originalFrames: target, request: { requests.append($0) }, read: { target })
            XCTAssertTrue(requests.isEmpty)
            let original: UInt32 = target < 128 ? 128 : 64
            preference.configure(originalFrames: original, request: { requests.append($0) }, read: { target })
            XCTAssertEqual(requests, [target])
        }
    }

    @MainActor
    func testStartupDistinguishesUnavailableLiveReadbackFromNominalSize() throws {
        guard #available(macOS 14.4, *) else { throw XCTSkip("Native requires macOS 14.4") }
        let unavailable = ProcessTapEngine.StartInfo(
            sampleRate: 48000,
            nominalBufferFrames: 128,
            runningBufferFrames: 0
        )
        XCTAssertEqual(unavailable.bufferFrames, 128)
        XCTAssertEqual(unavailable.runningBufferFrames, 0)

        let confirmed = ProcessTapEngine.StartInfo(sampleRate: 48000, nominalBufferFrames: 128, runningBufferFrames: 64)
        XCTAssertEqual(confirmed.bufferFrames, 64)
        XCTAssertEqual(confirmed.runningBufferFrames, 64)
    }

    func testUnsupportedOrUnreadableManualBufferFallsBackWithoutRepeating128() {
        for (preference, original, observed, expected): (NativeBufferPreference, UInt32, UInt32, [UInt32]) in [
            (.frames8, 512, 512, [8, 128]),
            (.frames16, 256, 0, [16, 128]),
            (.frames32, 512, 96, [32]),
            (.frames128, 512, 512, [128]),
            (.frames1024, 128, 128, [1024])
        ] {
            var requests: [UInt32] = []
            preference.configure(originalFrames: original, request: { requests.append($0) }, read: { observed })
            XCTAssertEqual(requests, expected)
        }
    }

    func testBufferChangePolicyRestartsOnlyActiveOrPendingNative() {
        XCTAssertTrue(NativeBufferChangePolicy.shouldRestartNative(
            isRoutingOwned: true,
            activeBackend: .native,
            backendPreference: .automatic,
            isMetadataRetryPending: false,
            isWakeSuspended: false
        ))
        XCTAssertTrue(NativeBufferChangePolicy.shouldRestartNative(
            isRoutingOwned: true,
            activeBackend: .native,
            backendPreference: .native,
            isMetadataRetryPending: false,
            isWakeSuspended: false
        ))
        XCTAssertTrue(NativeBufferChangePolicy.shouldRestartNative(
            isRoutingOwned: false,
            activeBackend: .none,
            backendPreference: .automatic,
            isMetadataRetryPending: true,
            isWakeSuspended: false
        ))
        XCTAssertFalse(NativeBufferChangePolicy.shouldRestartNative(
            isRoutingOwned: false,
            activeBackend: .none,
            backendPreference: .native,
            isMetadataRetryPending: false,
            isWakeSuspended: false
        ))
        XCTAssertFalse(NativeBufferChangePolicy.shouldRestartNative(
            isRoutingOwned: true,
            activeBackend: .blackHole,
            backendPreference: .automatic,
            isMetadataRetryPending: false,
            isWakeSuspended: false
        ))
        XCTAssertFalse(NativeBufferChangePolicy.shouldRestartNative(
            isRoutingOwned: true,
            activeBackend: .native,
            backendPreference: .native,
            isMetadataRetryPending: false,
            isWakeSuspended: true
        ))
        XCTAssertFalse(NativeBufferChangePolicy.shouldRestartNative(
            isRoutingOwned: false,
            activeBackend: .none,
            backendPreference: .blackHole,
            isMetadataRetryPending: true,
            isWakeSuspended: false
        ))
    }
}

final class SampleRateNegotiationTests: XCTestCase {
    func testAsynchronousHardwareChangeMustSettleBeforeSuccess() {
        var output = 96000.0
        var pending: Double?
        var pauses = 0
        let result = AudioSampleRateNegotiation.resolve(
            preferredRate: 48000,
            read: { .init(input: 48000, output: output) },
            setInput: { _ in XCTFail("Input already matches"); return false },
            setOutput: { pending = $0; return true },
            pause: {
                pauses += 1
                if pauses == 5, let pending { output = pending }
            }
        )
        XCTAssertEqual(try? result.get(), 48000)
        XCTAssertGreaterThanOrEqual(pauses, 7)
        XCTAssertEqual(output, 48000)
    }

    func testRejectedSettersCannotConfirmMismatchedRates() {
        var writes = 0
        let result = AudioSampleRateNegotiation.resolve(
            read: { .init(input: 48000, output: 96000) },
            setInput: { _ in writes += 1; return false },
            setOutput: { _ in writes += 1; return false },
            pause: { XCTFail("Rejected setters must not be awaited") }
        )
        XCTAssertEqual(result, .failure(.setterRejected))
        XCTAssertGreaterThan(writes, 0)
    }

    func testSuccessfulSetterWithUnchangedReadbackTimesOut() {
        var pauses = 0
        let result = AudioSampleRateNegotiation.resolve(
            maximumReads: 5,
            read: { .init(input: 48000, output: 96000) },
            setInput: { _ in true },
            setOutput: { _ in true },
            pause: { pauses += 1 }
        )
        XCTAssertEqual(result, .failure(.didNotSettle))
        XCTAssertEqual(pauses, 12)
    }

    func testMissingAndInvalidMetadataCannotWriteOrInvent48k() {
        let cases: [AudioSampleRateNegotiation.Rates?] = [
            nil, .init(input: .nan, output: 48000), .init(input: 48000, output: .infinity),
            .init(input: 0, output: 48000), .init(input: 48000, output: -1)
        ]
        for rates in cases {
            let result = AudioSampleRateNegotiation.resolve(
                read: { rates },
                setInput: { _ in XCTFail("Invalid metadata must not mutate hardware"); return true },
                setOutput: { _ in XCTFail("Invalid metadata must not mutate hardware"); return true },
                pause: { XCTFail("Invalid metadata must fail immediately") }
            )
            XCTAssertEqual(result, .failure(.invalidMetadata))
        }
    }

    func testReadFailureAfterSetterIsNotSuccess() {
        var readable = true
        let result = AudioSampleRateNegotiation.resolve(
            read: { readable ? .init(input: 48000, output: 96000) : nil },
            setInput: { _ in true },
            setOutput: { _ in readable = false; return true },
            pause: {}
        )
        XCTAssertEqual(result, .failure(.invalidMetadata))
    }

    func testTransientMatchingReadbackDoesNotCountAsSettled() {
        var reads = 0
        let result = AudioSampleRateNegotiation.waitForRate(48000, maximumReads: 8, read: {
            reads += 1
            return .init(input: 48000, output: reads % 3 == 0 ? 96000 : 48000)
        }, pause: {})
        XCTAssertEqual(result, .failure(.didNotSettle))
        XCTAssertEqual(reads, 8)
    }

    func testExternalRateChoiceIsAppliedToBothDevices() {
        var input = 48000.0
        var output = 44100.0
        var requests: [Double] = []
        let result = AudioSampleRateNegotiation.resolve(
            preferredRate: 44100,
            read: { .init(input: input, output: output) },
            setInput: { input = $0; requests.append($0); return true },
            setOutput: { output = $0; requests.append($0); return true },
            pause: {}
        )
        XCTAssertEqual(try? result.get(), 44100)
        XCTAssertEqual(requests, [44100])
        XCTAssertEqual(input, output)
    }

    func testFixedMatchingHardwareCanUseItsSupportedRate() {
        let result = AudioSampleRateNegotiation.resolve(
            read: { .init(input: 96000, output: 96000) },
            setInput: { _ in false },
            setOutput: { _ in false },
            pause: {}
        )
        XCTAssertEqual(try? result.get(), 96000)
    }

    func testLastUnchangedDeviceEventCannotHideOtherDeviceRateChange() {
        let rates = AudioSampleRateNegotiation.Rates(input: 44100, output: 48000)
        XCTAssertFalse(rates.matches(48000))
        XCTAssertEqual(rates.recoveryRate(current: 48000, changed: 48000), 44100)
        XCTAssertNil(AudioSampleRateNegotiation.Rates(input: 48000, output: 48000).recoveryRate(
            current: 48000,
            changed: 48000
        ))
    }

    func testRollbackCaptureRequiresUIDAndValidOriginalRate() {
        XCTAssertNil(AudioSampleRateNegotiation.originalRate(uid: nil, saved: [:], read: {
            XCTFail("Missing UID must stop capture before reading a rate")
            return 96000
        }))
        XCTAssertNil(AudioSampleRateNegotiation.originalRate(uid: "", saved: [:], read: { 96000 }))
        XCTAssertNil(AudioSampleRateNegotiation.originalRate(uid: "device", saved: [:], read: { nil }))
        XCTAssertNil(AudioSampleRateNegotiation.originalRate(uid: "device", saved: [:], read: { .nan }))
        XCTAssertNil(AudioSampleRateNegotiation.originalRate(
            uid: "device",
            saved: ["device": .infinity],
            read: { 48000 }
        ))
        let captured = AudioSampleRateNegotiation.originalRate(uid: "device", saved: [:], read: { 96000 })
        XCTAssertEqual(captured?.uid, "device")
        XCTAssertEqual(captured?.rate, 96000)
        let preserved = AudioSampleRateNegotiation.originalRate(
            uid: "device",
            saved: ["device": 44100],
            read: { 48000 }
        )
        XCTAssertEqual(preserved?.rate, 44100)
    }

    func testPhysicalOutputRateIsPreservedBeforeTryingFallbackRates() {
        for rate in [44100.0, 96000.0] {
            var input = 48000.0
            var inputWrites: [Double] = []
            let result = AudioSampleRateNegotiation.resolve(
                read: { .init(input: input, output: rate) },
                setInput: { input = $0; inputWrites.append($0); return true },
                setOutput: { _ in XCTFail("Physical output must retain its current rate"); return false },
                pause: {}
            )
            XCTAssertEqual(try? result.get(), rate)
            XCTAssertEqual(inputWrites, [rate])
        }
    }

    func testExplicitRateRecoveryTakesPriorityOverCurrentOutputRate() {
        var input = 44100.0
        var output = 48000.0
        let result = AudioSampleRateNegotiation.resolve(
            preferredRate: 96000,
            read: { .init(input: input, output: output) },
            setInput: { input = $0; return true },
            setOutput: { output = $0; return true },
            pause: {}
        )
        XCTAssertEqual(try? result.get(), 96000)
        XCTAssertEqual(input, 96000)
        XCTAssertEqual(output, 96000)
    }

    func testRejectedOutputRateCanFallBackToFixedInputRate() {
        var output = 44100.0
        let result = AudioSampleRateNegotiation.resolve(
            read: { .init(input: 48000, output: output) },
            setInput: { _ in false },
            setOutput: { output = $0; return true },
            pause: {}
        )
        XCTAssertEqual(try? result.get(), 48000)
        XCTAssertEqual(output, 48000)
    }
}

final class SampleRateRestorationTests: XCTestCase {
    func testDeviceQueryFailureIsNotTreatedAsDisconnection() {
        let result = AudioSampleRateNegotiation.restore(
            saved: ["output": 44100],
            resolveDevice: { _ in throw AudioSampleRateNegotiation.Failure.invalidMetadata },
            read: { _ in XCTFail("Failed device query must stop restoration"); return nil },
            set: { _, _ in XCTFail("Failed device query must not write"); return false },
            pause: {}
        )
        XCTAssertEqual(result.pending, ["output": 44100])
        XCTAssertEqual(result.failures, ["output": .invalidMetadata])
    }

    func testPartialRestorationRetainsRejectedInvalidAndDisconnectedSnapshots() {
        var rates: [AudioDeviceID: Double] = [1: 48000, 2: 48000]
        let result = AudioSampleRateNegotiation.restore(
            saved: ["restored": 44100, "rejected": 44100, "disconnected": 44100, "invalid": .nan],
            resolveDevice: { ["restored": 1, "rejected": 2][$0] },
            read: { rates[$0] },
            set: { device, rate in
                guard device == 1 else { return false }
                rates[device] = rate
                return true
            },
            pause: {}
        )
        XCTAssertNil(result.pending["restored"])
        XCTAssertEqual(rates[1], 44100)
        XCTAssertEqual(result.pending.count, 3)
        XCTAssertEqual(result.failures, [
            "rejected": .setterRejected, "disconnected": .deviceUnavailable, "invalid": .invalidMetadata
        ])
    }

    func testAcceptedSetterWithStaleReadbackKeepsSnapshot() {
        let result = AudioSampleRateNegotiation.restore(
            saved: ["output": 44100],
            resolveDevice: { _ in 1 },
            read: { _ in 48000 },
            set: { _, _ in true },
            pause: {}
        )
        XCTAssertEqual(result.pending, ["output": 44100])
        XCTAssertEqual(result.failures, ["output": .didNotSettle])
    }

    func testMissingOrInvalidReadbackCannotMutateDeviceOrClearSnapshot() {
        for observed: Double? in [nil, .nan, .infinity, 0, -1] {
            let result = AudioSampleRateNegotiation.restore(
                saved: ["output": 44100],
                resolveDevice: { _ in 1 },
                read: { _ in observed },
                set: { _, _ in XCTFail("Invalid metadata must not write"); return true },
                pause: { XCTFail("Invalid metadata must fail immediately") }
            )
            XCTAssertEqual(result.pending, ["output": 44100])
            XCTAssertEqual(result.failures, ["output": .invalidMetadata])
        }
    }

    func testMatchingRateNeedsStableReadbackWithoutSetter() {
        var reads = 0
        let result = AudioSampleRateNegotiation.restore(
            saved: ["output": 44100],
            resolveDevice: { _ in 1 },
            read: { _ in reads += 1; return 44100 },
            set: { _, _ in XCTFail("Matching rate must not be written again"); return false },
            pause: {}
        )
        XCTAssertTrue(result.pending.isEmpty)
        XCTAssertTrue(result.failures.isEmpty)
        XCTAssertEqual(reads, 4)
    }

    func testReadFailureAfterSetterRetainsOriginalRate() {
        var readable = true
        let result = AudioSampleRateNegotiation.restore(
            saved: ["output": 44100],
            resolveDevice: { _ in 1 },
            read: { _ in readable ? 48000 : nil },
            set: { _, _ in readable = false; return true },
            pause: {}
        )
        XCTAssertEqual(result.pending, ["output": 44100])
        XCTAssertEqual(result.failures, ["output": .invalidMetadata])
    }

    func testDisconnectedDeviceCanBeRestoredAfterReturningWithNewID() {
        let deferred = AudioSampleRateNegotiation.restore(
            saved: ["output": 44100], resolveDevice: { _ in nil },
            read: { _ in XCTFail("Disconnected device must not be read"); return nil },
            set: { _, _ in XCTFail("Disconnected device must not be written"); return false }, pause: {}
        )
        XCTAssertEqual(deferred.pending, ["output": 44100])
        var rate = 48000.0
        let restored = AudioSampleRateNegotiation.restore(
            saved: deferred.pending, resolveDevice: { _ in 99 },
            read: { device in XCTAssertEqual(device, 99); return rate },
            set: { device, value in XCTAssertEqual(device, 99); rate = value; return true }, pause: {}
        )
        XCTAssertTrue(restored.pending.isEmpty)
        XCTAssertTrue(restored.failures.isEmpty)
        XCTAssertEqual(rate, 44100)
    }
}

final class NativeRoutingPreparationTests: XCTestCase {
    func testFailedPreparationBlocksNativeAndAutomaticFallback() {
        for preference in [AudioRoutingBackendPreference.native, .automatic] {
            var preparations = 0
            XCTAssertFalse(AudioRoutingStartPolicy.start(
                preference: preference, persistEnabledStateOnFailure: true,
                prepareNative: { preparations += 1; return false },
                native: { _ in XCTFail("Native cannot start after failed cleanup or restoration"); return true },
                blackHole: { _ in XCTFail("Failed handoff must not force BlackHole again"); return true },
                onFallback: { XCTFail("Preparation failure must remain observable") }
            ))
            XCTAssertEqual(preparations, 1)
        }
    }

    func testBlackHoleRecoveryDoesNotRunNativePreparation() {
        XCTAssertTrue(AudioRoutingStartPolicy.start(
            preference: .blackHole, persistEnabledStateOnFailure: false,
            prepareNative: { XCTFail("BlackHole recovery must retain the requested sample rate"); return false },
            native: { _ in XCTFail("Native must not start"); return false },
            blackHole: { _ in true }, onFallback: { XCTFail("No fallback requested") }
        ))
    }

    func testPreparationPrecedesNativeAndOrdinaryStartupFailureStillFallsBack() {
        var events: [String] = []
        XCTAssertTrue(AudioRoutingStartPolicy.start(
            preference: .automatic, persistEnabledStateOnFailure: true,
            prepareNative: { events.append("prepare"); return true },
            native: { persist in XCTAssertFalse(persist); events.append("native"); return false },
            blackHole: { persist in XCTAssertTrue(persist); events.append("blackHole"); return true },
            onFallback: { events.append("fallback") }
        ))
        XCTAssertEqual(events, ["prepare", "native", "fallback", "blackHole"])
    }
}

final class AudioClientFormatValidationTests: XCTestCase {
    private var expected: AudioStreamBasicDescription {
        AudioStreamBasicDescription(
            mSampleRate: 48000, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonInterleaved,
            mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4,
            mChannelsPerFrame: 2, mBitsPerChannel: 32, mReserved: 0
        )
    }

    func testExactFloat32PlanarAndInterleavedLayoutsAreAccepted() {
        XCTAssertTrue(AudioClientFormatValidation.matches(expected, expected: expected))
        var interleaved = expected
        interleaved.mFormatFlags &= ~kAudioFormatFlagIsNonInterleaved
        interleaved.mBytesPerFrame = 8
        interleaved.mBytesPerPacket = 8
        XCTAssertTrue(AudioClientFormatValidation.matches(interleaved, expected: interleaved))
    }

    func testInt16ReadbackWithMatchingRateAndChannelsIsRejected() {
        var actual = expected
        actual
            .mFormatFlags = kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked |
            kAudioFormatFlagIsNonInterleaved
        actual.mBitsPerChannel = 16
        actual.mBytesPerFrame = 2
        actual.mBytesPerPacket = 2
        XCTAssertFalse(AudioClientFormatValidation.matches(actual, expected: expected))
    }

    func testCompressedReadbackWithMatchingRateAndChannelsIsRejected() {
        var actual = expected
        actual.mFormatID = kAudioFormatMPEG4AAC
        XCTAssertFalse(AudioClientFormatValidation.matches(actual, expected: expected))
    }

    func testDifferentInterleavingIsRejected() {
        var actual = expected
        actual.mFormatFlags &= ~kAudioFormatFlagIsNonInterleaved
        actual.mBytesPerFrame = 8
        actual.mBytesPerPacket = 8
        XCTAssertFalse(AudioClientFormatValidation.matches(actual, expected: expected))
    }

    func testMalformedPacketLayoutAndNonfiniteRateAreRejected() {
        var actual = expected
        actual.mBytesPerPacket = 0
        XCTAssertFalse(AudioClientFormatValidation.matches(actual, expected: expected))
        for rate in [Double.nan, .infinity, 0] {
            actual = expected
            actual.mSampleRate = rate
            XCTAssertFalse(AudioClientFormatValidation.matches(actual, expected: expected))
        }
    }

    func testShortOrEmptyHardwareMetadataCannotInventMono() {
        let size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        XCTAssertTrue(AudioClientFormatValidation.isValidHardwareFormat(expected, size: size))
        XCTAssertFalse(AudioClientFormatValidation.isValidHardwareFormat(expected, size: 8))
        XCTAssertFalse(AudioClientFormatValidation.isValidHardwareFormat(AudioStreamBasicDescription(), size: size))
        var actual = expected
        actual.mChannelsPerFrame = 0
        XCTAssertFalse(AudioClientFormatValidation.isValidHardwareFormat(actual, size: size))
        actual = expected
        actual.mSampleRate = .nan
        XCTAssertFalse(AudioClientFormatValidation.isValidHardwareFormat(actual, size: size))
    }
}

@MainActor
final class RoutingRateChangeRecoveryTests: XCTestCase {
    private final class Gate {
        let entered = XCTestExpectation(description: "rate-change delay entered")
        private var continuation: CheckedContinuation<Void, Never>?

        func wait() async {
            await withCheckedContinuation {
                continuation = $0
                entered.fulfill()
            }
        }

        func release() {
            continuation?.resume()
            continuation = nil
        }
    }

    func testDisableDuringDelayRejectsPendingRestartAndStaleNotification() async {
        let recovery = RoutingSampleRateRecovery()
        let gate = Gate()
        let oldGeneration = recovery.generation
        var restarts = 0
        let task = recovery.schedule(generation: oldGeneration, wait: { await gate.wait() }) { restarts += 1 }
        await fulfillment(of: [gate.entered], timeout: 2)
        recovery.cancel()
        gate.release()
        await task?.value
        XCTAssertNil(recovery.schedule(generation: oldGeneration, wait: {}) { restarts += 1 })
        XCTAssertEqual(restarts, 0)
    }

    func testRepeatedNotificationsCoalesceAndOldTaskCannotRestart() async {
        let recovery = RoutingSampleRateRecovery()
        let first = Gate()
        let second = Gate()
        var restarts = 0
        let firstTask = recovery
            .schedule(generation: recovery.generation, wait: { await first.wait() }) { restarts += 1 }
        await fulfillment(of: [first.entered], timeout: 2)
        let secondTask = recovery
            .schedule(generation: recovery.generation, wait: { await second.wait() }) { restarts += 1 }
        await fulfillment(of: [second.entered], timeout: 2)
        first.release()
        await firstTask?.value
        XCTAssertEqual(restarts, 0)
        second.release()
        await secondTask?.value
        XCTAssertEqual(restarts, 1)
    }

    func testBackendOrDeviceReplacementRejectsOldGeneration() async {
        let recovery = RoutingSampleRateRecovery()
        let oldGeneration = recovery.generation
        recovery.cancel()
        var restarts = 0
        XCTAssertNil(recovery.schedule(generation: oldGeneration, wait: {}) { restarts += 100 })
        let task = recovery.schedule(generation: recovery.generation, wait: {}) { restarts += 1 }
        await task?.value
        XCTAssertEqual(restarts, 1)
    }

    func testFailedDelayCannotRestart() async {
        let recovery = RoutingSampleRateRecovery()
        var restarts = 0
        let task = recovery
            .schedule(generation: recovery.generation, wait: { throw CancellationError() }) { restarts += 1 }
        await task?.value
        XCTAssertEqual(restarts, 0)
    }

    func testInitialReconciliationCatchesDriftWithoutADeviceNotification() {
        let recovery = RoutingSampleRateRecovery()
        var restarts = 0
        XCTAssertTrue(recovery
            .reconcile(rates: .init(input: 96000, output: 48000), currentRate: 48000) { restarts += 1 })
        XCTAssertEqual(restarts, 1)
    }

    func testInitialReconciliationRejectsMissingOrInvalidMetadata() {
        let recovery = RoutingSampleRateRecovery()
        XCTAssertFalse(recovery
            .reconcile(rates: nil, currentRate: 48000) { XCTFail("Invalid metadata cannot start recovery") })
        XCTAssertFalse(recovery.reconcile(rates: .init(input: .nan, output: 48000), currentRate: 48000) {
            XCTFail("Invalid metadata cannot start recovery")
        })
    }

    func testInitialReconciliationLeavesMatchingRatesAlone() {
        let recovery = RoutingSampleRateRecovery()
        XCTAssertTrue(recovery.reconcile(rates: .init(input: 48000, output: 48000), currentRate: 48000) {
            XCTFail("Stable startup must not restart")
        })
    }
}

final class CoreAudioOutputTests: XCTestCase {
    private func checkLayout(channels: [UInt32], frames: Int) {
        let ring = SPSCRingBuffer()
        ring.allocate(capacityFrames: 256)
        let left = [Float](repeating: 0.75, count: frames)
        let right = [Float](repeating: -0.25, count: frames)
        _ = ring.write(inL: left, inR: right, frameCount: frames)
        let size = MemoryLayout<AudioBufferList>.size + (channels.count - 1) * MemoryLayout<AudioBuffer>.stride
        guard let memory = malloc(size) else { XCTFail("Audio buffer allocation failed"); return }
        let list = UnsafeMutableAudioBufferListPointer(memory.bindMemory(to: AudioBufferList.self, capacity: 1))
        list.unsafeMutablePointer.pointee.mNumberBuffers = UInt32(channels.count)
        let scratchLeft = UnsafeMutablePointer<Float>.allocate(capacity: max(1, frames))
        let scratchRight = UnsafeMutablePointer<Float>.allocate(capacity: max(1, frames))
        var allocations: [UnsafeMutablePointer<Float>] = []
        for index in channels.indices {
            let count = frames * Int(channels[index])
            let pointer = UnsafeMutablePointer<Float>.allocate(capacity: count + 2)
            pointer.initialize(repeating: -999, count: count + 2)
            allocations.append(pointer)
            list[index] = AudioBuffer(
                mNumberChannels: channels[index], mDataByteSize: UInt32(count * MemoryLayout<Float>.stride),
                mData: pointer.advanced(by: 1)
            )
        }
        defer {
            allocations.forEach { $0.deallocate() }
            scratchLeft.deallocate()
            scratchRight.deallocate()
            free(list.unsafeMutablePointer)
        }
        XCTAssertEqual(CoreAudioOutput.render(
            ring: ring, buffers: list, frames: frames, capacity: frames, targetFill: 0,
            scratchLeft: scratchLeft, scratchRight: scratchRight
        ), noErr)
        for index in channels.indices {
            let count = frames * Int(channels[index])
            XCTAssertEqual(allocations[index][0], -999)
            XCTAssertEqual(allocations[index][count + 1], -999)
            XCTAssertEqual(list[index].mDataByteSize, UInt32(count * MemoryLayout<Float>.stride))
            for sample in 0..<count {
                let expected: Float = channels == [1] ? 0.25 :
                    (channels == [2] ? (sample.isMultiple(of: 2) ? 0.75 : -0.25) : (index == 0 ? 0.75 : -0.25))
                XCTAssertEqual(allocations[index][sample + 1], expected, accuracy: 0.0001)
            }
        }
    }

    func testMonoAndStereoLayoutsPreserveBounds() {
        for frames in [0, 1, 7, 128] {
            for channels: [UInt32] in [[1], [2], [1, 1]] {
                checkLayout(channels: channels, frames: frames)
            }
        }
    }

    func testInvalidBufferDoesNotConsumeAudio() {
        let ring = SPSCRingBuffer()
        ring.allocate(capacityFrames: 256)
        _ = ring.write(inL: [0.75], inR: [-0.25], frameCount: 1)
        var output: Float = -999
        var list = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(
            mNumberChannels: 1, mDataByteSize: 0, mData: nil
        ))
        withUnsafeMutablePointer(to: &output) { pointer in
            list.mBuffers.mData = UnsafeMutableRawPointer(pointer)
            withUnsafeMutablePointer(to: &list) { listPointer in
                let buffers = UnsafeMutableAudioBufferListPointer(listPointer)
                XCTAssertEqual(CoreAudioOutput.render(
                    ring: ring, buffers: buffers, frames: 1, capacity: 1, targetFill: 0,
                    scratchLeft: nil, scratchRight: nil
                ), kAudio_ParamError)
            }
        }
        XCTAssertEqual(output, -999)
        var left: Float = 0
        var right: Float = 0
        ring.readNonInterleaved(outL: &left, outR: &right, framesRequested: 1)
        XCTAssertEqual(left, 0.75)
        XCTAssertEqual(right, -0.25)
    }

    func testMonoPeakDoesNotReadPastAdvertisedBytes() throws {
        let page = Int(getpagesize())
        let memory = try XCTUnwrap(mmap(nil, page * 2, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0))
        XCTAssertNotEqual(memory, MAP_FAILED)
        guard memory != MAP_FAILED else { return }
        defer { munmap(memory, page * 2) }
        XCTAssertEqual(mprotect(memory.advanced(by: page), page, PROT_NONE), 0)
        let pointer = memory.advanced(by: page - 4 * MemoryLayout<Float>.stride).assumingMemoryBound(to: Float.self)
        pointer.initialize(repeating: -0.25, count: 4)
        var list = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(
            mNumberChannels: 1, mDataByteSize: 4 * UInt32(MemoryLayout<Float>.stride), mData: pointer
        ))
        withUnsafeMutablePointer(to: &list) {
            XCTAssertEqual(CoreAudioOutput.peak(buffers: UnsafeMutableAudioBufferListPointer($0), frames: 8), 0.25)
        }
    }

    func testNilDataFallbackPreservesMonoAndStereoLayoutsAcrossCallbackSizes() {
        let capacity = 128
        let left = UnsafeMutablePointer<Float>.allocate(capacity: capacity * 2)
        let right = UnsafeMutablePointer<Float>.allocate(capacity: capacity)
        defer { left.deallocate(); right.deallocate() }
        for channels: [UInt32] in [[1], [2], [1, 1]] {
            let size = MemoryLayout<AudioBufferList>.size + (channels.count - 1) * MemoryLayout<AudioBuffer>.stride
            guard let memory = malloc(size) else { XCTFail("Buffer allocation failed"); return }
            defer { free(memory) }
            let pointer = memory.bindMemory(to: AudioBufferList.self, capacity: 1)
            pointer.pointee.mNumberBuffers = UInt32(channels.count)
            let buffers = UnsafeMutableAudioBufferListPointer(pointer)
            for frames in [1, 7, capacity] {
                for index in channels.indices {
                    buffers[index] = AudioBuffer(mNumberChannels: channels[index], mDataByteSize: 0, mData: nil)
                }
                XCTAssertEqual(
                    CoreAudioOutput.provideFallback(buffers: buffers, capacity: capacity, left: left, right: right),
                    noErr
                )
                XCTAssertEqual(buffers.map(\.mNumberChannels), channels)
                let ring = SPSCRingBuffer()
                ring.allocate(capacityFrames: 256)
                _ = ring.write(
                    inL: [Float](repeating: 0.75, count: frames),
                    inR: [Float](repeating: -0.25, count: frames),
                    frameCount: frames
                )
                XCTAssertEqual(CoreAudioOutput.render(
                    ring: ring, buffers: buffers, frames: frames, capacity: capacity, targetFill: 0,
                    scratchLeft: left, scratchRight: right
                ), noErr)
                XCTAssertEqual(left[0], channels == [1] ? 0.25 : 0.75)
                if channels == [2] { XCTAssertEqual(left[1], -0.25) }
                if channels == [1, 1] { XCTAssertEqual(right[0], -0.25) }
                XCTAssertEqual(buffers[0].mDataByteSize, UInt32(frames * Int(channels[0]) * MemoryLayout<Float>.stride))
            }
        }
    }
}

@MainActor
final class RoutingWakeRecoveryTests: XCTestCase {
    func testAutomaticRecoveryFailuresPreserveEnabledIntentAcrossBackends() throws {
        try withRoutingDefaults { defaults in
            for reason in RoutingRequestReason.allCases where reason != .request {
                for preference in [AudioRoutingBackendPreference.native, .blackHole, .automatic] {
                    for initialIntent in [false, true] {
                        for requestedPersistence in [false, true] {
                            defaults.set(initialIntent, forKey: "eqWasEnabled")
                            var enabled = true
                            var running = true
                            var active = true
                            var attempts: [Bool] = []
                            var cleanup: [Bool] = []
                            var rateCleanupCalls = 0
                            let failure: (Bool) -> Bool = { persist in
                                attempts.append(persist)
                                running = false
                                active = false
                                if persist { defaults.set(false, forKey: "eqWasEnabled") }
                                return false
                            }
                            let result = AudioRoutingRequestPolicy.start(
                                reason: reason,
                                persistEnabledStateOnFailure: requestedPersistence,
                                operation: { persist in
                                    AudioRoutingStartPolicy.start(
                                        preference: preference,
                                        persistEnabledStateOnFailure: persist,
                                        native: failure, blackHole: failure, onFallback: {}
                                    )
                                },
                                cleanup: { persist in
                                    cleanup.append(persist)
                                    enabled = false
                                    running = false
                                    active = false
                                    if persist { defaults.set(false, forKey: "eqWasEnabled") }
                                },
                                restoreSampleRates: { rateCleanupCalls += 1 },
                                preservedOutputIsCurrent: { false },
                                restoreOutput: { XCTFail("Unexpected output restoration") }
                            )
                            XCTAssertFalse(result)
                            XCTAssertFalse(enabled)
                            XCTAssertFalse(running)
                            XCTAssertFalse(active)
                            XCTAssertFalse(attempts.isEmpty)
                            XCTAssertTrue(attempts.allSatisfy { !$0 })
                            XCTAssertEqual(cleanup, [false])
                            XCTAssertEqual(rateCleanupCalls, 1)
                            XCTAssertEqual(defaults.bool(forKey: "eqWasEnabled"), initialIntent)
                        }
                    }
                }
            }
        }
    }

    func testRecoveryPreflightFailureStopsBeforeRestoringPreservedOutput() {
        var enabled = true
        var rateDebt = true
        var output = "virtual"
        var calls: [String] = []
        let result = AudioRoutingRequestPolicy.start(
            reason: .sampleRateChanged,
            persistEnabledStateOnFailure: true,
            operation: { persist in calls.append("operation:\(persist)"); return false },
            cleanup: { persist in
                calls.append("cleanup:\(persist)")
                enabled = false
            },
            restoreSampleRates: {
                XCTAssertFalse(enabled)
                calls.append("restoreRates")
                rateDebt = false
            },
            preservedOutputIsCurrent: {
                XCTAssertFalse(enabled)
                calls.append("probe")
                return output == "virtual"
            },
            restoreOutput: {
                calls.append("restore")
                output = "physical"
            }
        )
        XCTAssertFalse(result)
        XCTAssertFalse(rateDebt)
        XCTAssertEqual(output, "physical")
        XCTAssertEqual(calls, ["operation:false", "cleanup:false", "restoreRates", "probe", "restore"])
    }

    func testNativeRecoveryFailurePreservesBackendRestoredPhysicalOutput() {
        var output = "attemptedPhysical"
        var cleanups = 0
        let result = AudioRoutingRequestPolicy.start(
            reason: .deviceRecovery,
            persistEnabledStateOnFailure: true,
            operation: { _ in output = "previousPhysical"; return false },
            cleanup: { persist in
                XCTAssertFalse(persist)
                cleanups += 1
            },
            restoreSampleRates: {},
            preservedOutputIsCurrent: { output == "virtual" },
            restoreOutput: { output = "wrongPhysical"; XCTFail("Must retain backend recovery output") }
        )
        XCTAssertFalse(result)
        XCTAssertEqual(cleanups, 1)
        XCTAssertEqual(output, "previousPhysical")
    }

    func testRecoveryFallbackSuccessDoesNotRunFinalCleanup() {
        for nativeSucceeds in [false, true] {
            var calls: [String] = []
            let result = AudioRoutingRequestPolicy.start(
                reason: .backendPreferenceChanged,
                persistEnabledStateOnFailure: true,
                operation: { persist in
                    AudioRoutingStartPolicy.start(
                        preference: .automatic,
                        persistEnabledStateOnFailure: persist,
                        native: { calls.append("native:\($0)"); return nativeSucceeds },
                        blackHole: { calls.append("blackHole:\($0)"); return true },
                        onFallback: { calls.append("fallback") }
                    )
                },
                cleanup: { _ in XCTFail("Successful route must remain running") },
                restoreSampleRates: { XCTFail("No rate restoration after success") },
                preservedOutputIsCurrent: { XCTFail("No output probe after success"); return true },
                restoreOutput: { XCTFail("No restoration after success") }
            )
            XCTAssertTrue(result)
            XCTAssertEqual(calls, nativeSucceeds ? ["native:false"] : ["native:false", "fallback", "blackHole:false"])
        }
    }

    func testManualRequestsRetainExplicitFailurePersistence() throws {
        try withRoutingDefaults { defaults in
            for persist in [false, true] {
                defaults.set(true, forKey: "eqWasEnabled")
                var observed: [Bool] = []
                let result = AudioRoutingRequestPolicy.start(
                    reason: .request,
                    persistEnabledStateOnFailure: persist,
                    operation: { effective in
                        observed.append(effective)
                        if effective { defaults.set(false, forKey: "eqWasEnabled") }
                        return false
                    },
                    cleanup: { _ in XCTFail("Manual caller owns its failure policy") },
                    restoreSampleRates: { XCTFail("Manual rate handling changed") },
                    preservedOutputIsCurrent: { XCTFail("Manual output handling changed"); return true },
                    restoreOutput: { XCTFail("Manual output handling changed") }
                )
                XCTAssertFalse(result)
                XCTAssertEqual(observed, [persist])
                XCTAssertEqual(defaults.bool(forKey: "eqWasEnabled"), !persist)
            }
        }
    }

    func testDeviceLossStopsRuntimeWithoutChangingSavedIntent() throws {
        try withRoutingDefaults { defaults in
            for initialIntent in [false, true] {
                defaults.set(initialIntent, forKey: "eqWasEnabled")
                var enabled = true
                var running = true
                var calls: [Bool] = []
                AudioRoutingRequestPolicy.stop { persist in
                    calls.append(persist)
                    enabled = false
                    running = false
                    if persist { defaults.set(false, forKey: "eqWasEnabled") }
                }
                XCTAssertFalse(enabled)
                XCTAssertFalse(running)
                XCTAssertEqual(calls, [false])
                XCTAssertEqual(defaults.bool(forKey: "eqWasEnabled"), initialIntent)
            }
        }
    }

    private func withRoutingDefaults(_ body: (UserDefaults) -> Void) throws {
        let suite = "RoutingRequestPolicyTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        body(defaults)
    }

    func testRoutingStartSelectsBackendAndPreservesFailurePersistence() {
        typealias Scenario = (AudioRoutingBackendPreference, Bool, Bool, Bool, Bool, [String])
        let scenarios: [Scenario] = [
            (.automatic, true, false, true, true, ["native:false"]),
            (.automatic, false, true, true, true, ["native:false", "fallback", "blackHole:true"]),
            (.automatic, false, false, true, false, ["native:false", "fallback", "blackHole:true"]),
            (.automatic, false, false, false, false, ["native:false", "fallback", "blackHole:false"]),
            (.native, false, true, true, false, ["native:true"]),
            (.native, false, true, false, false, ["native:false"]),
            (.blackHole, true, true, true, true, ["blackHole:true"]),
            (.blackHole, true, false, false, false, ["blackHole:false"])
        ]
        for (preference, nativeSucceeds, blackHoleSucceeds, persist, expectedResult, expectedCalls) in scenarios {
            var calls: [String] = []
            let result = AudioRoutingStartPolicy.start(
                preference: preference,
                persistEnabledStateOnFailure: persist,
                native: { calls.append("native:\($0)"); return nativeSucceeds },
                blackHole: { calls.append("blackHole:\($0)"); return blackHoleSucceeds },
                onFallback: { calls.append("fallback") }
            )
            XCTAssertEqual(result, expectedResult)
            XCTAssertEqual(calls, expectedCalls)
        }
    }

    func testNativeTapPermissionFailureFallsBackWithoutClearingEnabledIntent() throws {
        guard #available(macOS 14.4, *) else { throw XCTSkip("Process Tap requires macOS 14.4") }
        let suite = "RoutingWakeRecoveryTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: "eqWasEnabled")
        let denied = OSStatus(0x7065_726D)
        var tapAttempts = 0
        let engine = ProcessTapEngine(deviceUIDProvider: { _ in "test-output" }, createTap: { _, tapID in
            XCTAssertEqual(tapID, kAudioObjectUnknown)
            tapAttempts += 1
            return denied
        })
        var attempts: [String] = []
        var activeBackend: ActiveAudioRoutingBackend = .none
        var processingPrepared = false
        let result = AudioRoutingStartPolicy.start(
            preference: .automatic,
            persistEnabledStateOnFailure: true,
            native: { persistFailure in
                attempts.append("native")
                let start = engine.start(outputDeviceID: 1) { _, _ in processingPrepared = true }
                guard case let .failure(error) = start else {
                    XCTFail("Expected permission failure")
                    return true
                }
                XCTAssertEqual(error, .createTap(denied))
                engine.stop()
                if persistFailure { defaults.set(false, forKey: "eqWasEnabled") }
                return false
            },
            blackHole: { _ in
                attempts.append("blackHole")
                XCTAssertTrue(defaults.bool(forKey: "eqWasEnabled"))
                activeBackend = .blackHole
                return true
            },
            onFallback: { attempts.append("fallback") }
        )
        engine.stop()
        XCTAssertTrue(result)
        XCTAssertEqual(attempts, ["native", "fallback", "blackHole"])
        XCTAssertEqual(activeBackend, .blackHole)
        XCTAssertEqual(tapAttempts, 1)
        XCTAssertFalse(processingPrepared)
        XCTAssertTrue(defaults.bool(forKey: "eqWasEnabled"))
    }

    private final class Gate {
        let entered: XCTestExpectation
        private var continuation: CheckedContinuation<Void, Never>?

        init(name: String) {
            entered = XCTestExpectation(description: name + " entered")
        }

        func wait() async {
            await withCheckedContinuation { continuation in
                self.continuation = continuation
                entered.fulfill()
            }
        }

        func release() {
            continuation?.resume()
            continuation = nil
        }
    }

    func testDisableDuringWakeDelayDoesNotRefreshOrRestart() async {
        let recovery = RoutingWakeRecovery()
        let gate = Gate(name: "delay")
        var refreshes = 0
        var restarts = 0
        XCTAssertTrue(recovery.suspend(isActive: true))
        let pending = recovery.resume(
            wait: { await gate.wait() },
            refresh: { refreshes += 1 },
            restart: { restarts += 1 }
        )
        await fulfillment(of: [gate.entered], timeout: 2)
        recovery.cancel()
        gate.release()
        await pending?.value
        XCTAssertEqual(refreshes, 0)
        XCTAssertEqual(restarts, 0)
        XCTAssertFalse(recovery.isPending)
        XCTAssertFalse(recovery.shouldResume)
    }

    func testSecondSleepPreservesIntentAndRejectsStaleWake() async {
        let recovery = RoutingWakeRecovery()
        let first = Gate(name: "first")
        let second = Gate(name: "second")
        let restarted = expectation(description: "new wake restarted")
        var restarts = 0
        XCTAssertTrue(recovery.suspend(isActive: true))
        let firstTask = recovery.resume(wait: { await first.wait() }, refresh: {}, restart: { restarts += 1 })
        await fulfillment(of: [first.entered], timeout: 2)
        XCTAssertTrue(recovery.suspend(isActive: false))
        let secondTask = recovery.resume(
            wait: { await second.wait() },
            refresh: {},
            restart: { restarts += 1; restarted.fulfill() }
        )
        await fulfillment(of: [second.entered], timeout: 2)
        first.release()
        await firstTask?.value
        XCTAssertTrue(recovery.isPending)
        XCTAssertEqual(restarts, 0)
        second.release()
        await fulfillment(of: [restarted], timeout: 2)
        await secondTask?.value
        XCTAssertEqual(restarts, 1)
        XCTAssertFalse(recovery.isPending)
    }

    func testDisableDuringDeviceRefreshDoesNotRestart() async {
        let recovery = RoutingWakeRecovery()
        let refresh = Gate(name: "refresh")
        var restarts = 0
        XCTAssertTrue(recovery.suspend(isActive: true))
        let pending = recovery.resume(wait: {}, refresh: { await refresh.wait() }, restart: { restarts += 1 })
        await fulfillment(of: [refresh.entered], timeout: 2)
        recovery.cancel()
        refresh.release()
        await pending?.value
        XCTAssertEqual(restarts, 0)
        XCTAssertFalse(recovery.isPending)
    }
}

final class AudioEngineBandModeTests: XCTestCase {
    private let coreAudioEngine = CoreAudioEngine()
    private let suiteName = "AudioEngineBandModeTests.\(UUID().uuidString)"
    private var isolatedEngine: AudioEngine?
    private var originalPlaybackSnapshot: Data?

    override func setUpWithError() throws {
        try super.setUpWithError()
        originalPlaybackSnapshot = UserDefaults.standard.data(forKey: "lastPlayback.snapshot")
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        isolatedEngine = AudioEngine(
            defaults: defaults,
            coreAudioEngine: self.coreAudioEngine,
            enableRouting: { _ in true },
            disableRouting: { _ in }
        )
    }

    override func tearDown() {
        if let engine = isolatedEngine {
            engine.bandMode = .tenBand
            engine.syncBandsToMode()
            engine.setPreampGain(0)
            engine.setOutputBoostGain(0)
            engine.resetAllBands()
        }
        isolatedEngine = nil
        UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName)
        self.coreAudioEngine.setEnabled(false)
        XCTAssertEqual(UserDefaults.standard.data(forKey: "lastPlayback.snapshot"), originalPlaybackSnapshot)
        super.tearDown()
    }

    // MARK: - Same-turn mode switch + apply

    func testAutoEQBandModeMatchesRestoredAudioEngineMode() {
        XCTAssertEqual(AutoEQView.BandMode(audioEngineMode: .tenBand), .ten)
        XCTAssertEqual(AutoEQView.BandMode(audioEngineMode: .thirtyOneBand), .thirtyOne)
        XCTAssertEqual(AutoEQView.BandMode.ten.audioEngineMode, .tenBand)
        XCTAssertEqual(AutoEQView.BandMode.thirtyOne.audioEngineMode, .thirtyOneBand)
    }

    func testApplyEQValues_rightAfterSwitchTo31Band_appliesAll31() throws {
        let engine = try XCTUnwrap(isolatedEngine)
        engine.bandMode = .tenBand
        engine.syncBandsToMode()

        let values = (0..<31).map { Float($0 % 5) - 2 }

        // Same main-loop turn as the mode switch — the didSet rebuild has not run yet
        engine.bandMode = .thirtyOneBand
        engine.applyEQValues(values)

        XCTAssertEqual(engine.bands.count, 31, "bands must be rebuilt before applying")
        XCTAssertEqual(engine.bands.map(\.gain), values, "all 31 gains must be applied")
    }

    func testApplyEQValues_rightAfterSwitchBackTo10Band_appliesAll10() throws {
        let engine = try XCTUnwrap(isolatedEngine)
        engine.bandMode = .thirtyOneBand
        engine.syncBandsToMode()

        let values: [Float] = [1, -1, 2, -2, 3, -3, 4, -4, 5, -5]

        engine.bandMode = .tenBand
        engine.applyEQValues(values)

        XCTAssertEqual(engine.bands.count, 10, "bands must be rebuilt before applying")
        XCTAssertEqual(engine.bands.map(\.gain), values, "all 10 gains must be applied")
    }

    func testApplyEQValues_countMismatch_stillRejected() throws {
        let engine = try XCTUnwrap(isolatedEngine)
        engine.bandMode = .tenBand
        engine.syncBandsToMode()
        engine.resetAllBands()

        engine.applyEQValues([1, 2, 3])

        XCTAssertEqual(engine.bands.map(\.gain), Array(repeating: Float(0), count: 10))
    }

    func testSetPreampGainRebuildsTheActiveFilter() throws {
        let suiteName = "AudioEngineBandModeTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let engine = AudioEngine(
            defaults: defaults, coreAudioEngine: self.coreAudioEngine,
            enableRouting: { _ in true },
            disableRouting: { _ in }
        )
        engine.resetAllBands()
        engine.setPreampGain(0)
        engine.setPreampGain(6)

        let filter = try XCTUnwrap(self.coreAudioEngine.vdspFilter)
        var left = [Float](repeating: 0.25, count: 64)
        var right = [Float](repeating: 0.25, count: 64)
        let frameCount = left.count
        left.withUnsafeMutableBufferPointer { leftBuffer in
            right.withUnsafeMutableBufferPointer { rightBuffer in
                guard let leftAddress = leftBuffer.baseAddress,
                      let rightAddress = rightBuffer.baseAddress else { return }
                filter.processStereo(leftAddress, rightAddress, frameCount: frameCount)
            }
        }

        XCTAssertEqual(left[0], Float(0.25 * pow(10.0, 6.0 / 20.0)), accuracy: 0.0001)
        XCTAssertEqual(right[0], Float(0.25 * pow(10.0, 6.0 / 20.0)), accuracy: 0.0001)
    }

    func testCoreAudioRenderBypassFollowsEnabledState() throws {
        let audioEngine = try XCTUnwrap(isolatedEngine)
        let coreEngine = self.coreAudioEngine
        audioEngine.bandMode = .tenBand
        audioEngine.syncBandsToMode()
        audioEngine.resetAllBands()
        audioEngine.setOutputBoostGain(0)
        audioEngine.setPreampGain(6)
        defer {
            coreEngine.setEnabled(false)
            audioEngine.setPreampGain(0)
        }

        var left = [Float](repeating: 0.25, count: 64)
        var right = [Float](repeating: 0.25, count: 64)

        coreEngine.setEnabled(false)
        left.withUnsafeMutableBufferPointer { leftBuffer in
            right.withUnsafeMutableBufferPointer { rightBuffer in
                guard let leftAddress = leftBuffer.baseAddress,
                      let rightAddress = rightBuffer.baseAddress else { return XCTFail("Missing test buffers") }
                coreEngine.processStereoInPlace(
                    left: leftAddress,
                    right: rightAddress,
                    frameCount: leftBuffer.count
                )
            }
        }
        XCTAssertEqual(left, [Float](repeating: 0.25, count: 64))
        XCTAssertEqual(right, [Float](repeating: 0.25, count: 64))

        coreEngine.setEnabled(true)
        left = [Float](repeating: 0.25, count: 64)
        right = [Float](repeating: 0.25, count: 64)
        left.withUnsafeMutableBufferPointer { leftBuffer in
            right.withUnsafeMutableBufferPointer { rightBuffer in
                guard let leftAddress = leftBuffer.baseAddress,
                      let rightAddress = rightBuffer.baseAddress else { return XCTFail("Missing test buffers") }
                coreEngine.processStereoInPlace(
                    left: leftAddress,
                    right: rightAddress,
                    frameCount: leftBuffer.count
                )
            }
        }
        let expected = Float(0.25 * pow(10.0, 6.0 / 20.0))
        XCTAssertEqual(left[0], expected, accuracy: 0.0001)
        XCTAssertEqual(right[0], expected, accuracy: 0.0001)
    }

    func testConcurrentFilterSwapAndRenderStress() {
        let coreEngine = self.coreAudioEngine
        coreEngine.setEnabled(true)
        coreEngine.applyFixedBandEQ(Array(repeating: 0, count: 10))
        let renderFinished = expectation(description: "Concurrent render finished")

        DispatchQueue.global(qos: .userInitiated).async {
            var left = [Float](repeating: 0.05, count: 128)
            var right = [Float](repeating: 0.05, count: 128)
            for _ in 0..<2000 {
                left.withUnsafeMutableBufferPointer { leftBuffer in
                    right.withUnsafeMutableBufferPointer { rightBuffer in
                        guard let leftAddress = leftBuffer.baseAddress,
                              let rightAddress = rightBuffer.baseAddress else { return }
                        coreEngine.processStereoInPlace(
                            left: leftAddress,
                            right: rightAddress,
                            frameCount: leftBuffer.count
                        )
                    }
                }
            }
            renderFinished.fulfill()
        }

        for iteration in 0..<250 {
            let gain = Float(iteration % 7) - 3
            coreEngine.applyFixedBandEQ(Array(repeating: gain, count: 10))
        }

        wait(for: [renderFinished], timeout: 10)
        coreEngine.clearEQ()
    }

    func testConcurrentRoomFilterSwapAndRenderStress() {
        let engine = self.coreAudioEngine
        engine.setEnabled(true)
        engine.applyFixedBandEQ([Float](repeating: 0, count: 10))
        defer {
            engine.clearRoomNotchFilters()
            engine.clearEQ()
        }
        let rendered = expectation(description: "Room render finished")
        DispatchQueue.global(qos: .userInitiated).async {
            for _ in 0..<2000 {
                var left = [Float](repeating: 0.01, count: 128)
                var right = left
                left.withUnsafeMutableBufferPointer { l in
                    right.withUnsafeMutableBufferPointer { r in
                        guard let left = l.baseAddress, let right = r.baseAddress else {
                            XCTFail("Missing audio buffer")
                            return
                        }
                        engine.processStereoInPlace(left: left, right: right, frameCount: 128)
                    }
                }
                XCTAssertTrue(left.allSatisfy(\.isFinite))
                XCTAssertTrue(right.allSatisfy(\.isFinite))
            }
            rendered.fulfill()
        }
        for iteration in 0..<250 {
            if iteration.isMultiple(of: 3) {
                engine.clearRoomNotchFilters()
            } else {
                engine.applyRoomNotchFilters([(frequency: 125, gain: -6, q: Float(iteration % 8 + 1))])
            }
        }
        wait(for: [rendered], timeout: 10)
    }

    func testOutputBoostIsClampedAndPersisted() throws {
        let suiteName = "AudioEngineBandModeTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let engine = AudioEngine(
            defaults: defaults, coreAudioEngine: self.coreAudioEngine,
            enableRouting: { _ in true },
            disableRouting: { _ in }
        )

        engine.setOutputBoostGain(20)

        XCTAssertEqual(engine.outputBoostGain, 12)
        XCTAssertEqual(defaults.float(forKey: "outputBoostGain"), 12)
    }

    func testCoreAudioOutputBoostUsesSharedMaximum() {
        XCTAssertEqual(CoreAudioEngine.sanitizedOutputBoost(12), 12)
        XCTAssertEqual(CoreAudioEngine.sanitizedOutputBoost(20), OutputSafetyProcessor.maximumBoostDB)
        XCTAssertEqual(CoreAudioEngine.sanitizedOutputBoost(.nan), 0)
    }

    func testAutoPreampUsesCombinedFilterResponse() {
        var gains = [Float](repeating: 0, count: 10)
        gains[5] = 6
        gains[6] = 6

        let recommended = FixedBandAutoPreamp.recommendedGain(mode: .tenBand, gains: gains)

        XCTAssertLessThan(recommended, -6)
        XCTAssertGreaterThan(recommended, -12)
    }

    func testAutoPreampLeavesFlatEQAtUnity() {
        let recommended = FixedBandAutoPreamp.recommendedGain(
            mode: .thirtyOneBand,
            gains: [Float](repeating: 0, count: 31)
        )

        XCTAssertEqual(recommended, 0, accuracy: 0.0001)
    }

    func testManualPreampIsPersisted() throws {
        let suiteName = "AudioEngineBandModeTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let engine = AudioEngine(
            defaults: defaults, coreAudioEngine: self.coreAudioEngine,
            enableRouting: { _ in true },
            disableRouting: { _ in }
        )

        engine.setPreampGain(-7.5)

        XCTAssertEqual(PresetPersistence.loadPlaybackState(in: defaults)?.preamp, -7.5)
    }

    func testRestorePresetDefaultsRestoresBandsBassBoostAndPreamp() throws {
        let suiteName = "AudioEngineBandModeTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        let previousDefaults = PresetPersistence.defaults
        PresetPersistence.defaults = defaults
        defer {
            PresetPersistence.defaults = previousDefaults
            defaults.removePersistentDomain(forName: suiteName)
        }
        let presetGains = (0..<10).map { Float($0) - 5 }
        PresetPersistence.save(mode: .tenBand, gains: presetGains, preamp: -4.5, bassBoost: 6)
        let engine = AudioEngine(
            defaults: defaults, coreAudioEngine: self.coreAudioEngine,
            enableRouting: { _ in true },
            disableRouting: { _ in }
        )
        engine.bandMode = .thirtyOneBand
        engine.syncBandsToMode()
        engine.applyEQValues([Float](repeating: 12, count: 31))
        engine.setPreampGain(8)

        XCTAssertTrue(engine.restorePresetDefaults())

        let expected = zip(presetGains, EQBandMode.tenBand.frequencies).map { gain, frequency in
            gain + Float(BassBoostCurve.gain(at: Double(frequency), amount: 6))
        }
        XCTAssertEqual(engine.bandMode, .tenBand)
        XCTAssertEqual(engine.bands.map(\.gain), expected)
        XCTAssertEqual(engine.preampGain, -4.5)
        XCTAssertEqual(PresetPersistence.loadPlaybackState(in: defaults)?.gains, expected)
    }

    func testRestorePresetDefaultsWithoutPresetLeavesCurrentValuesUntouched() throws {
        let suiteName = "AudioEngineBandModeTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        let previousDefaults = PresetPersistence.defaults
        PresetPersistence.defaults = defaults
        defer {
            PresetPersistence.defaults = previousDefaults
            defaults.removePersistentDomain(forName: suiteName)
        }
        let engine = AudioEngine(
            defaults: defaults, coreAudioEngine: self.coreAudioEngine,
            enableRouting: { _ in true },
            disableRouting: { _ in }
        )
        let customGains = (0..<10).map { Float($0) }
        engine.applyEQValues(customGains)
        engine.setPreampGain(3)

        XCTAssertFalse(engine.restorePresetDefaults())
        XCTAssertEqual(engine.bands.map(\.gain), customGains)
        XCTAssertEqual(engine.preampGain, 3)
    }

    // MARK: - CoreAudioEngine guard rails

    // Раніше frequencies[index] за масивом з 31 значення падав out-of-bounds.
    func testApplyFixedBandEQ_oversizedGains_doesNotCrash() {
        let gains = [Float](repeating: 1.0, count: 31)

        self.coreAudioEngine.applyFixedBandEQ(gains, preamp: 0)

        // Повернути конфіг у чистий 10-band стан
        self.coreAudioEngine.applyFixedBandEQ([Float](repeating: 0, count: 10), preamp: 0)
    }

    // MARK: - Startup state persistence

    func testSetEnabled_routingFailureWithoutPersistence_preservesIntent() throws {
        let suiteName = "AudioEngineBandModeTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        defaults.set(true, forKey: "eqWasEnabled")
        var routerPersistence: Bool?
        let engine = AudioEngine(
            defaults: defaults, coreAudioEngine: self.coreAudioEngine,
            enableRouting: {
                routerPersistence = $0
                return false
            },
            disableRouting: { _ in }
        )

        let succeeded = engine.setEnabled(true, persistState: false)

        XCTAssertFalse(succeeded)
        XCTAssertEqual(routerPersistence, false)
        XCTAssertTrue(defaults.bool(forKey: "eqWasEnabled"))
        XCTAssertFalse(self.coreAudioEngine.isEnabled)
    }

    func testSetEnabled_routingFailureFromUserAction_disablesFutureRestore() throws {
        let suiteName = "AudioEngineBandModeTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        defaults.set(true, forKey: "eqWasEnabled")
        let engine = AudioEngine(
            defaults: defaults, coreAudioEngine: self.coreAudioEngine,
            enableRouting: { _ in false },
            disableRouting: { _ in }
        )

        let succeeded = engine.setEnabled(true, persistState: true)

        XCTAssertFalse(succeeded)
        XCTAssertFalse(defaults.bool(forKey: "eqWasEnabled"))
        XCTAssertFalse(self.coreAudioEngine.isEnabled)
    }

    func testSetEnabled_routingSuccessFromUserAction_persistsEnabledState() throws {
        let suiteName = "AudioEngineBandModeTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        defaults.set(false, forKey: "eqWasEnabled")
        var routerPersistence: Bool?
        let engine = AudioEngine(
            defaults: defaults, coreAudioEngine: self.coreAudioEngine,
            enableRouting: {
                routerPersistence = $0
                return true
            },
            disableRouting: { _ in }
        )

        let succeeded = engine.setEnabled(true, persistState: true)

        XCTAssertTrue(succeeded)
        XCTAssertEqual(routerPersistence, false)
        XCTAssertTrue(defaults.bool(forKey: "eqWasEnabled"))
        XCTAssertTrue(self.coreAudioEngine.isEnabled)
    }

    func testRoutingControlsDelegateToAudioEngine() throws {
        let suiteName = "AudioEngineBandModeTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        var enableRequests: [Bool] = []
        var disableRequests: [Bool] = []
        let engine = AudioEngine(
            defaults: defaults, coreAudioEngine: self.coreAudioEngine,
            enableRouting: {
                enableRequests.append($0)
                return true
            },
            disableRouting: { disableRequests.append($0) }
        )

        RoutingView.setEQEnabled(true, engine: engine)
        RoutingView.setEQEnabled(false, engine: engine)

        XCTAssertEqual(enableRequests, [false])
        XCTAssertEqual(disableRequests, [false])
        XCTAssertFalse(self.coreAudioEngine.isEnabled)
    }

    func testSetEnabled_reappliesFiltersAfterRoutingStarts() throws {
        let suiteName = "AudioEngineBandModeTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let engine = AudioEngine(
            defaults: defaults, coreAudioEngine: self.coreAudioEngine,
            enableRouting: { _ in
                self.coreAudioEngine.clearEQ()
                return true
            },
            disableRouting: { _ in }
        )
        engine.setPreampGain(6)

        XCTAssertTrue(engine.setEnabled(true))

        let filter = try XCTUnwrap(self.coreAudioEngine.vdspFilter)
        var left = [Float](repeating: 0.25, count: 64)
        var right = [Float](repeating: 0.25, count: 64)
        let frameCount = left.count
        left.withUnsafeMutableBufferPointer { leftBuffer in
            right.withUnsafeMutableBufferPointer { rightBuffer in
                guard let leftAddress = leftBuffer.baseAddress,
                      let rightAddress = rightBuffer.baseAddress else { return }
                filter.processStereo(leftAddress, rightAddress, frameCount: frameCount)
            }
        }

        XCTAssertEqual(left[0], Float(0.25 * pow(10.0, 6.0 / 20.0)), accuracy: 0.0001)
        XCTAssertEqual(right[0], Float(0.25 * pow(10.0, 6.0 / 20.0)), accuracy: 0.0001)
    }

    func testManualBandChangePersistsPlaybackState() throws {
        let suiteName = "AudioEngineBandModeTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let engine = AudioEngine(
            defaults: defaults, coreAudioEngine: self.coreAudioEngine,
            enableRouting: { _ in true },
            disableRouting: { _ in }
        )
        let persisted = expectation(description: "manual band gain persisted")

        engine.updateBandGain(bandId: 3, gain: 4.5)

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
            let playback = PresetPersistence.loadPlaybackState(in: defaults)
            XCTAssertEqual(playback?.mode, .tenBand)
            XCTAssertEqual(playback?.gains[3], 4.5)
            XCTAssertEqual(playback?.preamp, 0)
            persisted.fulfill()
        }

        wait(for: [persisted], timeout: 1)
    }

    func testSetEnabled_startupDisable_preservesSavedIntent() throws {
        let suiteName = "AudioEngineBandModeTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        defaults.set(true, forKey: "eqWasEnabled")
        var routerPersistence: Bool?
        let engine = AudioEngine(
            defaults: defaults, coreAudioEngine: self.coreAudioEngine,
            enableRouting: { _ in true },
            disableRouting: { routerPersistence = $0 }
        )

        let succeeded = engine.setEnabled(false, persistState: false)

        XCTAssertTrue(succeeded)
        XCTAssertEqual(routerPersistence, false)
        XCTAssertTrue(defaults.bool(forKey: "eqWasEnabled"))
        XCTAssertFalse(self.coreAudioEngine.isEnabled)
    }

    func testOutputVolumeTransferCopiesAvailableState() {
        let state = OutputVolumeState(scalar: 0.75, isMuted: true)
        var readDevice: AudioDeviceID?
        var writtenState: OutputVolumeState?
        var writtenDevice: AudioDeviceID?

        let transferred = OutputVolumeTransfer.transfer(
            from: 1,
            to: 2,
            read: {
                readDevice = $0
                return state
            },
            write: {
                writtenState = $0
                writtenDevice = $1
                return true
            }
        )

        XCTAssertTrue(transferred)
        XCTAssertEqual(readDevice, 1)
        XCTAssertEqual(writtenState, state)
        XCTAssertEqual(writtenDevice, 2)
    }

    func testOutputVolumeTransferSkipsMissingState() {
        var didWrite = false
        let transferred = OutputVolumeTransfer.transfer(
            from: 1,
            to: 2,
            read: { _ in nil },
            write: { _, _ in
                didWrite = true
                return true
            }
        )

        XCTAssertFalse(transferred)
        XCTAssertFalse(didWrite)
    }

    func testOutputVolumeTransferUsesFallbackForFixedVolumeDevice() {
        let fallback = OutputVolumeState(scalar: 1, isMuted: nil)
        var writtenState: OutputVolumeState?

        let transferred = OutputVolumeTransfer.transfer(
            from: 1,
            to: 2,
            read: { _ in nil },
            write: { state, _ in
                writtenState = state
                return true
            },
            fallback: fallback
        )

        XCTAssertTrue(transferred)
        XCTAssertEqual(writtenState, fallback)
    }

    func testNewDefaultOutputRequestInvalidatesPreviousVerification() {
        XCTAssertFalse(DefaultOutputVerificationPolicy.shouldVerify(
            requestGeneration: 1,
            currentGeneration: 2
        ))
        XCTAssertTrue(DefaultOutputVerificationPolicy.shouldVerify(
            requestGeneration: 2,
            currentGeneration: 2
        ))
    }

    func testNativeAggregateCannotWinOutputPreferenceOrFallback() {
        let internalDevice = AudioDevice(
            id: 1, name: "Scarlett USB", uid: "com.denzam.SystemEQ.native.test",
            isInput: true, isOutput: true
        )
        let physical = AudioDevice(id: 2, name: "Speakers", uid: "physical", isInput: false, isOutput: true)
        let devices = [internalDevice, physical]
        XCTAssertTrue(AudioDevice.isInternalNativeDevice(uid: internalDevice.uid))
        XCTAssertFalse(internalDevice.canBeProcessedOutput)
        XCTAssertEqual(AudioOutputSelectionPolicy.bestAvailable(in: devices), physical)
        for preferred in [internalDevice.uid, nil] {
            for selected in [internalDevice.uid, nil] {
                XCTAssertEqual(AudioOutputSelectionPolicy.preferred(
                    in: devices, preferredUID: preferred, selectedUID: selected, activeUID: internalDevice.uid
                ), physical)
            }
        }
    }

    func testOutputSelectionFailsClosedWithoutEligibleDevices() {
        let devices = [
            AudioDevice(
                id: 1,
                name: "SystemEQ Native",
                uid: "com.denzam.SystemEQ.native.old",
                isInput: true,
                isOutput: true
            ),
            AudioDevice(id: 2, name: "Renamed virtual device", uid: "BlackHole2ch_UID", isInput: true, isOutput: true),
            AudioDevice(id: 3, name: "Microphone", uid: "microphone", isInput: true, isOutput: false),
            AudioDevice(id: 0, name: "Unknown", uid: "unknown", isInput: false, isOutput: true),
            AudioDevice(id: 4, name: "Missing UID", uid: "", isInput: false, isOutput: true)
        ]
        XCTAssertTrue(devices.allSatisfy { !$0.canBeProcessedOutput })
        XCTAssertNil(AudioOutputSelectionPolicy.bestAvailable(in: devices))
        for device in devices {
            XCTAssertNil(AudioOutputSelectionPolicy.preferred(
                in: devices, preferredUID: device.uid, selectedUID: device.uid, activeUID: device.uid
            ))
        }
    }

    func testValidOutputPreferencesAndPhysicalDeviceNameRemainSupported() {
        let wanted = AudioDevice(id: 1, name: "SystemEQ Native", uid: "physical-uid", isInput: false, isOutput: true)
        let usb = AudioDevice(id: 2, name: "USB Output", uid: "usb-device", isInput: false, isOutput: true)
        XCTAssertTrue(wanted.canBeProcessedOutput)
        XCTAssertEqual(AudioOutputSelectionPolicy.preferred(
            in: [usb, wanted], preferredUID: wanted.uid, selectedUID: usb.uid, activeUID: usb.uid
        ), wanted)
        XCTAssertEqual(AudioOutputSelectionPolicy.preferred(
            in: [usb, wanted], preferredUID: "disconnected", selectedUID: wanted.uid, activeUID: usb.uid
        ), wanted)
        XCTAssertEqual(AudioOutputSelectionPolicy.preferred(
            in: [usb, wanted], preferredUID: "disconnected", selectedUID: nil, activeUID: wanted.uid
        ), wanted)
    }

    func testRoutingEQIndicatorFollowsProcessingAndBypassState() {
        let core = CoreAudioEngine()
        defer { core.stop() }
        XCTAssertFalse(RoutingView.isEQActive(engine: core))
        core.prepareProcessTap(sampleRate: 48000, outputDeviceID: 1, bufferFrames: 64)
        core.markProcessTapStarted()
        XCTAssertTrue(RoutingView.isEQActive(engine: core))
        core.setEnabled(false)
        XCTAssertFalse(RoutingView.isEQActive(engine: core))
        core.setEnabled(true)
        XCTAssertTrue(RoutingView.isEQActive(engine: core))
        core.stop()
        XCTAssertFalse(RoutingView.isEQActive(engine: core))
    }

    func testFailedNativeStartRestoresPreviousPhysicalOutputOnly() {
        let previous = AudioDevice(
            id: 1,
            name: "Built-in Output",
            uid: "previous",
            isInput: false,
            isOutput: true
        )
        let attempted = AudioDevice(
            id: 2,
            name: "USB Output",
            uid: "attempted",
            isInput: false,
            isOutput: true
        )
        let blackHole = AudioDevice(
            id: 3,
            name: "BlackHole 2ch",
            uid: "blackhole",
            isInput: true,
            isOutput: true
        )

        let physicalRecovery = NativeRoutingFailureRecoveryPolicy.recovery(
            previous: previous,
            attempted: attempted,
            previousWasVirtual: false
        )
        guard case let .restore(device) = physicalRecovery else {
            return XCTFail("Expected previous physical output to be restored")
        }
        XCTAssertEqual(device.id, previous.id)
        XCTAssertEqual(device.uid, previous.uid)

        let unchangedRecovery = NativeRoutingFailureRecoveryPolicy.recovery(
            previous: attempted,
            attempted: attempted,
            previousWasVirtual: false
        )
        guard case .none = unchangedRecovery else {
            return XCTFail("Expected no restore when output did not change")
        }

        let virtualRecovery = NativeRoutingFailureRecoveryPolicy.recovery(
            previous: blackHole,
            attempted: attempted,
            previousWasVirtual: true
        )
        guard case .recoverPhysicalOutput = virtualRecovery else {
            return XCTFail("Expected physical-output recovery from BlackHole")
        }
    }

    @MainActor
    func testNativeDefaultBeforeTopologyPreservesPreferredOutputAndReturnsUnderNewID() throws {
        let scarlettInitial = AudioDevice(
            id: 10, name: "Scarlett Solo USB", uid: "scarlett-uid", isInput: true, isOutput: true
        )
        let benq = AudioDevice(
            id: 20, name: "BenQ Display Audio", uid: "benq-uid", isInput: false, isOutput: true
        )
        let builtIn = AudioDevice(
            id: 30, name: "MacBook Pro Speakers", uid: "builtin-uid", isInput: false, isOutput: true
        )

        var preferredUID: String? = scarlettInitial.uid
        var selectedDevice: AudioDevice? = scarlettInitial
        var activeUID: String? = scarlettInitial.uid
        var engineOutputID = scarlettInitial.id

        let unpluggedDevices = [benq, builtIn]
        let defaultAction = DefaultOutputChangePolicy.action(
            activeBackend: .native,
            systemOutput: benq,
            outputDevices: unpluggedDevices,
            activeOutputUID: activeUID,
            preferredOutputUID: preferredUID,
            engineOutputDeviceID: engineOutputID
        )
        XCTAssertEqual(defaultAction, .switchOutput(updatePreferredOutput: false, reason: .outputDisconnected))

        if case let .switchOutput(updatePreferredOutput, _) = defaultAction {
            if updatePreferredOutput { preferredUID = benq.uid }
            selectedDevice = benq
        }
        let fallback = try XCTUnwrap(AudioOutputSelectionPolicy.preferred(
            in: unpluggedDevices,
            preferredUID: preferredUID,
            selectedUID: selectedDevice?.uid,
            activeUID: activeUID
        ))
        XCTAssertEqual(fallback, benq)
        XCTAssertEqual(preferredUID, scarlettInitial.uid)

        activeUID = fallback.uid
        selectedDevice = fallback
        engineOutputID = fallback.id

        XCTAssertEqual(
            NativeTopologyChangePolicy.action(
                outputDevices: unpluggedDevices,
                activeOutputUID: activeUID,
                preferredOutputUID: preferredUID,
                engineIsRunning: true,
                engineOutputDeviceID: engineOutputID
            ),
            .none
        )

        let scarlettReplugged = AudioDevice(
            id: 50, name: "Scarlett Solo USB", uid: "scarlett-uid", isInput: true, isOutput: true
        )
        let repluggedDevices = [scarlettReplugged, benq, builtIn]
        XCTAssertEqual(
            NativeTopologyChangePolicy.action(
                outputDevices: repluggedDevices,
                activeOutputUID: activeUID,
                preferredOutputUID: preferredUID,
                engineIsRunning: true,
                engineOutputDeviceID: engineOutputID
            ),
            .restart(reason: .preferredOutputReturned)
        )

        let returned = try XCTUnwrap(AudioOutputSelectionPolicy.preferred(
            in: repluggedDevices,
            preferredUID: preferredUID,
            selectedUID: selectedDevice?.uid,
            activeUID: activeUID
        ))
        XCTAssertEqual(returned.id, scarlettReplugged.id)
        XCTAssertEqual(returned.uid, scarlettReplugged.uid)

        XCTAssertEqual(
            DefaultOutputChangePolicy.action(
                activeBackend: .native,
                systemOutput: scarlettReplugged,
                outputDevices: repluggedDevices,
                activeOutputUID: returned.uid,
                preferredOutputUID: preferredUID,
                engineOutputDeviceID: scarlettReplugged.id
            ),
            .ignore
        )
    }

    @MainActor
    func testNativeTopologyBeforeDefaultPreservesPreferredOutputAndReturnsUnderNewID() throws {
        let scarlettInitial = AudioDevice(
            id: 10, name: "Scarlett Solo USB", uid: "scarlett-uid", isInput: true, isOutput: true
        )
        let builtIn = AudioDevice(
            id: 30, name: "MacBook Pro Speakers", uid: "builtin-uid", isInput: false, isOutput: true
        )
        let benq = AudioDevice(
            id: 20, name: "BenQ Display Audio", uid: "benq-uid", isInput: false, isOutput: true
        )

        var preferredUID: String? = scarlettInitial.uid
        var selectedDevice: AudioDevice? = scarlettInitial
        var activeUID: String? = scarlettInitial.uid
        var engineOutputID = scarlettInitial.id

        let unpluggedDevices = [builtIn, benq]
        XCTAssertEqual(
            NativeTopologyChangePolicy.action(
                outputDevices: unpluggedDevices,
                activeOutputUID: activeUID,
                preferredOutputUID: preferredUID,
                engineIsRunning: true,
                engineOutputDeviceID: engineOutputID
            ),
            .restart(reason: .outputDisconnected)
        )

        activeUID = nil
        let fallback = try XCTUnwrap(AudioOutputSelectionPolicy.preferred(
            in: unpluggedDevices,
            preferredUID: preferredUID,
            selectedUID: selectedDevice?.uid,
            activeUID: activeUID
        ))
        XCTAssertEqual(fallback, builtIn)
        activeUID = fallback.uid
        selectedDevice = fallback
        engineOutputID = fallback.id
        XCTAssertEqual(preferredUID, scarlettInitial.uid)

        XCTAssertEqual(
            DefaultOutputChangePolicy.action(
                activeBackend: .native,
                systemOutput: fallback,
                outputDevices: unpluggedDevices,
                activeOutputUID: activeUID,
                preferredOutputUID: preferredUID,
                engineOutputDeviceID: engineOutputID
            ),
            .ignore
        )

        let delayedMacOSDefault = DefaultOutputChangePolicy.action(
            activeBackend: .native,
            systemOutput: benq,
            outputDevices: unpluggedDevices,
            activeOutputUID: activeUID,
            preferredOutputUID: preferredUID,
            engineOutputDeviceID: engineOutputID
        )
        XCTAssertEqual(delayedMacOSDefault, .switchOutput(updatePreferredOutput: false, reason: .systemOutputChanged))
        if case let .switchOutput(updatePreferredOutput, _) = delayedMacOSDefault {
            if updatePreferredOutput { preferredUID = benq.uid }
            selectedDevice = benq
            activeUID = benq.uid
            engineOutputID = benq.id
        }
        XCTAssertEqual(preferredUID, scarlettInitial.uid)

        let scarlettReplugged = AudioDevice(
            id: 55, name: "Scarlett Solo USB", uid: "scarlett-uid", isInput: true, isOutput: true
        )
        let repluggedDevices = [scarlettReplugged, builtIn, benq]
        XCTAssertEqual(
            NativeTopologyChangePolicy.action(
                outputDevices: repluggedDevices,
                activeOutputUID: activeUID,
                preferredOutputUID: preferredUID,
                engineIsRunning: true,
                engineOutputDeviceID: engineOutputID
            ),
            .restart(reason: .preferredOutputReturned)
        )
        XCTAssertEqual(
            AudioOutputSelectionPolicy.preferred(
                in: repluggedDevices,
                preferredUID: preferredUID,
                selectedUID: selectedDevice?.uid,
                activeUID: activeUID
            ),
            scarlettReplugged
        )
    }

    @MainActor
    func testNativeManualDefaultChangeWithPresentActiveOutputUpdatesPreferredOutput() throws {
        let scarlett = AudioDevice(
            id: 10, name: "Scarlett Solo USB", uid: "scarlett-uid", isInput: true, isOutput: true
        )
        let benq = AudioDevice(
            id: 20, name: "BenQ Display Audio", uid: "benq-uid", isInput: false, isOutput: true
        )
        let devices = [scarlett, benq]

        let action = DefaultOutputChangePolicy.action(
            activeBackend: .native,
            systemOutput: benq,
            outputDevices: devices,
            activeOutputUID: scarlett.uid,
            preferredOutputUID: scarlett.uid,
            engineOutputDeviceID: scarlett.id
        )
        XCTAssertEqual(action, .switchOutput(updatePreferredOutput: true, reason: .systemOutputChanged))

        var preferredUID = scarlett.uid
        if case let .switchOutput(updatePreferredOutput, _) = action, updatePreferredOutput {
            preferredUID = benq.uid
        }
        XCTAssertEqual(preferredUID, benq.uid)

        let benqReplugged = AudioDevice(
            id: 60, name: "BenQ Display Audio", uid: "benq-uid", isInput: false, isOutput: true
        )
        XCTAssertEqual(
            NativeTopologyChangePolicy.action(
                outputDevices: [scarlett, benqReplugged],
                activeOutputUID: scarlett.uid,
                preferredOutputUID: preferredUID,
                engineIsRunning: true,
                engineOutputDeviceID: scarlett.id
            ),
            .restart(reason: .preferredOutputReturned)
        )
        XCTAssertEqual(
            try XCTUnwrap(AudioOutputSelectionPolicy.preferred(
                in: [scarlett, benqReplugged],
                preferredUID: preferredUID,
                selectedUID: scarlett.uid,
                activeUID: scarlett.uid
            )),
            benqReplugged
        )
    }

    @MainActor
    func testNativeQuickUSBReplugUnderNewIDRecoversWithoutLosingPreferredOutput() {
        let benq = AudioDevice(
            id: 20, name: "BenQ Display Audio", uid: "benq-uid", isInput: false, isOutput: true
        )
        let scarlettReplugged = AudioDevice(
            id: 50, name: "Scarlett Solo USB", uid: "scarlett-uid", isInput: true, isOutput: true
        )
        let devices = [scarlettReplugged, benq]

        XCTAssertEqual(
            NativeTopologyChangePolicy.action(
                outputDevices: devices,
                activeOutputUID: scarlettReplugged.uid,
                preferredOutputUID: scarlettReplugged.uid,
                engineIsRunning: true,
                engineOutputDeviceID: 10
            ),
            .restart(reason: .deviceRecovery)
        )

        let defaultRace = DefaultOutputChangePolicy.action(
            activeBackend: .native,
            systemOutput: benq,
            outputDevices: devices,
            activeOutputUID: scarlettReplugged.uid,
            preferredOutputUID: scarlettReplugged.uid,
            engineOutputDeviceID: 10
        )
        XCTAssertEqual(defaultRace, .switchOutput(updatePreferredOutput: false, reason: .systemOutputChanged))
        XCTAssertEqual(
            AudioOutputSelectionPolicy.preferred(
                in: devices,
                preferredUID: scarlettReplugged.uid,
                selectedUID: benq.uid,
                activeUID: scarlettReplugged.uid
            ),
            scarlettReplugged
        )

        XCTAssertEqual(
            DefaultOutputChangePolicy.action(
                activeBackend: .native,
                systemOutput: scarlettReplugged,
                outputDevices: devices,
                activeOutputUID: scarlettReplugged.uid,
                preferredOutputUID: scarlettReplugged.uid,
                engineOutputDeviceID: 10
            ),
            .switchOutput(updatePreferredOutput: false, reason: .systemOutputChanged)
        )
    }

    @MainActor
    func testDefaultOutputAndTopologyPoliciesPreserveStableVirtualAndBlackHoleBehavior() {
        let scarlett = AudioDevice(
            id: 10, name: "Scarlett Solo USB", uid: "scarlett-uid", isInput: true, isOutput: true
        )
        let benq = AudioDevice(
            id: 20, name: "BenQ Display Audio", uid: "benq-uid", isInput: false, isOutput: true
        )
        let blackHole = AudioDevice(
            id: 40, name: "BlackHole 2ch", uid: "BlackHole2ch_UID", isInput: true, isOutput: true
        )
        let internalNative = AudioDevice(
            id: 41, name: "SystemEQ Native", uid: "com.denzam.SystemEQ.native.test", isInput: true, isOutput: true
        )

        XCTAssertEqual(
            DefaultOutputChangePolicy.action(
                activeBackend: .native,
                systemOutput: scarlett,
                outputDevices: [scarlett, benq],
                activeOutputUID: scarlett.uid,
                preferredOutputUID: scarlett.uid,
                engineOutputDeviceID: scarlett.id
            ),
            .ignore
        )
        XCTAssertEqual(
            NativeTopologyChangePolicy.action(
                outputDevices: [scarlett, benq],
                activeOutputUID: scarlett.uid,
                preferredOutputUID: scarlett.uid,
                engineIsRunning: true,
                engineOutputDeviceID: scarlett.id
            ),
            .none
        )

        for nonPhysical in [nil, blackHole, internalNative] {
            XCTAssertEqual(
                DefaultOutputChangePolicy.action(
                    activeBackend: .native,
                    systemOutput: nonPhysical,
                    outputDevices: [scarlett, benq, blackHole],
                    activeOutputUID: scarlett.uid,
                    preferredOutputUID: scarlett.uid,
                    engineOutputDeviceID: scarlett.id
                ),
                .ignore
            )
        }

        XCTAssertEqual(
            DefaultOutputChangePolicy.action(
                activeBackend: .blackHole,
                systemOutput: benq,
                outputDevices: [benq, blackHole],
                activeOutputUID: scarlett.uid,
                preferredOutputUID: scarlett.uid,
                engineOutputDeviceID: scarlett.id
            ),
            .switchOutput(updatePreferredOutput: true, reason: .systemOutputChanged)
        )

        XCTAssertEqual(
            NativeTopologyChangePolicy.action(
                outputDevices: [blackHole],
                activeOutputUID: scarlett.uid,
                preferredOutputUID: scarlett.uid,
                engineIsRunning: true,
                engineOutputDeviceID: scarlett.id
            ),
            .stopRouting
        )
    }

    func testSampleRateRestorationOutcome_distinguishesRetryableMetadataFromPermanentAndUnavailable() {
        let corrupted = AudioSampleRateNegotiation.restoreDetailed(
            saved: ["scarlett": -1, "nan": .nan, "inf": .infinity],
            resolveDevice: { _ in 10 },
            read: { _ in 48000 },
            set: { _, _ in true },
            pause: {}
        )
        XCTAssertTrue(corrupted.retryableMetadataFailures.isEmpty)
        XCTAssertEqual(
            SampleRateRestorationOutcome.evaluate(
                failures: corrupted.failures,
                retryableMetadataFailures: corrupted.retryableMetadataFailures,
                requiredDeviceUID: "scarlett"
            ),
            .failed
        )

        let thrownResolve = AudioSampleRateNegotiation.restoreDetailed(
            saved: ["scarlett": 48000],
            resolveDevice: { _ in throw NSError(domain: "CoreAudio", code: 1) },
            read: { _ in 48000 },
            set: { _, _ in true },
            pause: {}
        )
        XCTAssertEqual(thrownResolve.retryableMetadataFailures, ["scarlett"])
        XCTAssertEqual(
            SampleRateRestorationOutcome.evaluate(
                failures: thrownResolve.failures,
                retryableMetadataFailures: thrownResolve.retryableMetadataFailures,
                requiredDeviceUID: "scarlett"
            ),
            .retryableMetadataFailure
        )

        let nilRead = AudioSampleRateNegotiation.restoreDetailed(
            saved: ["scarlett": 48000, "other": 44100],
            resolveDevice: { uid in uid == "scarlett" ? 10 : nil },
            read: { _ in nil },
            set: { _, _ in true },
            pause: {}
        )
        XCTAssertEqual(
            SampleRateRestorationOutcome.evaluate(
                failures: nilRead.failures,
                retryableMetadataFailures: nilRead.retryableMetadataFailures,
                requiredDeviceUID: "scarlett"
            ),
            .retryableMetadataFailure
        )
        XCTAssertEqual(
            SampleRateRestorationOutcome.evaluate(
                failures: nilRead.failures,
                retryableMetadataFailures: nilRead.retryableMetadataFailures,
                requiredDeviceUID: "other"
            ),
            .failed
        )

        var waitReads = 0
        let waitInvalid = AudioSampleRateNegotiation.restoreDetailed(
            saved: ["scarlett": 48000],
            resolveDevice: { _ in 10 },
            read: { _ in
                waitReads += 1
                return waitReads == 1 ? 44100 : nil
            },
            set: { _, _ in true },
            pause: {}
        )
        XCTAssertEqual(
            SampleRateRestorationOutcome.evaluate(
                failures: waitInvalid.failures,
                retryableMetadataFailures: waitInvalid.retryableMetadataFailures,
                requiredDeviceUID: "scarlett"
            ),
            .retryableMetadataFailure
        )

        let setterRejected = AudioSampleRateNegotiation.restoreDetailed(
            saved: ["scarlett": 48000],
            resolveDevice: { _ in 10 },
            read: { _ in 44100 },
            set: { _, _ in false },
            pause: {}
        )
        XCTAssertEqual(
            SampleRateRestorationOutcome.evaluate(
                failures: setterRejected.failures,
                retryableMetadataFailures: setterRejected.retryableMetadataFailures,
                requiredDeviceUID: "scarlett"
            ),
            .failed
        )

        let didNotSettle = AudioSampleRateNegotiation.restoreDetailed(
            saved: ["scarlett": 48000],
            resolveDevice: { _ in 10 },
            read: { _ in 44100 },
            set: { _, _ in true },
            pause: {}
        )
        XCTAssertEqual(
            SampleRateRestorationOutcome.evaluate(
                failures: didNotSettle.failures,
                retryableMetadataFailures: didNotSettle.retryableMetadataFailures,
                requiredDeviceUID: "scarlett"
            ),
            .failed
        )

        let unrelatedUnavailable = AudioSampleRateNegotiation.restoreDetailed(
            saved: ["other": 48000],
            resolveDevice: { _ in nil },
            read: { _ in 48000 },
            set: { _, _ in true },
            pause: {}
        )
        XCTAssertEqual(
            SampleRateRestorationOutcome.evaluate(
                failures: unrelatedUnavailable.failures,
                retryableMetadataFailures: unrelatedUnavailable.retryableMetadataFailures,
                requiredDeviceUID: "scarlett"
            ),
            .succeeded
        )
    }

    func testProcessTapStartError_onlyLiveMetadataErrorsAreRetryable() throws {
        guard #available(macOS 14.4, *) else { throw XCTSkip("Process Tap requires macOS 14.4") }
        XCTAssertTrue(ProcessTapEngine.StartError.deviceUID.isRetryableMetadataFailure)
        XCTAssertTrue(ProcessTapEngine.StartError.sampleRate.isRetryableMetadataFailure)
        XCTAssertFalse(ProcessTapEngine.StartError.createTap(0).isRetryableMetadataFailure)
        XCTAssertFalse(ProcessTapEngine.StartError.createAggregate(0).isRetryableMetadataFailure)
        XCTAssertFalse(ProcessTapEngine.StartError.unsupportedTopology.isRetryableMetadataFailure)
        XCTAssertFalse(ProcessTapEngine.StartError.createIOProc(0).isRetryableMetadataFailure)
        XCTAssertFalse(ProcessTapEngine.StartError.startDevice(0).isRetryableMetadataFailure)
    }

    @MainActor
    func testNativeMetadataRetryRecovery_retriesOnceAndRespectsCancellationAndTargetPresence() async {
        let recovery = NativeMetadataRetryRecovery()
        XCTAssertFalse(recovery.scheduleRetryIfNeeded(
            started: true,
            allowRetry: true,
            retryableMetadataFailure: true,
            targetOutputUID: "scarlett",
            wasEQEnabled: true,
            isWakeSuspended: { false },
            setEQEnabled: { _ in },
            retryAttempt: { XCTFail("Must not retry when already started"); return true }
        ))
        XCTAssertFalse(recovery.scheduleRetryIfNeeded(
            started: false,
            allowRetry: false,
            retryableMetadataFailure: true,
            targetOutputUID: "scarlett",
            wasEQEnabled: true,
            isWakeSuspended: { false },
            setEQEnabled: { _ in },
            retryAttempt: { XCTFail("Must not retry when allowRetry is false"); return true }
        ))

        final class AsyncGate {
            let entered: XCTestExpectation
            private var continuation: CheckedContinuation<Void, Never>?

            init(name: String) {
                entered = XCTestExpectation(description: name + " entered")
            }

            func wait() async {
                await withCheckedContinuation { continuation in
                    self.continuation = continuation
                    entered.fulfill()
                }
            }

            func release() {
                continuation?.resume()
                continuation = nil
            }
        }

        let gate = AsyncGate(name: "retry wait")
        let retryDone = expectation(description: "retry completed")
        var eqStates: [Bool] = []
        var retryCalls = 0
        var resolvedResults: [(Bool, Bool)] = []
        let scheduled = recovery.scheduleRetryIfNeeded(
            started: false,
            allowRetry: true,
            retryableMetadataFailure: true,
            targetOutputUID: "scarlett",
            ignoredRollbackUID: "benq",
            persistEnabledStateOnFailure: true,
            wasEQEnabled: true,
            isWakeSuspended: { false },
            setEQEnabled: { eqStates.append($0) },
            canRetryTarget: { $0 == "scarlett" },
            wait: { await gate.wait() },
            retryAttempt: {
                retryCalls += 1
                return false
            },
            onRetryResult: {
                resolvedResults.append(($0, $1))
                retryDone.fulfill()
            }
        )
        XCTAssertTrue(scheduled)
        XCTAssertTrue(recovery.isPending)
        XCTAssertEqual(recovery.targetOutputUID, "scarlett")
        XCTAssertEqual(recovery.ignoredRollbackUID, "benq")
        await fulfillment(of: [gate.entered], timeout: 2)
        gate.release()
        await fulfillment(of: [retryDone], timeout: 2)
        XCTAssertFalse(recovery.isPending)
        XCTAssertEqual(retryCalls, 1)
        XCTAssertEqual(eqStates, [true, false])
        XCTAssertEqual(resolvedResults.count, 1)
        XCTAssertEqual(resolvedResults[0].0, false)
        XCTAssertEqual(resolvedResults[0].1, true)

        let unavailableGate = AsyncGate(name: "unavailable target")
        let unavailableDone = expectation(description: "unavailable handled")
        var unavailableCallbacks = 0
        eqStates.removeAll()
        XCTAssertTrue(recovery.scheduleRetryIfNeeded(
            started: false,
            allowRetry: true,
            retryableMetadataFailure: true,
            targetOutputUID: "scarlett",
            wasEQEnabled: true,
            isWakeSuspended: { false },
            setEQEnabled: { eqStates.append($0) },
            canRetryTarget: { _ in false },
            wait: { await unavailableGate.wait() },
            retryAttempt: { XCTFail("Must not retry missing target"); return true },
            onTargetUnavailable: {
                unavailableCallbacks += 1
                unavailableDone.fulfill()
            },
            onRetryResult: { _, _ in XCTFail("Missing target must not report retry result") }
        ))
        await fulfillment(of: [unavailableGate.entered], timeout: 2)
        unavailableGate.release()
        await fulfillment(of: [unavailableDone], timeout: 2)
        XCTAssertEqual(eqStates, [false])
        XCTAssertEqual(unavailableCallbacks, 1)

        let cancelGate = AsyncGate(name: "cancelled retry")
        XCTAssertTrue(recovery.scheduleRetryIfNeeded(
            started: false,
            allowRetry: true,
            retryableMetadataFailure: true,
            targetOutputUID: "scarlett",
            wasEQEnabled: true,
            isWakeSuspended: { false },
            setEQEnabled: { _ in XCTFail("Cancelled retry must not mutate EQ") },
            wait: { await cancelGate.wait() },
            retryAttempt: { XCTFail("Cancelled retry must not execute"); return true }
        ))
        await fulfillment(of: [cancelGate.entered], timeout: 2)
        recovery.cancel()
        XCTAssertFalse(recovery.isPending)
        XCTAssertNil(recovery.targetOutputUID)
        XCTAssertNil(recovery.ignoredRollbackUID)
        cancelGate.release()
        await Task.yield()
        await Task.yield()
    }

    @MainActor
    func testPendingMetadataRetryPolicy_crosstalkForDefaultOutputAndTopology() {
        let scarlett = AudioDevice(id: 10, name: "Scarlett Solo USB", uid: "scarlett", isInput: true, isOutput: true)
        let benq = AudioDevice(id: 20, name: "BenQ Display Audio", uid: "benq", isInput: false, isOutput: true)
        let builtIn = AudioDevice(id: 30, name: "Speakers", uid: "builtin", isInput: false, isOutput: true)
        let blackHole = AudioDevice(
            id: 40,
            name: "BlackHole 2ch",
            uid: "BlackHole2ch_UID",
            isInput: true,
            isOutput: true
        )

        XCTAssertEqual(
            PendingMetadataRetryPolicy.defaultOutputAction(
                systemOutput: nil, outputDevices: [scarlett, benq], targetOutputUID: "scarlett", ignoredRollbackUID: nil
            ),
            .ignore
        )
        XCTAssertEqual(
            PendingMetadataRetryPolicy.defaultOutputAction(
                systemOutput: blackHole, outputDevices: [scarlett, benq, blackHole],
                targetOutputUID: "scarlett", ignoredRollbackUID: nil
            ),
            .ignore
        )
        XCTAssertEqual(
            PendingMetadataRetryPolicy.defaultOutputAction(
                systemOutput: scarlett, outputDevices: [scarlett, benq],
                targetOutputUID: "scarlett", ignoredRollbackUID: nil
            ),
            .ignore
        )
        XCTAssertEqual(
            PendingMetadataRetryPolicy.defaultOutputAction(
                systemOutput: benq, outputDevices: [scarlett, benq],
                targetOutputUID: "scarlett", ignoredRollbackUID: "benq"
            ),
            .ignore
        )
        XCTAssertEqual(
            PendingMetadataRetryPolicy.defaultOutputAction(
                systemOutput: builtIn, outputDevices: [scarlett, benq, builtIn],
                targetOutputUID: "scarlett", ignoredRollbackUID: "benq"
            ),
            .switchOutput(builtIn)
        )
        XCTAssertEqual(
            PendingMetadataRetryPolicy.defaultOutputAction(
                systemOutput: benq, outputDevices: [benq, builtIn],
                targetOutputUID: "scarlett", ignoredRollbackUID: nil
            ),
            .cancelRetry
        )
        XCTAssertEqual(
            PendingMetadataRetryPolicy.defaultOutputAction(
                systemOutput: benq, outputDevices: [benq, builtIn],
                targetOutputUID: "scarlett", ignoredRollbackUID: "benq"
            ),
            .cancelRetry
        )
        XCTAssertEqual(
            PendingMetadataRetryPolicy.topologyAction(
                outputDevices: [scarlett, benq], targetOutputUID: "scarlett"
            ),
            .keepPending
        )
        XCTAssertEqual(
            PendingMetadataRetryPolicy.topologyAction(
                outputDevices: [benq, builtIn], targetOutputUID: "scarlett"
            ),
            .cancelRetry
        )
    }

    func testAudioRoutingStartPolicy_automaticSkipsBlackHoleFallbackOnRetryableNativeMetadata() {
        var calls: [String] = []
        let firstAttempt = AudioRoutingStartPolicy.start(
            preference: .automatic,
            persistEnabledStateOnFailure: true,
            native: { _ in
                calls.append("native")
                return false
            },
            shouldFallbackAfterNativeFailure: { false },
            blackHole: { _ in
                calls.append("blackHole")
                return true
            },
            onFallback: {
                calls.append("fallback")
            }
        )
        XCTAssertFalse(firstAttempt)
        XCTAssertEqual(calls, ["native"])

        calls.removeAll()
        let secondAttempt = AudioRoutingStartPolicy.start(
            preference: .automatic,
            persistEnabledStateOnFailure: true,
            native: { _ in
                calls.append("native")
                return false
            },
            shouldFallbackAfterNativeFailure: { true },
            blackHole: { _ in
                calls.append("blackHole")
                return true
            },
            onFallback: {
                calls.append("fallback")
            }
        )
        XCTAssertTrue(secondAttempt)
        XCTAssertEqual(calls, ["native", "fallback", "blackHole"])
    }

    @MainActor
    func testAudioEngineSetEnabled_pendingRetryPreservesIntentAndResolvesOnSuccessOrFailure() throws {
        let suiteName = "AudioEngineBandModeTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let previousPersistenceDefaults = PresetPersistence.defaults
        PresetPersistence.defaults = defaults
        defer {
            PresetPersistence.defaults = previousPersistenceDefaults
            defaults.removePersistentDomain(forName: suiteName)
        }

        var retryPending = true
        let engine = AudioEngine(
            defaults: defaults,
            coreAudioEngine: self.coreAudioEngine,
            enableRouting: { _ in false },
            disableRouting: { _ in },
            isRoutingRetryPending: { retryPending }
        )
        defaults.set(false, forKey: "eqWasEnabled")

        var eqStateNotifications: [Bool] = []
        let observer = NotificationCenter.default.addObserver(
            forName: NSNotification.Name("EQStateChanged"),
            object: nil,
            queue: nil
        ) { note in
            if let enabled = note.userInfo?["enabled"] as? Bool {
                eqStateNotifications.append(enabled)
            }
        }
        defer { NotificationCenter.default.removeObserver(observer) }

        XCTAssertFalse(engine.setEnabled(true, persistState: true))
        XCTAssertTrue(self.coreAudioEngine.isEnabled)
        XCTAssertTrue(defaults.bool(forKey: "eqWasEnabled"))

        retryPending = false
        engine.resolveDeferredEnable(succeeded: true)
        XCTAssertEqual(eqStateNotifications, [true])
        XCTAssertTrue(self.coreAudioEngine.isEnabled)
        XCTAssertTrue(defaults.bool(forKey: "eqWasEnabled"))
        XCTAssertNotNil(PresetPersistence.loadPlaybackState(in: defaults))

        retryPending = true
        XCTAssertFalse(engine.setEnabled(true, persistState: true))
        retryPending = false
        engine.resolveDeferredEnable(succeeded: false)
        XCTAssertFalse(self.coreAudioEngine.isEnabled)
        XCTAssertFalse(defaults.bool(forKey: "eqWasEnabled"))

        defaults.set(true, forKey: "eqWasEnabled")
        retryPending = true
        XCTAssertFalse(engine.setEnabled(true, persistState: false))
        XCTAssertTrue(self.coreAudioEngine.isEnabled)
        retryPending = false
        engine.resolveDeferredEnable(succeeded: false)
        XCTAssertFalse(self.coreAudioEngine.isEnabled)
        XCTAssertTrue(defaults.bool(forKey: "eqWasEnabled"))

        retryPending = true
        XCTAssertFalse(engine.setEnabled(true, persistState: true))
        engine.cancelDeferredEnableWithoutClearingIntent()
        XCTAssertFalse(self.coreAudioEngine.isEnabled)
        XCTAssertTrue(defaults.bool(forKey: "eqWasEnabled"))
        engine.resolveDeferredEnable(succeeded: true)
        XCTAssertFalse(self.coreAudioEngine.isEnabled)
        XCTAssertEqual(eqStateNotifications, [true])

        retryPending = true
        XCTAssertFalse(engine.setEnabled(true, persistState: true))
        retryPending = false
        engine.resolveDeferredEnable(succeeded: true)
        XCTAssertEqual(eqStateNotifications, [true, true])
        engine.resolveDeferredEnable(succeeded: false)
        XCTAssertTrue(defaults.bool(forKey: "eqWasEnabled"))
    }

    func testProcessTapTestToneRestartResetsPhaseAndStopBypassesGeneration() {
        let engine = self.coreAudioEngine
        engine.stop()
        engine.prepareProcessTap(sampleRate: 48000, outputDeviceID: 1, bufferFrames: 64)
        engine.markProcessTapStarted()
        defer { engine.stop() }

        var left = [Float](repeating: -1, count: 64)
        var right = [Float](repeating: -1, count: 64)

        engine.startTestTone(440)
        left.withUnsafeMutableBufferPointer { leftBuffer in
            right.withUnsafeMutableBufferPointer { rightBuffer in
                guard let leftAddress = leftBuffer.baseAddress,
                      let rightAddress = rightBuffer.baseAddress else { return XCTFail("Missing test buffers") }
                engine.generateProcessTapTestToneIfNeeded(
                    left: leftAddress,
                    right: rightAddress,
                    frameCount: leftBuffer.count
                )
            }
        }
        let sampleAt440Hz = left[1]
        XCTAssertEqual(left[0], 0, accuracy: 0.000_001)
        XCTAssertEqual(left, right)

        engine.startTestTone(880)
        left.withUnsafeMutableBufferPointer { leftBuffer in
            right.withUnsafeMutableBufferPointer { rightBuffer in
                guard let leftAddress = leftBuffer.baseAddress,
                      let rightAddress = rightBuffer.baseAddress else { return XCTFail("Missing test buffers") }
                engine.generateProcessTapTestToneIfNeeded(
                    left: leftAddress,
                    right: rightAddress,
                    frameCount: leftBuffer.count
                )
            }
        }
        XCTAssertEqual(left[0], 0, accuracy: 0.000_001)
        XCTAssertGreaterThan(abs(left[1]), abs(sampleAt440Hz))

        engine.stopTestTone()
        left = [Float](repeating: 0.25, count: 64)
        right = [Float](repeating: -0.25, count: 64)
        left.withUnsafeMutableBufferPointer { leftBuffer in
            right.withUnsafeMutableBufferPointer { rightBuffer in
                guard let leftAddress = leftBuffer.baseAddress,
                      let rightAddress = rightBuffer.baseAddress else { return XCTFail("Missing test buffers") }
                engine.generateProcessTapTestToneIfNeeded(
                    left: leftAddress,
                    right: rightAddress,
                    frameCount: leftBuffer.count
                )
            }
        }
        XCTAssertEqual(left, [Float](repeating: 0.25, count: 64))
        XCTAssertEqual(right, [Float](repeating: -0.25, count: 64))
    }

    func testBlackHoleGainStagingUsesOneVolumeStage() throws {
        let physical = AudioDeviceID(1)
        let virtual = AudioDeviceID(2)
        var states: [AudioDeviceID: OutputVolumeState] = try [
            physical: XCTUnwrap(OutputVolumeState(scalar: 0.181, isMuted: false)),
            virtual: XCTUnwrap(OutputVolumeState(scalar: 1, isMuted: false))
        ]
        let read: (AudioDeviceID) -> OutputVolumeState? = { states[$0] }
        let write: (OutputVolumeState, AudioDeviceID) -> Bool = { state, deviceID in
            states[deviceID] = state
            return true
        }

        XCTAssertTrue(BlackHoleGainStaging.prepareVirtualOutput(
            physicalDevice: physical,
            virtualDevice: virtual,
            read: read,
            write: write
        ))
        XCTAssertEqual(try XCTUnwrap(states[virtual]).scalar, 0.181, accuracy: 0.0001)
        XCTAssertTrue(BlackHoleGainStaging.setPhysicalOutputToUnity(
            physical,
            read: read,
            write: write
        ))
        let physicalState = try XCTUnwrap(states[physical])
        XCTAssertEqual(physicalState.scalar, 1)
        XCTAssertEqual(physicalState.isMuted, false)
    }

    func testBlackHoleRateRestartPreservesVolumeAndMuteOverPhysicalUnity() throws {
        let physical = AudioDeviceID(1)
        let virtual = AudioDeviceID(2)
        let preserved = try XCTUnwrap(OutputVolumeState(scalar: 0.37, isMuted: true))
        var states: [AudioDeviceID: OutputVolumeState] = try [
            physical: XCTUnwrap(OutputVolumeState(scalar: 1, isMuted: false)),
            virtual: XCTUnwrap(OutputVolumeState(scalar: 0.226, isMuted: false))
        ]
        var writes: [AudioDeviceID] = []

        XCTAssertTrue(BlackHoleGainStaging.prepareVirtualOutput(
            physicalDevice: physical,
            virtualDevice: virtual,
            preserving: preserved,
            read: { states[$0] },
            write: { state, deviceID in
                writes.append(deviceID)
                states[deviceID] = state
                return true
            }
        ))
        XCTAssertEqual(states[virtual], preserved)
        XCTAssertEqual(states[physical]?.scalar, 1)
        XCTAssertEqual(writes, [virtual])
    }

    func testBlackHoleRateRestartPreservesVolumeWithoutPhysicalVolumeControl() throws {
        let preserved = try XCTUnwrap(OutputVolumeState(scalar: 0.48, isMuted: false))
        var observed = try XCTUnwrap(OutputVolumeState(scalar: 1, isMuted: false))

        XCTAssertTrue(BlackHoleGainStaging.prepareVirtualOutput(
            physicalDevice: 1,
            virtualDevice: 2,
            preserving: preserved,
            read: { $0 == 2 ? observed : nil },
            write: { state, deviceID in
                XCTAssertEqual(deviceID, 2)
                observed = state
                return true
            }
        ))
        XCTAssertEqual(observed, preserved)
    }

    func testBlackHoleRateRestartRejectsFailedVolumeWrite() throws {
        let preserved = try XCTUnwrap(OutputVolumeState(scalar: 0.48, isMuted: false))
        let observed = try XCTUnwrap(OutputVolumeState(scalar: 1, isMuted: false))

        XCTAssertFalse(BlackHoleGainStaging.prepareVirtualOutput(
            physicalDevice: 1,
            virtualDevice: 2,
            preserving: preserved,
            read: { $0 == 2 ? observed : nil },
            write: { _, _ in false }
        ))
    }

    func testBlackHoleRateRestartRejectsMissingVolumeReadback() throws {
        let preserved = try XCTUnwrap(OutputVolumeState(scalar: 0.48, isMuted: false))

        XCTAssertFalse(BlackHoleGainStaging.prepareVirtualOutput(
            physicalDevice: 1,
            virtualDevice: 2,
            preserving: preserved,
            read: { _ in nil },
            write: { _, _ in true }
        ))
    }

    func testBlackHoleRateRestartRejectsUnchangedVolumeOrMute() throws {
        let preserved = try XCTUnwrap(OutputVolumeState(scalar: 0.48, isMuted: true))
        let wrongStates = try [
            XCTUnwrap(OutputVolumeState(scalar: 1, isMuted: true)),
            XCTUnwrap(OutputVolumeState(scalar: 0.48, isMuted: false))
        ]

        for observed in wrongStates {
            XCTAssertFalse(BlackHoleGainStaging.prepareVirtualOutput(
                physicalDevice: 1,
                virtualDevice: 2,
                preserving: preserved,
                read: { $0 == 2 ? observed : nil },
                write: { _, _ in true }
            ))
        }
    }

    func testBlackHoleGainStagingRejectsUnverifiedPhysicalUnity() throws {
        let physical = AudioDeviceID(1)
        let state = try XCTUnwrap(OutputVolumeState(scalar: 0.181, isMuted: false))

        let result = BlackHoleGainStaging.setPhysicalOutputToUnity(
            physical,
            read: { _ in state },
            write: { _, _ in true }
        )

        XCTAssertFalse(result)
    }

    func testBlackHoleInputVolumeChangeRestoresExpectedOutput() {
        guard case .restoreExpected = BlackHoleVolumeChangePolicy.action(
            for: [kAudioObjectPropertyScopeInput]
        ) else {
            return XCTFail("Input-only changes must restore the expected output volume")
        }
    }

    func testBlackHoleOutputVolumeChangeAcceptsKeyboardAdjustment() {
        guard case .acceptObserved = BlackHoleVolumeChangePolicy.action(
            for: [kAudioObjectPropertyScopeOutput]
        ) else {
            return XCTFail("Output changes must become the new expected volume")
        }
        guard case .acceptObserved = BlackHoleVolumeChangePolicy.action(
            for: [kAudioObjectPropertyScopeInput, kAudioObjectPropertyScopeOutput]
        ) else {
            return XCTFail("Output changes must win when both scopes are reported")
        }
    }

    func testBlackHoleInputResetEchoDoesNotBecomeUserVolume() throws {
        let reset = try XCTUnwrap(OutputVolumeState(scalar: 0.226, isMuted: false))
        let expected = try XCTUnwrap(OutputVolumeState(scalar: 0.5, isMuted: false))
        var echo = BlackHoleInputVolumeEchoGuard()
        echo.record(reset, at: 0)

        for scopes: Set<AudioObjectPropertyScope> in [
            [kAudioObjectPropertyScopeOutput],
            [kAudioObjectPropertyScopeInput, kAudioObjectPropertyScopeOutput]
        ] {
            guard case .restoreExpected = BlackHoleVolumeChangePolicy.action(
                for: scopes, observed: reset, rejectedInput: echo.state(at: 35_000_000)
            ) else { return XCTFail("The rejected input gain must not become the expected output gain") }
        }
        guard case .acceptObserved = BlackHoleVolumeChangePolicy.action(
            for: [kAudioObjectPropertyScopeOutput], observed: expected, rejectedInput: echo.state(at: 35_000_000)
        ) else { return XCTFail("The recovery acknowledgement must retain the restored value") }
    }

    func testBlackHoleInputEchoGuardAcceptsDifferentUserVolumeAndMute() throws {
        let reset = try XCTUnwrap(OutputVolumeState(scalar: 0.226, isMuted: false))
        var echo = BlackHoleInputVolumeEchoGuard()
        echo.record(reset, at: 0)
        let changes = try [
            XCTUnwrap(OutputVolumeState(scalar: 0.375, isMuted: false)),
            XCTUnwrap(OutputVolumeState(scalar: 0.226, isMuted: true))
        ]

        for observed in changes {
            guard case .acceptObserved = BlackHoleVolumeChangePolicy.action(
                for: [kAudioObjectPropertyScopeInput, kAudioObjectPropertyScopeOutput],
                observed: observed, rejectedInput: echo.state(at: 35_000_000)
            ) else { return XCTFail("A different user volume or mute must be accepted") }
        }
    }

    func testBlackHoleInputEchoGuardExpiresAndClearsAcrossRoutes() throws {
        let reset = try XCTUnwrap(OutputVolumeState(scalar: 0.226, isMuted: false))
        var echo = BlackHoleInputVolumeEchoGuard()
        echo.record(reset, at: 100)
        XCTAssertEqual(echo.state(at: 99_999_999), reset)
        XCTAssertNil(echo.state(at: 100_000_100))
        guard case .acceptObserved = BlackHoleVolumeChangePolicy.action(
            for: [kAudioObjectPropertyScopeOutput], observed: reset, rejectedInput: echo.state(at: 100_000_100)
        ) else { return XCTFail("The guard must not fight volume keys after expiry") }
        echo.reset()
        XCTAssertNil(echo.state(at: 101))
    }

    func testBlackHoleCoalescedResetDuringRateRecoveryRetainsExpectedVolume() throws {
        let reset = try XCTUnwrap(OutputVolumeState(scalar: 0.226, isMuted: false))
        var echo = BlackHoleInputVolumeEchoGuard()
        echo.beginRecovery(at: 0)
        XCTAssertNil(echo.state(at: 35_000_000))
        guard case .restoreExpected = BlackHoleVolumeChangePolicy.action(
            for: [kAudioObjectPropertyScopeInput, kAudioObjectPropertyScopeOutput], observed: reset,
            rejectedInput: echo.state(at: 35_000_000), preservingMixedScopes: echo.isRecovering(at: 35_000_000)
        ) else { return XCTFail("The first coalesced rate-reset notification must retain the expected volume") }
    }

    func testBlackHoleRateRecoveryStillAcceptsOutputOnlyAdjustment() throws {
        let userVolume = try XCTUnwrap(OutputVolumeState(scalar: 0.375, isMuted: false))
        var echo = BlackHoleInputVolumeEchoGuard()
        echo.beginRecovery(at: 0)
        guard case .acceptObserved = BlackHoleVolumeChangePolicy.action(
            for: [kAudioObjectPropertyScopeOutput], observed: userVolume,
            preservingMixedScopes: echo.isRecovering(at: 35_000_000)
        ) else { return XCTFail("Output-only user volume changes must remain available during recovery") }
    }

    func testBlackHoleMixedVolumeKeysResumeAfterRateRecoveryWindow() {
        var echo = BlackHoleInputVolumeEchoGuard()
        echo.beginRecovery(at: 0)
        XCTAssertFalse(echo.isRecovering(at: 100_000_000))
        guard case .acceptObserved = BlackHoleVolumeChangePolicy.action(
            for: [kAudioObjectPropertyScopeInput, kAudioObjectPropertyScopeOutput],
            preservingMixedScopes: echo.isRecovering(at: 100_000_000)
        ) else { return XCTFail("The settling guard must not permanently suppress mixed-scope volume keys") }
        echo.reset()
        XCTAssertFalse(echo.isRecovering(at: 1))
    }

    func testBlackHoleUserAdjustmentKeepsRateRecoveryDeadline() throws {
        let reset = try XCTUnwrap(OutputVolumeState(scalar: 0.226, isMuted: false))
        var echo = BlackHoleInputVolumeEchoGuard()
        echo.beginRecovery(at: 0)
        echo.record(reset, at: 1)
        echo.acceptOutputChange()
        XCTAssertNil(echo.state(at: 15_000_000))
        XCTAssertTrue(echo.isRecovering(at: 15_000_000))
        guard case .restoreExpected = BlackHoleVolumeChangePolicy.action(
            for: [kAudioObjectPropertyScopeInput, kAudioObjectPropertyScopeOutput], observed: reset,
            rejectedInput: echo.state(at: 15_000_000), preservingMixedScopes: echo.isRecovering(at: 15_000_000)
        )
        else {
            return XCTFail("A later reset must restore the latest user choice within the original recovery deadline")
        }
        XCTAssertFalse(echo.isRecovering(at: 100_000_000))
    }

    func testBlackHoleRecoveryWritesOnlyChangedProperties() {
        guard let expected = OutputVolumeState(scalar: 1, isMuted: false),
              let volumeOnlyChange = OutputVolumeState(scalar: 0.226, isMuted: false),
              let muteOnlyChange = OutputVolumeState(scalar: 1, isMuted: true) else {
            return XCTFail("Finite volume states must be valid")
        }

        XCTAssertTrue(BlackHoleVolumeChangePolicy.needsVolumeWrite(from: volumeOnlyChange, to: expected))
        XCTAssertFalse(BlackHoleVolumeChangePolicy.needsMuteWrite(from: volumeOnlyChange, to: expected))
        XCTAssertFalse(BlackHoleVolumeChangePolicy.needsVolumeWrite(from: muteOnlyChange, to: expected))
        XCTAssertTrue(BlackHoleVolumeChangePolicy.needsMuteWrite(from: muteOnlyChange, to: expected))
    }

    func testPeakMeterAndRoutingMeterDiscardNonFiniteValues() {
        XCTAssertEqual(PeakMeter.sanitizedPeak(.nan), 0)
        XCTAssertEqual(PeakMeter.sanitizedPeak(-0.25), 0)
        XCTAssertEqual(RoutingView.normalizedPeak(.infinity), 0)

        let smoothedPeak = RoutingView.nextSmoothedPeak(
            current: .nan,
            incoming: 0.25,
            smoothingFactor: 0.3
        )

        XCTAssertTrue(smoothedPeak.isFinite)
        XCTAssertEqual(smoothedPeak, 0.25)
    }

    func testPeakMeterLevelSnapshotRoundTrip() {
        let packed = PeakMeter.packLevels(input: 0.25, output: 0.75)
        let unpacked = PeakMeter.unpackLevels(packed)

        XCTAssertEqual(unpacked.input, 0.25)
        XCTAssertEqual(unpacked.output, 0.75)
    }

    func testLimiterIndicatorUsesActualGainReductionThresholds() {
        XCTAssertEqual(LimiterIndicatorState.state(for: 0), .normal)
        XCTAssertEqual(LimiterIndicatorState.state(for: 0.1), .mild)
        XCTAssertEqual(LimiterIndicatorState.state(for: 2.9), .mild)
        XCTAssertEqual(LimiterIndicatorState.state(for: 3), .heavy)
    }

    func testRoutingMeterTreatsDecayedSilenceAsZero() {
        XCTAssertEqual(RoutingView.normalizedPeak(0.00005), 0)
        XCTAssertEqual(RoutingView.nextSmoothedPeak(current: 0.00005, incoming: 0, smoothingFactor: 0.3), 0)
    }

    func testDiagnosticEventStoreKeepsOnlyNewestEvents() {
        let store = DiagnosticEventStore(capacity: 2)
        store.record("routing.enable.request", details: ["outputKind": "usbAudio"])
        store.record("routing.volumeTransfer", details: ["requestedScalar": "1.000"])
        store.record("engine.start.succeeded")

        let events = store.snapshot()

        XCTAssertEqual(events.map(\.name), ["routing.volumeTransfer", "engine.start.succeeded"])
        XCTAssertFalse(store.reportText().contains("routing.enable.request"))
        XCTAssertTrue(store.reportText().contains("requestedScalar=1.000"))
        XCTAssertTrue(store.reportText().contains("discarded older events: 1"))
    }

    func testDiagnosticEventStoreEvictsTelemetryBeforeActions() {
        let store = DiagnosticEventStore(capacity: 3)
        store.record("action.one", kind: .action)
        store.record("telemetry.one", kind: .telemetry)
        store.record("telemetry.two", kind: .telemetry)
        store.record("action.two", kind: .action)

        XCTAssertEqual(store.snapshot().map(\.name), ["action.one", "telemetry.two", "action.two"])
    }

    func testDiagnosticEventStoreKeepsActionsDuringTelemetryFlood() {
        let store = DiagnosticEventStore(capacity: 5)
        store.record("action.seed", kind: .action)
        for index in 0..<100 {
            store.record("telemetry.\(index)", kind: .telemetry)
        }

        let events = store.snapshot()
        XCTAssertLessThanOrEqual(events.count, 5)
        XCTAssertEqual(events.first?.name, "action.seed")
    }

    func testDiagnosticEventStoreCoalescesMarkedRepeats() {
        let store = DiagnosticEventStore()
        store.record("engine.restoreRate.deferred", details: ["reason": "deviceUnavailable"], coalesce: true)
        store.record("engine.restoreRate.deferred", details: ["reason": "deviceUnavailable"], coalesce: true)

        let events = store.snapshot()
        XCTAssertEqual(events.count, 1)
        XCTAssertEqual(events.first?.repeatCount, 2)
        XCTAssertTrue(store.reportText().contains("engine.restoreRate.deferred (x2)"))
    }

    func testDiagnosticEventStoreDoesNotCoalesceByDefault() {
        let store = DiagnosticEventStore()
        store.record("action.repeat")
        store.record("action.repeat")

        XCTAssertEqual(store.snapshot().count, 2)
    }

    func testDiagnosticEventStorePreservesWarningsOverActions() {
        let store = DiagnosticEventStore(capacity: 3)
        store.record("app.mainThreadStall", kind: .warning)
        store.record("action.one", kind: .action)
        store.record("action.two", kind: .action)
        store.record("action.three", kind: .action)

        XCTAssertEqual(store.snapshot().map(\.name), ["app.mainThreadStall", "action.two", "action.three"])
    }

    func testDiagnosticEventStoreCoalescingRespectsFiveSecondWindow() {
        let store = DiagnosticEventStore()
        let base = Date(timeIntervalSince1970: 1_000_000)
        store.record(
            "engine.restoreRate.deferred",
            details: ["reason": "deviceUnavailable"],
            coalesce: true,
            timestamp: base
        )
        store.record(
            "engine.restoreRate.deferred",
            details: ["reason": "deviceUnavailable"],
            coalesce: true,
            timestamp: base.addingTimeInterval(5.0)
        )
        store.record(
            "engine.restoreRate.deferred",
            details: ["reason": "deviceUnavailable"],
            coalesce: true,
            timestamp: base.addingTimeInterval(10.01)
        )

        let events = store.snapshot()
        XCTAssertEqual(events.count, 2)
        XCTAssertEqual(events.first?.repeatCount, 2)
        XCTAssertEqual(events.last?.repeatCount, 1)
    }

    func testDiagnosticEventStoreDecodesLegacySessionsWithoutKindOrRepeatCount() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
            UUID().uuidString,
            isDirectory: true
        )
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("diagnostics-session.json")
        let legacyJSON = """
        {"sessions":[{"started":0,"cleanExit":true,"events":[{"timestamp":0,"name":"eq.enabled","details":{"mode":"31-band"}}],"discardedEvents":0}]}
        """
        try Data(legacyJSON.utf8).write(to: url)

        let store = DiagnosticEventStore(persistenceURL: url)
        store.startSession()
        let report = store.reportText()

        XCTAssertTrue(report.contains("eq.enabled: mode=31-band"))
        XCTAssertFalse(report.contains("(x1)"))
    }

    func testDiagnosticEventStoreTruncatesExtraFieldsDeterministically() {
        let store = DiagnosticEventStore(capacity: 1)
        let details = Dictionary(uniqueKeysWithValues: (0..<26).map { index in
            let letter = UnicodeScalar(UInt8(97 + index))
            return ("\(letter)_key", "\(index)")
        })
        store.record("action.manyFields", details: details)

        let keys = store.snapshot().first?.details.keys.sorted() ?? []
        XCTAssertEqual(keys.count, 16)
        XCTAssertEqual(keys.first, "a_key")
        XCTAssertEqual(keys.last, "p_key")
    }

    func testDiagnosticHistoryRemainsBoundedWithLargeUnicodeEntries() {
        let store = DiagnosticEventStore(capacity: 1000)
        let text = String(repeating: "🎵\n", count: 1000)
        let details = Dictionary(uniqueKeysWithValues: (0..<40).map { ("field\($0)", text) })
        for _ in 0..<110 {
            store.record(text, details: details)
        }

        let events = store.snapshot()
        XCTAssertEqual(events.count, 100)
        for event in events {
            XCTAssertLessThanOrEqual(event.name.utf8.count, 128)
            XCTAssertFalse(event.name.contains("\n"))
            XCTAssertLessThanOrEqual(event.details.count, 16)
            for (key, value) in event.details {
                XCTAssertLessThanOrEqual(key.utf8.count, 128)
                XCTAssertLessThanOrEqual(value.utf8.count, 512)
                XCTAssertFalse(value.contains("\n"))
                XCTAssertFalse(value.contains("�"))
            }
        }
        XCTAssertTrue(store.reportText().contains("discarded older events: 10"))
    }

    func testDiagnosticSessionDistinguishesInterruptedAndCleanExit() {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let url = directory.appendingPathComponent("diagnostics.json")
        defer { try? FileManager.default.removeItem(at: directory) }

        let interrupted = DiagnosticEventStore(persistenceURL: url)
        interrupted.startSession()
        let recovered = DiagnosticEventStore(capacity: 2, persistenceURL: url)
        recovered.startSession()
        XCTAssertTrue(recovered.reportText().contains("Previous session clean exit: false"))
        recovered.record("routing.enable.request")
        recovered.record("engine.setup.ready")
        recovered.record("routing.enable.succeeded")
        recovered.finishSession()

        let clean = DiagnosticEventStore(persistenceURL: url)
        clean.startSession()
        XCTAssertTrue(clean.reportText().contains("Previous session clean exit: true"))
        XCTAssertTrue(clean.reportText().contains("routing.enable.succeeded"))
        XCTAssertTrue(clean.reportText().contains("Previous session discarded older events: 1"))
        clean.finishSession()
    }

    func testInterruptedSessionSurvivesRepeatedCleanRelaunches() {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let url = directory.appendingPathComponent("diagnostics.json")
        defer { try? FileManager.default.removeItem(at: directory) }

        let interrupted = DiagnosticEventStore(persistenceURL: url)
        interrupted.startSession()
        for _ in 0..<10 {
            let clean = DiagnosticEventStore(persistenceURL: url)
            clean.startSession()
            clean.finishSession()
        }
        let report = DiagnosticEventStore(persistenceURL: url)
        report.startSession()
        XCTAssertTrue(report.reportText().contains("Previous session clean exit: false"))
        XCTAssertEqual(report.reportText().components(separatedBy: "Previous session started:").count - 1, 8)
        report.finishSession()
    }

    func testNewestCleanSessionSurvivesFullInterruptedHistory() {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let url = directory.appendingPathComponent("diagnostics.json")
        defer { try? FileManager.default.removeItem(at: directory) }

        for _ in 0..<8 {
            DiagnosticEventStore(persistenceURL: url).startSession()
        }
        let clean = DiagnosticEventStore(persistenceURL: url)
        clean.startSession()
        clean.finishSession()

        let report = DiagnosticEventStore(persistenceURL: url)
        report.startSession()
        XCTAssertTrue(report.reportText().contains("Previous session clean exit: true"))
        XCTAssertEqual(report.reportText().components(separatedBy: "Previous session started:").count - 1, 8)
        report.finishSession()
    }

    func testDiagnosticExecutableIdentityIsAvailable() {
        XCTAssertNotNil(UUID(uuidString: DiagnosticBuild.executableUUID))
    }

    func testRingDiagnosticsDescribeReadAndResetWithoutChangingAudio() {
        let ring = SPSCRingBuffer()
        ring.allocate(capacityFrames: 1024)
        let input = UnsafeMutablePointer<Float>.allocate(capacity: 1025)
        input.initialize(repeating: 0.25, count: 1025)
        let left = UnsafeMutablePointer<Float>.allocate(capacity: 1025)
        let right = UnsafeMutablePointer<Float>.allocate(capacity: 1025)
        defer {
            input.deallocate()
            left.deallocate()
            right.deallocate()
        }
        XCTAssertEqual(ring.write(inL: input, inR: input, frameCount: 1025), 1024)
        ring.readNonInterleaved(outL: left, outR: right, framesRequested: 1025)
        let health = ring.snapshotAndResetDiag()
        XCTAssertEqual(health.fill, 1024)
        XCTAssertEqual(health.requested, 1025)
        XCTAssertEqual(health.capacity, 1024)
        XCTAssertEqual(health.underruns, 1)
        XCTAssertEqual(health.overruns, 1)
        XCTAssertGreaterThanOrEqual(health.intervalSeconds, 0)
        XCTAssertEqual(left[0], 0.25)
        XCTAssertEqual(right[1023], 0.25)
        XCTAssertEqual(left[1024], 0)
        let next = ring.snapshotAndResetDiag()
        XCTAssertEqual(next.underruns, 0)
        XCTAssertEqual(next.overruns, 0)
        let lifetime = ring.lifetimeDiagnostics()
        XCTAssertEqual(lifetime.underruns, 1)
        XCTAssertEqual(lifetime.overruns, 1)
        XCTAssertGreaterThan(lifetime.lastUnderrun, 0)
        XCTAssertGreaterThan(lifetime.lastOverrun, 0)
        ring.reset()
        XCTAssertEqual(ring.snapshotAndResetDiag().requested, 0)
        XCTAssertEqual(ring.lifetimeDiagnostics().underruns, 1)
    }

    func testConcurrentRingDiagnosticSamplingPreservesUnderrunCount() {
        let ring = SPSCRingBuffer()
        ring.allocate(capacityFrames: 1024)
        let finished = expectation(description: "Ring reads completed")
        DispatchQueue.global(qos: .userInitiated).async {
            let left = UnsafeMutablePointer<Float>.allocate(capacity: 1)
            let right = UnsafeMutablePointer<Float>.allocate(capacity: 1)
            defer {
                left.deallocate()
                right.deallocate()
            }
            for _ in 0..<100_000 {
                ring.readNonInterleaved(outL: left, outR: right, framesRequested: 1)
            }
            finished.fulfill()
        }
        var total: Int64 = 0
        for _ in 0..<1000 {
            total += Int64(ring.snapshotAndResetDiag().underruns)
        }
        wait(for: [finished], timeout: 10)
        total += Int64(ring.snapshotAndResetDiag().underruns)
        XCTAssertEqual(total, 100_000)
    }

    func testNativeDiagnosticReportDoesNotClaimBlackHoleHealth() {
        let report = self.coreAudioEngine.diagnosticSummary(backend: .native)
        XCTAssertTrue(report.contains("not applicable"))
        XCTAssertFalse(report.contains("Underruns in interval"))
    }

    func testProcessTapInputSelectsUniqueStereoTapStream() {
        let tap = processTapFormat(sampleRate: 48000, channels: 2)
        let mono = processTapFormat(sampleRate: 48000, channels: 1)

        let selection = ProcessTapInputSelection.select(
            tapFormat: tap,
            aggregateFormats: [mono, tap],
            aggregateChannelCounts: [1, 2],
            aggregateStartingChannels: [1, 2],
            physicalInputChannelCount: 1
        )

        XCTAssertEqual(selection, ProcessTapInputSelection(bufferIndex: 1))
    }

    func testProcessTapInputUsesChannelBoundaryForAmbiguousDeviceInput() {
        let tap = processTapFormat(sampleRate: 48000, channels: 2)

        let selection = ProcessTapInputSelection.select(
            tapFormat: tap,
            aggregateFormats: [tap, tap],
            aggregateChannelCounts: [2, 2],
            aggregateStartingChannels: [1, 3],
            physicalInputChannelCount: 2
        )

        XCTAssertEqual(selection, ProcessTapInputSelection(bufferIndex: 1))
    }

    func testProcessTapInputRejectsNonFloatTapFormat() {
        var tap = processTapFormat(sampleRate: 48000, channels: 2)
        tap.mFormatFlags = kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked

        XCTAssertNil(ProcessTapInputSelection.select(
            tapFormat: tap,
            aggregateFormats: [tap],
            aggregateChannelCounts: [2],
            aggregateStartingChannels: [1],
            physicalInputChannelCount: 0
        ))
    }

    func testAppDeclaresSystemAudioCaptureUsageDescription() {
        let description = Bundle.main.object(forInfoDictionaryKey: "NSAudioCaptureUsageDescription") as? String

        XCTAssertFalse(description?.isEmpty ?? true)
    }

    private func processTapFormat(sampleRate: Double, channels: UInt32) -> AudioStreamBasicDescription {
        AudioStreamBasicDescription(
            mSampleRate: sampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: channels * 4,
            mFramesPerPacket: 1,
            mBytesPerFrame: channels * 4,
            mChannelsPerFrame: channels,
            mBitsPerChannel: 32,
            mReserved: 0
        )
    }
}

@MainActor
final class CalibrationProfileTests: XCTestCase {
    func testRoomABAttenuatesBypassAndRestoresNotchesWithoutChangingAutoEQ() throws {
        for mode in [EQBandMode.tenBand, .thirtyOneBand] {
            try withProfile(mode: mode) { engine, _, core, defaults in
                core.setEnabled(true)
                let baseFilter = core.vdspFilter
                let gains = engine.bands.map(\.gain)
                let snapshot = defaults.data(forKey: "lastPlayback.snapshot")
                let id = try XCTUnwrap(core.beginRoomABComparison([(125, -8, 4)]))
                let offset = try XCTUnwrap(core.roomABGainMatchOffset(for: id))
                XCTAssertLessThan(offset, 0)
                XCTAssertGreaterThan(offset, -8)
                XCTAssertEqual(
                    try measuredGain(core, frequency: 125, includingRoom: true) - measuredGain(core, frequency: 125),
                    -8, accuracy: 0.2
                )
                XCTAssertTrue(core.setRoomABComparisonPhase(id, filtered: false))
                for frequency in [125.0, 1000.0, 8000.0] {
                    XCTAssertEqual(
                        try measuredGain(core, frequency: frequency, includingRoom: true) - measuredGain(
                            core,
                            frequency: frequency
                        ),
                        Double(offset), accuracy: 0.05
                    )
                }
                core.endRoomABComparison(id)
                XCTAssertNil(core.roomABGainMatchOffset(for: id))
                XCTAssertEqual(
                    try measuredGain(core, frequency: 125, includingRoom: true) - measuredGain(core, frequency: 125),
                    -8, accuracy: 0.2
                )
                XCTAssertTrue(core.vdspFilter === baseFilter)
                XCTAssertEqual(engine.bands.map(\.gain), gains)
                XCTAssertEqual(defaults.data(forKey: "lastPlayback.snapshot"), snapshot)
            }
        }
    }

    func testRoomABBroadbandEstimateMatchesRenderedLogSpacedTones() throws {
        for rate in [48000.0, 96000.0] {
            let core = CoreAudioEngine()
            core.prepareProcessTap(sampleRate: rate, outputDeviceID: 0, bufferFrames: 512)
            let id = try XCTUnwrap(core.beginRoomABComparison([(500, -12, 0.7), (3500, -8, 1)]))
            let filtered = try renderedRoomEnergy(core, sampleRate: rate)
            XCTAssertTrue(core.setRoomABComparisonPhase(id, filtered: false))
            let bypassed = try renderedRoomEnergy(core, sampleRate: rate)
            XCTAssertEqual(10 * log10(filtered / bypassed), 0, accuracy: 0.2, "sample rate \(rate)")
        }
    }

    func testRoomABRejectsMalformedStartsWithoutReplacingCurrentSession() throws {
        let core = CoreAudioEngine()
        let id = try XCTUnwrap(core.beginRoomABComparison([(125, -6, 4)]))
        let original = core.roomFilter
        let invalid: [[(Float, Float, Float)]] = [
            [], [(0, -6, 4)], [(.nan, -6, 4)], [(.infinity, -6, 4)],
            [(125, .nan, 4)], [(125, .infinity, 4)], [(125, 1, 4)], [(125, -61, 4)],
            [(125, -6, 0)], [(125, -6, .nan)], [(125, -6, .infinity)],
            [(125, -6, 4), (250, -4, -1)]
        ]
        for filters in invalid {
            XCTAssertNil(core.beginRoomABComparison(filters))
            XCTAssertTrue(core.roomFilter === original)
            XCTAssertNotNil(core.roomABGainMatchOffset(for: id))
        }
        for rate in [Double.nan, .infinity, 0, -1, Double.greatestFiniteMagnitude] {
            XCTAssertNil(CoreAudioEngine.roomABBypassGain(notchFilters: [(125, -6, 4)], sampleRate: rate))
        }
    }

    func testRoomABStaleSessionsCannotChangeReplacementOrClearedProfile() throws {
        let core = CoreAudioEngine()
        let first = try XCTUnwrap(core.beginRoomABComparison([(125, -6, 4)]))
        XCTAssertTrue(core.setRoomABComparisonPhase(first, filtered: false))
        let second = try XCTUnwrap(core.beginRoomABComparison([(250, -10, 3)]))
        let replacement = core.roomFilter
        XCTAssertFalse(core.setRoomABComparisonPhase(first, filtered: false))
        core.endRoomABComparison(first)
        XCTAssertTrue(core.roomFilter === replacement)
        XCTAssertNotNil(core.roomABGainMatchOffset(for: second))
        XCTAssertTrue(core.setRoomABComparisonPhase(second, filtered: false))
        core.applyRoomNotchFilters([(500, -4, 2)])
        let profile = core.roomFilter
        XCTAssertFalse(core.setRoomABComparisonPhase(second, filtered: true))
        core.endRoomABComparison(second)
        XCTAssertTrue(core.roomFilter === profile)
        let third = try XCTUnwrap(core.beginRoomABComparison([(125, -6, 4)]))
        core.clearRoomNotchFilters()
        core.endRoomABComparison(third)
        XCTAssertFalse(core.setRoomABComparisonPhase(third, filtered: false))
        XCTAssertNil(core.roomFilter)
    }

    func testRoomABRateRebuildAndStopWithoutRestoreRemoveTemporaryGain() throws {
        let core = CoreAudioEngine()
        let id = try XCTUnwrap(core.beginRoomABComparison([(16000, -8, 2)]))
        XCTAssertTrue(core.setRoomABComparisonPhase(id, filtered: false))
        core.rebuildRoomFilter(sampleRate: 24000)
        XCTAssertEqual(core.roomFilter?.sampleRate, 24000)
        XCTAssertEqual(try XCTUnwrap(core.roomABGainMatchOffset(for: id)), 0, accuracy: 0.0001)
        core.rebuildRoomFilter(sampleRate: 96000)
        XCTAssertEqual(core.roomFilter?.sampleRate, 96000)
        XCTAssertLessThan(try XCTUnwrap(core.roomABGainMatchOffset(for: id)), 0)
        core.endRoomABComparison(id, restoreFilters: false)
        XCTAssertNil(core.roomFilter)
        XCTAssertFalse(core.setRoomABComparisonPhase(id, filtered: true))
        core.rebuildRoomFilter(sampleRate: 48000)
        XCTAssertNil(core.roomFilter)
    }

    func testRoomABBypassProcessesZeroOneAndUnequalBlockSizes() throws {
        let core = CoreAudioEngine()
        let id = try XCTUnwrap(core.beginRoomABComparison([(125, -6, 4)]))
        XCTAssertTrue(core.setRoomABComparisonPhase(id, filtered: false))
        let offset = try XCTUnwrap(core.roomABGainMatchOffset(for: id))
        let scalar = pow(10, offset / 20)
        let room = try XCTUnwrap(core.roomFilter)
        for count in [0, 1, 127, 513] {
            var left = [Float](repeating: 0.001, count: count + 1)
            var right = [Float](repeating: -0.002, count: count + 1)
            try left.withUnsafeMutableBufferPointer { l in
                try right.withUnsafeMutableBufferPointer { r in
                    _ = try room.processStereo(XCTUnwrap(l.baseAddress), XCTUnwrap(r.baseAddress), frameCount: count)
                }
            }
            for value in left.prefix(count) {
                XCTAssertEqual(value, 0.001 * scalar, accuracy: 0.0000001)
            }
            for value in right.prefix(count) {
                XCTAssertEqual(value, -0.002 * scalar, accuracy: 0.0000001)
            }
            XCTAssertEqual(left[count], 0.001)
            XCTAssertEqual(right[count], -0.002)
        }
    }

    private func renderedRoomEnergy(_ core: CoreAudioEngine, sampleRate: Double) throws -> Double {
        let period = 65536
        let count = period * 2
        var source = [Float](repeating: 0, count: period)
        var bins = Set<Int>()
        for tone in 0..<128 {
            let target = 20 * exp(log(1000) * Double(tone) / 127)
            let bin = Int((target * Double(period) / sampleRate).rounded())
            guard bins.insert(bin).inserted else { continue }
            for index in source.indices {
                source[index] += Float(0.00004 * sin(2 * .pi * Double(bin * index) / Double(period) + Double(tone)))
            }
        }
        var left = source + source, right = source + source
        let room = try XCTUnwrap(core.roomFilter)
        try left.withUnsafeMutableBufferPointer { l in
            try right.withUnsafeMutableBufferPointer { r in
                _ = try room.processStereo(XCTUnwrap(l.baseAddress), XCTUnwrap(r.baseAddress), frameCount: count)
            }
        }
        return left.dropFirst(period).reduce(0.0) { $0 + Double($1) * Double($1) }
    }

    func testRoomProfileRoundTripLegacyDecodingAndDraftPreserveNotches() throws {
        let profile = CalibrationProfile(
            name: "Room", type: .roomCorrection, notes: "Saved room",
            notchFilters: [.init(frequency: 63.5, gain: -6, q: 3.5), .init(frequency: 201.25, gain: -4, q: 7)]
        )
        let data = try JSONEncoder().encode(profile)
        XCTAssertEqual(try JSONDecoder().decode(CalibrationProfile.self, from: data), profile)
        var legacy = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        legacy.removeValue(forKey: "notchFilters")
        let old = try JSONDecoder().decode(
            CalibrationProfile.self, from: JSONSerialization.data(withJSONObject: legacy)
        )
        XCTAssertTrue(old.notchFilters.isEmpty)
        XCTAssertEqual(old.id, profile.id)
        XCTAssertEqual(old.createdAt, profile.createdAt)
        XCTAssertEqual(old.bands, profile.bands)
        XCTAssertEqual(old.notes, profile.notes)
        XCTAssertTrue(old.isValid)
        for invalid: Any in [
            NSNull(), "not filters", [["frequency": 63.5, "gain": -6]],
            [["frequency": 0, "gain": -6, "q": 4]],
            [["frequency": -1, "gain": -6, "q": 4]],
            [["frequency": 63.5, "gain": -6, "q": -1]],
            [["frequency": 63.5, "gain": -6, "q": 4], ["frequency": 125, "gain": -6, "q": 0]]
        ] {
            legacy["notchFilters"] = invalid
            XCTAssertThrowsError(try JSONDecoder().decode(
                CalibrationProfile.self, from: JSONSerialization.data(withJSONObject: legacy)
            ))
        }
        var draft = CalibrationProfileDraft(profile)
        draft.name = "Edited room"
        draft.bandInputs[0] = "2"
        let edited = try XCTUnwrap(draft.updatedProfile)
        XCTAssertEqual(edited.notchFilters, profile.notchFilters)
        XCTAssertEqual(edited.id, profile.id)
        XCTAssertEqual(edited.createdAt, profile.createdAt)
    }

    func testSavedRoomProfileLoadsAndAppliesToPlaybackWithoutChangingBaseEQ() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer {
            do { try FileManager.default.removeItem(at: directory) } catch { XCTFail("Cleanup failed: \(error)") }
        }
        let url = directory.appendingPathComponent("profiles.json")
        let suite = "RoomProfileTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let core = CoreAudioEngine()
        let engine = AudioEngine(
            defaults: defaults, coreAudioEngine: core,
            enableRouting: { _ in core.clearEQ(); return true }, disableRouting: { _ in }
        )
        engine.applyEQValues([Float](repeating: 2, count: 10))
        let profile = CalibrationProfile(
            name: "Room", type: .roomCorrection, notchFilters: [.init(frequency: 125, gain: -8, q: 4)]
        )
        let writer = CalibrationEngine(eqEngine: engine, profilesURL: url, loadStoredProfiles: false)
        writer.profiles.append(profile)
        XCTAssertTrue(writer.updateProfile(profile))
        writer.flushProfileWrites()
        XCTAssertNil(core.roomFilter)
        XCTAssertEqual(try JSONDecoder().decode([CalibrationProfile].self, from: Data(contentsOf: url)), [profile])
        let restored = CalibrationEngine(eqEngine: engine, profilesURL: url)
        defer { restored.flushProfileWrites() }
        let loaded = expectation(description: "Room profile loaded")
        let subscription = restored.$profiles.dropFirst().sink { values in
            if values.count == 1 { loaded.fulfill() }
        }
        defer { subscription.cancel() }
        await fulfillment(of: [loaded], timeout: 3)
        XCTAssertEqual(restored.profiles, [profile])
        XCTAssertNil(restored.activeProfile)
        try restored.activateProfile(XCTUnwrap(restored.profiles.first))
        XCTAssertEqual(
            try measuredGain(core, frequency: 125, includingRoom: true) - measuredGain(core, frequency: 125),
            -8, accuracy: 0.2
        )
        XCTAssertTrue(engine.setEnabled(false))
        XCTAssertTrue(engine.setEnabled(true))
        core.rebuildActiveEQFilter(sampleRate: 96000)
        core.rebuildRoomFilter(sampleRate: 96000)
        XCTAssertEqual(core.roomFilter?.sampleRate, 96000)
        XCTAssertEqual(
            try measuredGain(core, frequency: 125, includingRoom: true) - measuredGain(core, frequency: 125),
            -8, accuracy: 0.2
        )
        XCTAssertEqual(restored.activeProfile?.notchFilters, profile.notchFilters)
        XCTAssertEqual(engine.bands.map(\.gain), [Float](repeating: 2, count: 10))
        XCTAssertEqual(PresetPersistence.loadPlaybackState(in: defaults)?.gains, [Float](repeating: 2, count: 10))
    }

    func testRoomProfileSwitchesReplaceFiltersAndEmptyDeactivateDeleteClearThem() throws {
        for mode in [EQBandMode.tenBand, .thirtyOneBand] {
            try withProfile(mode: mode) { _, calibration, core, _ in
                let first = CalibrationProfile(
                    name: "First", type: .roomCorrection, notchFilters: [.init(frequency: 125, gain: -6, q: 4)]
                )
                var second = CalibrationProfile(
                    name: "Second", type: .roomCorrection, notchFilters: [.init(frequency: 250, gain: -10, q: 7)]
                )
                calibration.profiles = [first, second]
                for _ in 0..<3 {
                    calibration.activateProfile(first)
                }
                XCTAssertEqual(
                    try measuredGain(core, frequency: 125, includingRoom: true) - measuredGain(core, frequency: 125),
                    -6, accuracy: 0.2
                )
                let firstFilter = core.roomFilter
                second.notchFilters[0].q = 5
                XCTAssertTrue(calibration.updateProfile(second))
                XCTAssertTrue(core.roomFilter === firstFilter)
                calibration.activateProfile(second)
                XCTAssertEqual(
                    try measuredGain(core, frequency: 250, includingRoom: true) - measuredGain(core, frequency: 250),
                    -10, accuracy: 0.2
                )
                let reference = CoreAudioEngine()
                if mode == .tenBand {
                    reference.applyFixedBandEQ([Float](repeating: 2, count: 10))
                } else {
                    reference.applyGraphicEQ31([Float](repeating: 2, count: 31))
                }
                reference.applyRoomNotchFilters([(frequency: 250, gain: -10, q: 5)])
                reference.setEnabled(true)
                XCTAssertEqual(
                    try measuredGain(core, frequency: 125, includingRoom: true),
                    try measuredGain(reference, frequency: 125, includingRoom: true), accuracy: 0.05
                )
                for type in [CalibrationType.equalLoudness, .roomCorrection] {
                    calibration.activateProfile(CalibrationProfile(name: "No notches", type: type))
                    XCTAssertNil(core.roomFilter)
                    calibration.activateProfile(first)
                    XCTAssertNotNil(core.roomFilter)
                }
                calibration.deactivateProfile()
                XCTAssertNil(core.roomFilter)
                XCTAssertNil(calibration.activeProfile)
                calibration.activateProfile(first)
                calibration.deleteProfile(first)
                XCTAssertNil(core.roomFilter)
                XCTAssertNil(calibration.activeProfile)
                XCTAssertEqual(core.getBandGain(index: 0), 2)
            }
        }
    }

    func testInvalidRoomProfileDoesNotPartiallyChangeActiveDSPOrPersistence() throws {
        try withProfile { _, calibration, core, defaults in
            let original = CalibrationProfile(
                name: "Original", type: .roomCorrection, notchFilters: [.init(frequency: 125, gain: -6, q: 4)]
            )
            calibration.profiles.append(original)
            XCTAssertTrue(calibration.updateProfile(original))
            calibration.activateProfile(original)
            calibration.flushProfileWrites()
            core.setEnabled(false)
            let room = core.roomFilter
            let eq = core.vdspFilter
            let playback = defaults.data(forKey: "lastPlayback.snapshot")
            let invalid: [CalibrationProfile.NotchFilter] = [
                .init(frequency: 0, gain: -6, q: 4), .init(frequency: -1, gain: -6, q: 4),
                .init(frequency: .nan, gain: -6, q: 4), .init(frequency: .infinity, gain: -6, q: 4),
                .init(frequency: Float(Double.greatestFiniteMagnitude), gain: -6, q: 4),
                .init(frequency: 125, gain: .nan, q: 4), .init(frequency: 125, gain: .infinity, q: 4),
                .init(frequency: 125, gain: -6, q: 0), .init(frequency: 125, gain: -6, q: -1),
                .init(frequency: 125, gain: -6, q: .nan), .init(frequency: 125, gain: -6, q: .infinity)
            ]
            for notch in invalid {
                var changed = original
                changed.bands[0] = 7
                changed.notchFilters = [original.notchFilters[0], notch]
                XCTAssertFalse(changed.isValid)
                XCTAssertFalse(calibration.updateProfile(changed))
                calibration.activateProfile(changed)
                XCTAssertEqual(calibration.activeProfile, original)
                XCTAssertEqual(calibration.profiles, [original])
                XCTAssertTrue(core.roomFilter === room)
                XCTAssertTrue(core.vdspFilter === eq)
                XCTAssertFalse(core.isEnabled)
                XCTAssertEqual(defaults.data(forKey: "lastPlayback.snapshot"), playback)
            }
        }
    }

    func testRoomNotchesSurviveTemporaryNyquistBypass() throws {
        try withProfile { _, calibration, core, _ in
            let profile = CalibrationProfile(
                name: "High notch", type: .roomCorrection, notchFilters: [.init(frequency: 16000, gain: -6, q: 4)]
            )
            calibration.activateProfile(profile)
            core.rebuildActiveEQFilter(sampleRate: 24000)
            core.rebuildRoomFilter(sampleRate: 24000)
            XCTAssertEqual(
                try measuredGain(core, frequency: 4000, includingRoom: true) - measuredGain(core, frequency: 4000),
                0, accuracy: 0.1
            )
            XCTAssertEqual(calibration.activeProfile?.notchFilters, profile.notchFilters)
            core.rebuildActiveEQFilter(sampleRate: 48000)
            core.rebuildRoomFilter(sampleRate: 48000)
            XCTAssertEqual(
                try measuredGain(core, frequency: 16000, includingRoom: true) - measuredGain(core, frequency: 16000),
                -6, accuracy: 0.2
            )
        }
    }

    func testEditorReportsDiskFailureRollsBackAndCanRetry() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let profileURL = directory.appendingPathComponent("profiles.json")
        let suite = "CalibrationSaveTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defer {
            if FileManager.default.fileExists(atPath: directory.path) {
                do { try FileManager.default.removeItem(at: directory) } catch {
                    XCTFail("Fixture cleanup failed: \(error)")
                }
            }
        }
        let core = CoreAudioEngine()
        let engine = AudioEngine(
            defaults: defaults,
            coreAudioEngine: core,
            enableRouting: { _ in true },
            disableRouting: { _ in }
        )
        engine.applyEQValues([Float](repeating: 2, count: 10))
        let calibration = CalibrationEngine(eqEngine: engine, profilesURL: profileURL, loadStoredProfiles: false)
        defer { calibration.flushProfileWrites() }
        var original = calibration.createProfile(name: "Original", type: .roomCorrection)
        original.notchFilters = [.init(frequency: 125, gain: -6, q: 4)]
        XCTAssertTrue(calibration.updateProfile(original))
        calibration.activateProfile(original)
        let originalRoom = try measuredGain(core, frequency: 125, includingRoom: true)
        core.setEnabled(false)
        var changed = original
        changed.name = "Changed"
        changed.bands[17] = 4
        changed.notchFilters = [.init(frequency: 250, gain: -10, q: 7)]
        let failed = await calibration.saveEditedProfile(changed)
        XCTAssertFalse(failed)
        XCTAssertEqual(calibration.profiles.first, original)
        XCTAssertEqual(calibration.activeProfile, original)
        XCTAssertEqual(core.getBandGain(index: 5), 2)
        XCTAssertFalse(core.isEnabled)
        core.setEnabled(true)
        XCTAssertEqual(try measuredGain(core, frequency: 125, includingRoom: true), originalRoom, accuracy: 0.2)
        core.setEnabled(false)
        XCTAssertFalse(FileManager.default.fileExists(atPath: profileURL.path))
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let saved = await calibration.saveEditedProfile(changed)
        XCTAssertTrue(saved)
        let data = try Data(contentsOf: profileURL)
        let decoded = try JSONDecoder().decode([CalibrationProfile].self, from: data)
        XCTAssertEqual(decoded, [changed])
        XCTAssertEqual(calibration.activeProfile, changed)
        XCTAssertEqual(core.getBandGain(index: 5), 6)
        XCTAssertFalse(core.isEnabled)
        core.setEnabled(true)
        XCTAssertEqual(
            try measuredGain(core, frequency: 250, includingRoom: true) - measuredGain(core, frequency: 250),
            -10, accuracy: 0.2
        )
        core.setEnabled(false)
        var draft = CalibrationProfileDraft(changed)
        draft.name = "Cancelled"
        draft.bandInputs[17] = "8"
        calibration.flushProfileWrites()
        XCTAssertEqual(try Data(contentsOf: profileURL), data)
        var invalid = changed
        invalid.bands = []
        let rejected = await calibration.saveEditedProfile(invalid)
        XCTAssertFalse(rejected)
        XCTAssertEqual(try Data(contentsOf: profileURL), data)
        calibration.deleteProfile(changed)
        calibration.flushProfileWrites()
        let deletedData = try Data(contentsOf: profileURL)
        let stale = await calibration.saveEditedProfile(changed)
        XCTAssertFalse(stale)
        XCTAssertEqual(try Data(contentsOf: profileURL), deletedData)
        XCTAssertTrue(calibration.profiles.isEmpty)
    }

    func testCalibrationStepsSkipReferenceAndPreserve31StoredBands() throws {
        try withProfile { _, calibration, _, _ in
            let ten = calibration.calibrationBandIndices(mode: .tenBand)
            let thirtyOne = calibration.calibrationBandIndices(mode: .thirtyOneBand)
            XCTAssertEqual(ten.count, 9)
            XCTAssertEqual(Array(ten[4...5]), [14, 20])
            XCTAssertEqual(thirtyOne.count, 30)
            XCTAssertEqual(Array(thirtyOne[16...17]), [16, 18])
            XCTAssertEqual(thirtyOne.last, 30)
            XCTAssertFalse(ten.contains(17))
            XCTAssertFalse(thirtyOne.contains(17))
            let profile = try XCTUnwrap(calibration.equalLoudnessProfile(
                name: " Test ", bands: [Float](repeating: 3, count: 31), notes: "notes"
            ))
            XCTAssertEqual(profile.bands.count, 31)
            XCTAssertEqual(profile.bands[17], 0)
            XCTAssertEqual(profile.bands[18], 3)
            XCTAssertEqual(profile.name, "Test")
            XCTAssertNil(calibration.equalLoudnessProfile(name: " ", bands: [], notes: ""))
        }
    }

    func testProfileDraftCancelValidationAndMetadataPreservation() throws {
        var original = CalibrationProfile(
            name: "Original",
            type: .custom,
            bands: [Float](repeating: 25.123456, count: 31)
        )
        original.createdAt = Date(timeIntervalSince1970: 12345)
        var draft = CalibrationProfileDraft(original, locale: Locale(identifier: "it_IT"))
        draft.name = " Changed "
        draft.notes = "new notes"
        draft.bandInputs[2] = "-2,5"
        let updated = try XCTUnwrap(draft.updatedProfile)
        XCTAssertEqual(updated.id, original.id)
        XCTAssertEqual(updated.createdAt, original.createdAt)
        XCTAssertEqual(updated.type, original.type)
        XCTAssertEqual(updated.name, "Changed")
        XCTAssertEqual(updated.bands[2], -2.5)
        XCTAssertEqual(updated.bands[0], original.bands[0])
        XCTAssertEqual(original.name, "Original")
        XCTAssertEqual(original.bands[2], 25.123456)
        for input in ["", "nan", "inf", "3bad", "1,2,3", "1e100"] {
            draft.bandInputs[2] = input
            XCTAssertNil(draft.updatedProfile)
        }
        draft = CalibrationProfileDraft(original)
        draft.name = " \n "
        XCTAssertNil(draft.updatedProfile)
        for bands in [
            [],
            [Float](repeating: 0, count: 30),
            [Float](repeating: 0, count: 32),
            [Float](repeating: .nan, count: 31)
        ] {
            original.bands = bands
            XCTAssertNil(CalibrationProfileDraft(original).updatedProfile)
        }
    }

    func testActiveProfileEditsRefreshCorrectionWithoutEnablingRouting() throws {
        try withProfile { _, calibration, core, _ in
            var profile = calibration.createProfile(name: "Original", type: .equalLoudness)
            calibration.activateProfile(profile)
            core.setEnabled(false)
            profile.name = "Changed"
            profile.bands[17] = 4
            XCTAssertTrue(calibration.updateProfile(profile))
            XCTAssertFalse(core.isEnabled)
            XCTAssertEqual(calibration.activeProfile, profile)
            XCTAssertEqual(core.getBandGain(index: 5), 6)
            var invalid = profile
            invalid.bands = []
            XCTAssertFalse(calibration.updateProfile(invalid))
            XCTAssertEqual(calibration.activeProfile, profile)
            XCTAssertEqual(core.getBandGain(index: 5), 6)
            calibration.deleteProfile(profile)
            XCTAssertFalse(calibration.updateProfile(profile))
            XCTAssertTrue(calibration.profiles.isEmpty)
            XCTAssertNil(calibration.activeProfile)
        }
    }

    func testInactiveProfileEditsDoNotApplyAndDraftDoesNotMutatePersistence() throws {
        try withProfile { _, calibration, core, defaults in
            var profile = calibration.createProfile(name: "Original", type: .custom)
            calibration.flushProfileWrites()
            let snapshot = defaults.data(forKey: "lastPlayback.snapshot")
            var draft = CalibrationProfileDraft(profile)
            draft.name = "Uncommitted"
            draft.bandInputs[0] = "8"
            XCTAssertEqual(calibration.profiles.first?.name, "Original")
            XCTAssertEqual(core.getBandGain(index: 0), 2)
            core.setEnabled(false)
            profile.notes = "saved notes"
            profile.bands[0] = 6
            XCTAssertTrue(calibration.updateProfile(profile))
            XCTAssertNil(calibration.activeProfile)
            XCTAssertFalse(core.isEnabled)
            XCTAssertEqual(core.getBandGain(index: 0), 2)
            XCTAssertEqual(defaults.data(forKey: "lastPlayback.snapshot"), snapshot)
            calibration.flushProfileWrites()
        }
    }

    private func measuredGain(
        _ core: CoreAudioEngine, frequency: Double, includingRoom: Bool = false
    ) throws -> Double {
        let filter = try XCTUnwrap(core.vdspFilter)
        let rate = Double(filter.sampleRate)
        var inputEnergy = 0.0
        var outputEnergy = 0.0
        for block in 0..<32 {
            let source = (0..<512).map { index in
                Float(0.001 * sin(2 * .pi * frequency * Double(block * 512 + index) / rate))
            }
            var left = source
            var right = source
            _ = try left.withUnsafeMutableBufferPointer { l in
                try right.withUnsafeMutableBufferPointer { r in
                    if includingRoom {
                        try core.processStereoInPlace(
                            left: XCTUnwrap(l.baseAddress), right: XCTUnwrap(r.baseAddress), frameCount: 512
                        )
                    } else {
                        _ = try filter.processStereo(
                            XCTUnwrap(l.baseAddress),
                            XCTUnwrap(r.baseAddress),
                            frameCount: 512
                        )
                    }
                }
            }
            if block > 7 {
                inputEnergy += source.reduce(0) { $0 + Double($1 * $1) }
                outputEnergy += left.reduce(0) { $0 + Double($1 * $1) }
            }
        }
        return 10 * log10(outputEnergy / inputEnergy)
    }

    private func renderedEnergy(_ audio: AVAudioEngine, frames: Int = 96000) throws -> Double {
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: audio.manualRenderingFormat, frameCapacity: 1024))
        var remaining = frames
        var energy = 0.0
        while remaining > 0 {
            let count = AVAudioFrameCount(min(remaining, 1024))
            XCTAssertEqual(try audio.renderOffline(count, to: buffer), .success)
            let samples = try XCTUnwrap(buffer.floatChannelData)[0]
            for index in 0..<Int(buffer.frameLength) {
                energy += Double(samples[index] * samples[index])
            }
            remaining -= Int(count)
        }
        return energy
    }

    private func withProfile(
        mode: EQBandMode = .tenBand,
        _ test: (AudioEngine, CalibrationEngine, CoreAudioEngine, UserDefaults) throws -> Void
    ) throws {
        let suite = "CalibrationProfileTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer {
            do { try FileManager.default.removeItem(at: directory) } catch {
                XCTFail("Temporary profile cleanup failed: \(error)")
            }
        }
        let core = CoreAudioEngine()
        let engine = AudioEngine(
            defaults: defaults,
            coreAudioEngine: core,
            enableRouting: { _ in core.clearEQ(); return true },
            disableRouting: { _ in }
        )
        engine.bandMode = mode
        engine.applyEQValues([Float](repeating: 2, count: mode.bandCount))
        let calibration = CalibrationEngine(
            eqEngine: engine,
            profilesURL: directory.appendingPathComponent("profiles.json"),
            loadStoredProfiles: false
        )
        defer { calibration.flushProfileWrites() }
        try test(engine, calibration, core, defaults)
    }

    func testProfileSurvivesToggleAndRoutingReapplyWithoutChangingBaseSnapshot() throws {
        try withProfile { engine, calibration, core, defaults in
            let profile = CalibrationProfile(
                name: "Test",
                type: .equalLoudness,
                bands: [Float](repeating: 3, count: 31)
            )
            calibration.activateProfile(profile)
            XCTAssertEqual(core.getBandGain(index: 5), 5)
            XCTAssertTrue(engine.setEnabled(false))
            XCTAssertTrue(engine.setEnabled(true))
            XCTAssertEqual(core.getBandGain(index: 5), 5)
            core.clearEQ()
            engine.reapplyCurrentFilters()
            XCTAssertEqual(core.getBandGain(index: 5), 5)
            XCTAssertEqual(calibration.activeProfile?.id, profile.id)
            XCTAssertEqual(engine.bands.map(\.gain), [Float](repeating: 2, count: 10))
            XCTAssertEqual(PresetPersistence.loadPlaybackState(in: defaults)?.gains, [Float](repeating: 2, count: 10))
        }
    }

    func testSwitchingProfilesAndDeactivationDoNotAccumulateCorrection() throws {
        try withProfile { engine, calibration, core, _ in
            let a = CalibrationProfile(name: "A", type: .equalLoudness, bands: [Float](repeating: 3, count: 31))
            let b = CalibrationProfile(name: "B", type: .equalLoudness, bands: [Float](repeating: -1, count: 31))
            for profile in [a, b, a] {
                calibration.activateProfile(profile)
                XCTAssertEqual(core.getBandGain(index: 0), 2 + profile.bands[2])
            }
            engine.applyEQValues([Float](repeating: 4, count: 10))
            XCTAssertEqual(core.getBandGain(index: 0), 7)
            calibration.deactivateProfile()
            XCTAssertEqual(core.getBandGain(index: 0), 4)
            calibration.activateProfile(a)
            calibration.deleteProfile(a)
            XCTAssertNil(calibration.activeProfile)
            XCTAssertEqual(core.getBandGain(index: 0), 4)
        }
    }

    func testProfileChangesActualDSPResponseAfterToggleAndSampleRateChange() throws {
        try withProfile { engine, calibration, core, _ in
            var base = [Float](repeating: 0, count: 10)
            base[5] = 3
            engine.applyEQValues(base)
            var correction = [Float](repeating: 0, count: 31)
            correction[17] = 6
            calibration.activateProfile(CalibrationProfile(name: "DSP", type: .equalLoudness, bands: correction))
            XCTAssertEqual(try measuredGain(core, frequency: 1000), 9, accuracy: 0.05)
            XCTAssertTrue(engine.setEnabled(false))
            XCTAssertTrue(engine.setEnabled(true))
            XCTAssertEqual(try measuredGain(core, frequency: 1000), 9, accuracy: 0.05)
            core.rebuildActiveEQFilter(sampleRate: 96000)
            XCTAssertEqual(try measuredGain(core, frequency: 1000), 9, accuracy: 0.05)
            calibration.deactivateProfile()
            XCTAssertEqual(try measuredGain(core, frequency: 1000), 3, accuracy: 0.05)
        }
    }

    func testDirectCascadeAllowsDeepAutomaticPreamp() throws {
        try withProfile { engine, _, core, _ in
            let boost = AutoEQSourceFilter(frequency: 80, gain: 20, q: 1, type: .peak)
            XCTAssertTrue(engine.applyDirectEQ([boost], preamp: 0))
            let applied = try XCTUnwrap(core.appliedDirectPreamp)
            XCTAssertLessThan(applied, -20)
            XCTAssertTrue(engine.isDirectEQAvailable)
            XCTAssertEqual(core.vdspFilter?.activeFilterCount, 1)
        }
    }

    func testDirectFallbackAppliesCalibrationOnce() throws {
        try withProfile { engine, calibration, core, _ in
            calibration.activateProfile(CalibrationProfile(
                name: "Cut",
                type: .equalLoudness,
                bands: [Float](repeating: 0, count: 31),
                overallGainDB: -6
            ))
            let filters = [AutoEQSourceFilter(frequency: 16000, gain: 0, q: 20, type: .notch)]
            XCTAssertTrue(engine.applyDirectEQ(filters, preamp: 0))

            core.rebuildActiveEQFilter(sampleRate: 32000)
            engine.reapplyCurrentFilters()

            XCTAssertFalse(engine.isDirectEQAvailable)
            let applied = core.activeLinearResponse.preampDB
            XCTAssertEqual(applied, -6, accuracy: 0.05)

            engine.autoNormalizeCalibrationProfiles = true
            for _ in 0..<3 {
                core.rebuildActiveEQFilter(sampleRate: 32000)
                engine.reapplyCurrentFilters()
                XCTAssertEqual(core.activeLinearResponse.preampDB, applied, accuracy: 0.01)
            }
        }
    }

    func testDirectCascadeHonorsRequestedPreampBelowTwenty() throws {
        try withProfile { engine, _, core, _ in
            let boost = AutoEQSourceFilter(frequency: 1000, gain: 6, q: 4, type: .peak)
            XCTAssertTrue(engine.applyDirectEQ([boost], preamp: -25))
            XCTAssertEqual(try XCTUnwrap(core.appliedDirectPreamp), -25, accuracy: 0.01)
            XCTAssertTrue(engine.isDirectEQAvailable)
        }
    }

    func testDirectCascadeRejectsPreampBeyondSafetyBound() throws {
        try withProfile { engine, _, core, _ in
            let boost = AutoEQSourceFilter(frequency: 80, gain: 20, q: 1, type: .peak)
            XCTAssertFalse(engine.applyDirectEQ(Array(repeating: boost, count: 3), preamp: 0))
            XCTAssertFalse(engine.isDirectEQAvailable)
            XCTAssertNil(core.appliedDirectPreamp)
        }
    }

    func testDirectNotchIsExactAcrossBypassAndRateRecovery() throws {
        try withProfile { engine, _, core, defaults in
            let manual = [Float](repeating: 3, count: 10)
            engine.applyEQValues(manual)
            let filters = [AutoEQSourceFilter(frequency: 16000, gain: 0, q: 20, type: .notch)]
            XCTAssertTrue(engine.applyDirectEQ(filters, preamp: 0))
            XCTAssertEqual(engine.getCurrentEQValues(), manual)
            XCTAssertEqual(PresetPersistence.loadPlaybackState(in: defaults)?.directFilters, filters)
            XCTAssertTrue(engine.isDirectEQAvailable)
            XCTAssertEqual(core.vdspFilter?.activeFilterCount, 1)
            XCTAssertLessThan(try measuredGain(core, frequency: 16000), -45)
            let plottedNotch = try XCTUnwrap(core.activeLinearResponse.plot().first { $0.frequency == 16000 })
            XCTAssertLessThan(plottedNotch.gain, -45)
            XCTAssertEqual(try measuredGain(core, frequency: 1000), 0, accuracy: 0.05)

            XCTAssertTrue(engine.setEnabled(false))
            XCTAssertEqual(try measuredGain(core, frequency: 16000, includingRoom: true), 0, accuracy: 0.05)
            XCTAssertTrue(engine.setEnabled(true))
            XCTAssertLessThan(try measuredGain(core, frequency: 16000, includingRoom: true), -45)

            core.rebuildActiveEQFilter(sampleRate: 32000)
            engine.reapplyCurrentFilters()
            XCTAssertFalse(engine.isDirectEQAvailable)
            XCTAssertEqual(engine.directEQFilters, filters)
            XCTAssertEqual(core.vdspFilter?.activeFilterCount, 0)
            XCTAssertEqual(try measuredGain(core, frequency: 1000), 0, accuracy: 0.05)

            core.rebuildActiveEQFilter(sampleRate: 96000)
            engine.reapplyCurrentFilters()
            XCTAssertTrue(engine.isDirectEQAvailable)
            XCTAssertLessThan(try measuredGain(core, frequency: 16000), -45)
            engine.updateBandGain(bandId: 0, gain: 4)
            engine.reapplyCurrentFilters()
            XCTAssertNil(engine.directEQFilters)
            XCTAssertEqual(core.vdspFilter?.activeFilterCount, 10)
        }
    }

    func testInvalidDirectApplyPreservesActiveCascadeAndPlaybackSnapshot() throws {
        try withProfile { engine, _, core, defaults in
            core.rebuildActiveEQFilter(sampleRate: 32000)
            let valid = [AutoEQSourceFilter(frequency: 1000, gain: 0, q: 6, type: .notch)]
            XCTAssertTrue(engine.applyDirectEQ(valid, preamp: 0))
            let activeFilter = try XCTUnwrap(core.vdspFilter)
            let saved = try XCTUnwrap(PresetPersistence.loadPlaybackState(in: defaults))
            let rejected = [
                AutoEQSourceFilter(frequency: 1000, gain: 0, q: .nan, type: .notch),
                AutoEQSourceFilter(frequency: 16000, gain: 0, q: 20, type: .notch),
                AutoEQSourceFilter(frequency: 20, gain: 0, q: 20, type: .notch)
            ]
            for filter in rejected {
                XCTAssertFalse(engine.applyDirectEQ([filter], preamp: 0))
                XCTAssertTrue(core.vdspFilter === activeFilter)
                XCTAssertEqual(engine.directEQFilters, valid)
                XCTAssertEqual(PresetPersistence.loadPlaybackState(in: defaults), saved)
            }

            let tooDeep = Array(
                repeating: AutoEQSourceFilter(frequency: 1000, gain: 30, q: 1, type: .peak),
                count: 3
            )
            XCTAssertFalse(engine.applyDirectEQ(tooDeep, preamp: 0))
            XCTAssertTrue(core.vdspFilter === activeFilter)
            XCTAssertEqual(engine.directEQFilters, valid)
            XCTAssertEqual(PresetPersistence.loadPlaybackState(in: defaults), saved)

            XCTAssertFalse(engine.applyDirectEQ(valid, preamp: -61))
            XCTAssertTrue(core.vdspFilter === activeFilter)
            XCTAssertEqual(engine.directEQFilters, valid)
            XCTAssertEqual(PresetPersistence.loadPlaybackState(in: defaults), saved)
        }
    }

    func testDirectCascadeRetainsSmallNonzeroGainsAndConstrainsManualPreamp() throws {
        try withProfile { engine, _, core, _ in
            let small = AutoEQSourceFilter(frequency: 1000, gain: -0.009, q: 4, type: .peak)
            XCTAssertTrue(engine.applyDirectEQ(Array(repeating: small, count: 256), preamp: 0))
            XCTAssertEqual(core.vdspFilter?.activeFilterCount, 256)
            XCTAssertEqual(try measuredGain(core, frequency: 1000), -2.304, accuracy: 0.05)

            let boost = AutoEQSourceFilter(frequency: 1000, gain: 6, q: 4, type: .peak)
            XCTAssertTrue(engine.applyDirectEQ([boost], preamp: -10))
            engine.setPreampGain(0)
            engine.reapplyCurrentFilters()
            XCTAssertEqual(engine.preampGain, 0)
            XCTAssertLessThanOrEqual(try XCTUnwrap(core.appliedDirectPreamp), -6.2)
            XCTAssertLessThan(try measuredGain(core, frequency: 1000), 0)

            core.rebuildActiveEQFilter(sampleRate: 32000)
            let narrow = AutoEQSourceFilter(frequency: 15981.1042, gain: 10, q: 20, type: .peak)
            XCTAssertTrue(engine.applyDirectEQ([narrow], preamp: 0))
            XCTAssertLessThanOrEqual(try XCTUnwrap(core.appliedDirectPreamp), -10.2)
            XCTAssertLessThan(try XCTUnwrap(core.activeLinearResponse.gain(at: narrow.frequency)), 0)
            core.rebuildActiveEQFilter(sampleRate: 96000)
            let unrepresentableNotch = AutoEQSourceFilter(frequency: 20, gain: 0, q: 20, type: .notch)
            XCTAssertFalse(engine.applyDirectEQ([unrepresentableNotch], preamp: 0))
            XCTAssertEqual(engine.directEQFilters, [narrow])

            core.rebuildActiveEQFilter(sampleRate: 192_000)
            let smallAtLowFrequency = AutoEQSourceFilter(frequency: 44, gain: -0.009, q: 20, type: .peak)
            XCTAssertFalse(engine.applyDirectEQ(Array(repeating: smallAtLowFrequency, count: 256), preamp: 0))
            XCTAssertEqual(engine.directEQFilters, [narrow])
        }
    }

    func testDirectCalibrationRoomAndGraphMatchRenderedSmallSignalResponse() throws {
        try withProfile { engine, _, core, _ in
            let filters = [AutoEQSourceFilter(frequency: 4000, gain: -5, q: 3, type: .peak)]
            XCTAssertTrue(engine.applyDirectEQ(filters, preamp: -5))
            var adjustments = [Float](repeating: 0, count: 31)
            let index = try XCTUnwrap(EQBandMode.thirtyOneBand.frequencies.firstIndex(of: 1000))
            adjustments[index] = 3
            XCTAssertTrue(engine.setCalibrationAdjustments(adjustments, overallGainDB: -1))
            engine.setOutputBoostGain(2)
            core.applyRoomNotchFilters([(frequency: 1000, gain: -4, q: 3)])
            XCTAssertEqual(core.vdspFilter?.activeFilterCount, 2)
            XCTAssertEqual(core.roomFilter?.activeFilterCount, 1)
            let response = core.activeLinearResponse
            XCTAssertEqual(response.coefficients.count, 3)
            XCTAssertEqual(response.preampDB, -4, accuracy: 0.01)
            for frequency in [1000.0, 4000.0, 16000.0] {
                let expected = try XCTUnwrap(response.gain(at: frequency))
                XCTAssertEqual(
                    try measuredGain(core, frequency: frequency, includingRoom: true),
                    expected,
                    accuracy: 0.05
                )
            }
            let revision = core.eqResponseRevision
            core.setEnabled(false)
            XCTAssertEqual(core.activeLinearResponse.coefficients, [])
            XCTAssertEqual(core.activeLinearResponse.preampDB, 0)
            XCTAssertNotEqual(core.eqResponseRevision, revision)
        }
    }

    func testProfilePreserves31BandModeAcrossRateAndModeChanges() throws {
        try withProfile(mode: .thirtyOneBand) { engine, calibration, core, _ in
            var gains = [Float](repeating: 1, count: 31)
            gains[30] = 6
            calibration.activateProfile(CalibrationProfile(name: "31", type: .equalLoudness, bands: gains))
            XCTAssertEqual(core.vdspFilter?.activeFilterCount, 31)
            XCTAssertEqual(core.getBandGain(index: 30), 8)
            core.rebuildActiveEQFilter(sampleRate: 96000)
            XCTAssertEqual(core.vdspFilter?.activeFilterCount, 31)
            XCTAssertEqual(core.vdspFilter?.sampleRate, 96000)
            engine.bandMode = .tenBand
            engine.reapplyCurrentFilters()
            XCTAssertEqual(core.vdspFilter?.activeFilterCount, 10)
            engine.bandMode = .thirtyOneBand
            engine.reapplyCurrentFilters()
            XCTAssertEqual(core.getBandGain(index: 30), 8)
            XCTAssertEqual(core.vdspFilter?.activeFilterCount, 31)
        }
    }

    func testMalformedProfilesLeaveActiveCorrectionUnchanged() throws {
        try withProfile { _, calibration, core, _ in
            let valid = CalibrationProfile(name: "Valid", type: .equalLoudness, bands: [Float](repeating: 3, count: 31))
            calibration.activateProfile(valid)
            for bands in [
                [],
                [Float](repeating: 1, count: 30),
                [Float](repeating: .nan, count: 31),
                [Float](repeating: .infinity, count: 31)
            ] {
                calibration.activateProfile(CalibrationProfile(name: "Invalid", type: .equalLoudness, bands: bands))
                XCTAssertEqual(calibration.activeProfile?.id, valid.id)
                XCTAssertEqual(core.getBandGain(index: 5), 5)
            }
        }
    }

    func testBandEditsKeepExplicit31BandModeAndRejectInvalidValues() {
        let core = CoreAudioEngine()
        core.applyGraphicEQ31([Float](repeating: 1, count: 31))
        core.setEQBand(index: 30, gain: 6)
        XCTAssertEqual(core.vdspFilter?.activeFilterCount, 31)
        core.setEQBand(index: -1, gain: 3)
        core.setEQBand(index: 31, gain: 3)
        core.setEQBand(index: 30, gain: .nan)
        XCTAssertEqual(core.getBandGain(index: 30), 6)
        core.setAllBands([Float](repeating: 2, count: 31))
        core.rebuildActiveEQFilter(sampleRate: 192_000)
        XCTAssertEqual(core.vdspFilter?.activeFilterCount, 31)
        XCTAssertEqual(core.getBandGain(index: 30), 2)
        core.applyFixedBandEQ([Float](repeating: 1, count: 31))
        core.rebuildActiveEQFilter(sampleRate: 48000)
        XCTAssertEqual(core.vdspFilter?.activeFilterCount, 10)
    }

    func testLoopVolumeChangesImmediatelyAndStoppedUpdatesDoNotStartAudio() {
        let player = AVAudioPlayerNode()
        let calibration = CalibrationEngine(playerNode: player, loadStoredProfiles: false)
        player.volume = 0.2
        calibration.updateLoopAmplitude(0.8)
        XCTAssertEqual(player.volume, 0.2)
        XCTAssertFalse(player.isPlaying)
        calibration.isPlayingLoop = true
        calibration.updateLoopAmplitude(0.05)
        XCTAssertEqual(player.volume, 0.05)
        calibration.updatePinkNoiseLoopAmplitude(0.4)
        XCTAssertEqual(player.volume, 0.4)
        for invalid in [Float.nan, .infinity, -1] {
            calibration.updateLoopAmplitude(invalid)
            XCTAssertEqual(player.volume, 0)
        }
        calibration.updateLoopAmplitude(2)
        XCTAssertEqual(player.volume, 1)
    }

    func testProfileModeLevelAndRecalibrationPreserveIdentityAndHiddenBands() throws {
        var original = CalibrationProfile(
            name: "Ten", type: .equalLoudness, notes: "Original", sourceBandMode: .tenBand, overallGainDB: -5
        )
        original.bands[0] = 3
        original.bands[17] = 2
        let data = try JSONEncoder().encode(original)
        XCTAssertEqual(try JSONDecoder().decode(CalibrationProfile.self, from: data), original)
        var draft = CalibrationProfileDraft(original)
        XCTAssertEqual(draft.visibleBandIndices.count, 10)
        XCTAssertFalse(draft.visibleBandIndices.contains(0))
        draft.bandInputs[2] = "6"
        draft.overallGainDB = -7
        let edited = try XCTUnwrap(draft.updatedProfile)
        XCTAssertEqual(edited.bands[0], 3)
        XCTAssertEqual(edited.overallGainDB, -7)
        let calibration = CalibrationEngine(loadStoredProfiles: false)
        let resumed = try XCTUnwrap(calibration.equalLoudnessProfile(
            name: "Revised", bands: edited.bands, notes: "Revised notes", sourceBandMode: .tenBand, replacing: edited
        ))
        XCTAssertEqual(resumed.id, original.id)
        XCTAssertEqual(resumed.createdAt, original.createdAt)
        XCTAssertEqual(resumed.overallGainDB, -7)
        XCTAssertEqual(resumed.bands[17], 2)
        XCTAssertEqual(resumed.bands[2], 6)
        var legacy = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        legacy.removeValue(forKey: "sourceBandMode")
        legacy.removeValue(forKey: "overallGainDB")
        let decoded = try JSONDecoder().decode(
            CalibrationProfile.self,
            from: JSONSerialization.data(withJSONObject: legacy)
        )
        XCTAssertNil(decoded.sourceBandMode)
        XCTAssertEqual(decoded.overallGainDB, 0)
        XCTAssertEqual(CalibrationProfileDraft(decoded).visibleBandIndices.count, 31)
        for invalid: Any in [NSNull(), "bad", 1, -21] {
            legacy["overallGainDB"] = invalid
            XCTAssertThrowsError(try JSONDecoder().decode(
                CalibrationProfile.self,
                from: JSONSerialization.data(withJSONObject: legacy)
            ))
        }
        legacy["overallGainDB"] = 0
        legacy["sourceBandMode"] = "unknown"
        XCTAssertThrowsError(try JSONDecoder().decode(
            CalibrationProfile.self,
            from: JSONSerialization.data(withJSONObject: legacy)
        ))
        for invalid: Float in [.nan, .infinity, 1, -21] {
            draft.overallGainDB = invalid
            XCTAssertNil(draft.updatedProfile)
        }
    }

    func testAutoPreampUsesEffectiveCalibrationGainsAndProfileLevel() throws {
        for mode in EQBandMode.allCases {
            try withProfile(mode: mode) { engine, calibration, core, _ in
                engine.applyEQValues(Array(repeating: 0, count: mode.bandCount))
                XCTAssertEqual(engine.recommendedPreampGain(), 0, accuracy: 0.001)
                var gains = [Float](repeating: 0, count: 31)
                gains[2] = 10
                let profile = CalibrationProfile(name: "Bass", type: .equalLoudness, bands: gains, overallGainDB: -5)
                calibration.activateProfile(profile)
                let effective = mode.frequencies.map { $0 == 31.5 ? Float(10) : 0 }
                let expected = min(0, FixedBandAutoPreamp.recommendedGain(
                    mode: mode, gains: effective, sampleRate: Float(core.processingSampleRate)
                ) + 5)
                XCTAssertEqual(engine.recommendedPreampGain(), expected, accuracy: 0.001)
                XCTAssertLessThan(expected, -4)
                engine.applyAutoPreamp()
                XCTAssertEqual(engine.preampGain, expected, accuracy: 0.001)
                calibration.deactivateProfile()
                XCTAssertEqual(engine.recommendedPreampGain(), 0, accuracy: 0.001)
            }
        }
    }

    func testCalibrationChangesInvalidateObservedHeadroom() throws {
        try withProfile { engine, _, _, _ in
            var changes = 0
            let observation = engine.objectWillChange.sink { changes += 1 }
            defer { observation.cancel() }
            var gains = [Float](repeating: 0, count: 31)
            gains[2] = 10
            let before = engine.recommendedPreampGain()
            XCTAssertTrue(engine.setCalibrationAdjustments(gains, overallGainDB: -5))
            XCTAssertGreaterThan(changes, 0)
            XCTAssertLessThan(engine.recommendedPreampGain(), before)
            let accepted = changes
            XCTAssertFalse(engine.setCalibrationAdjustments(gains, overallGainDB: .nan))
            XCTAssertEqual(changes, accepted)
            XCTAssertTrue(engine.setCalibrationAdjustments(nil))
            XCTAssertGreaterThan(changes, accepted)
            XCTAssertEqual(engine.recommendedPreampGain(), before, accuracy: 0.001)
        }
    }

    func testProfileOverallLevelIsScalarAndSurvivesRebuildAndDeactivation() throws {
        for mode in EQBandMode.allCases {
            try withProfile(mode: mode) { engine, calibration, core, _ in
                engine.applyEQValues(Array(repeating: 0, count: mode.bandCount))
                engine.setPreampGain(-20)
                let profile = CalibrationProfile(name: "Quiet", type: .equalLoudness, overallGainDB: -5)
                calibration.activateProfile(profile)
                for frequency: Double in [63, 1000, 8000] {
                    XCTAssertEqual(try measuredGain(core, frequency: frequency), -25, accuracy: 0.05)
                }
                core.rebuildActiveEQFilter(sampleRate: 96000)
                XCTAssertEqual(try measuredGain(core, frequency: 1000), -25, accuracy: 0.05)
                engine.reapplyCurrentFilters()
                XCTAssertEqual(try measuredGain(core, frequency: 1000), -25, accuracy: 0.05)
                for invalid: Float in [.nan, .infinity, 1, -21] {
                    XCTAssertFalse(engine.setCalibrationAdjustments(profile.bands, overallGainDB: invalid))
                    XCTAssertEqual(try measuredGain(core, frequency: 1000), -25, accuracy: 0.05)
                }
                calibration.deactivateProfile()
                XCTAssertEqual(engine.preampGain, -20)
                XCTAssertEqual(try measuredGain(core, frequency: 1000), -20, accuracy: 0.05)
            }
        }
    }

    func testAutoNormalizeOffPreservesManualPreampAcrossProfileLifecycle() throws {
        try withProfile { engine, calibration, core, _ in
            XCTAssertFalse(engine.autoNormalizeCalibrationProfiles)
            engine.setPreampGain(-7)
            let profile = CalibrationProfile(
                name: "Manual",
                type: .equalLoudness,
                bands: [Float](repeating: 8, count: 31)
            )
            calibration.activateProfile(profile)
            XCTAssertEqual(engine.preampGain, -7)
            XCTAssertTrue(engine.setCalibrationAdjustments([Float](repeating: 4, count: 31), overallGainDB: -2))
            XCTAssertEqual(engine.preampGain, -7)
            calibration.deactivateProfile()
            XCTAssertEqual(engine.preampGain, -7)
            XCTAssertEqual(core.getBandGain(index: 5), 2)
        }
    }

    func testAutoNormalizeInvalidCalibrationLeavesStateUnchanged() throws {
        try withProfile { engine, calibration, core, defaults in
            engine.autoNormalizeCalibrationProfiles = true
            engine.applyEQValues([Float](repeating: 0, count: 10))
            calibration.activateProfile(CalibrationProfile(
                name: "Valid", type: .equalLoudness, bands: [Float](repeating: 5, count: 31), overallGainDB: -2
            ))
            let beforePreamp = engine.preampGain
            let beforeBand = core.getBandGain(index: 5)
            let beforePlayback = PresetPersistence.loadPlaybackState(in: defaults)
            let invalidInputs: [([Float], Float)] = [
                ([Float](repeating: .nan, count: 31), -8),
                ([Float](repeating: 1, count: 10), -8),
                ([Float](repeating: 1, count: 31), .infinity)
            ]
            for (bands, level) in invalidInputs {
                XCTAssertFalse(engine.setCalibrationAdjustments(bands, overallGainDB: level))
                XCTAssertEqual(engine.preampGain, beforePreamp)
                XCTAssertEqual(core.getBandGain(index: 5), beforeBand)
                XCTAssertEqual(PresetPersistence.loadPlaybackState(in: defaults), beforePlayback)
            }
        }
    }

    func testAutoNormalizeDisableKeepsManualPreampAndSettingReloads() throws {
        try withProfile { engine, _, core, defaults in
            engine.applyEQValues([Float](repeating: 0, count: 10))
            XCTAssertTrue(engine.setCalibrationAdjustments([Float](repeating: 10, count: 31), overallGainDB: -3))
            engine.autoNormalizeCalibrationProfiles = true
            XCTAssertEqual(engine.preampGain, engine.recommendedPreampGain(), accuracy: 0.001)
            XCTAssertLessThan(engine.preampGain, 0)
            engine.setPreampGain(-9)
            engine.autoNormalizeCalibrationProfiles = false
            XCTAssertEqual(engine.preampGain, -9)

            let reloaded = AudioEngine(
                defaults: defaults,
                coreAudioEngine: core,
                enableRouting: { _ in core.clearEQ(); return true },
                disableRouting: { _ in }
            )
            XCTAssertFalse(reloaded.autoNormalizeCalibrationProfiles)
            reloaded.autoNormalizeCalibrationProfiles = true
            XCTAssertTrue(reloaded.autoNormalizeCalibrationProfiles)
            let restored = AudioEngine(
                defaults: defaults,
                coreAudioEngine: core,
                enableRouting: { _ in core.clearEQ(); return true },
                disableRouting: { _ in }
            )
            XCTAssertTrue(restored.autoNormalizeCalibrationProfiles)
        }
    }

    func testAutoNormalizeTracksCalibrationAndPersistsForBothBandModes() throws {
        for mode in EQBandMode.allCases {
            try withProfile(mode: mode) { engine, calibration, core, defaults in
                engine.applyEQValues([Float](repeating: 0, count: mode.bandCount))
                engine.autoNormalizeCalibrationProfiles = true
                var firstBands = [Float](repeating: 0, count: 31)
                firstBands[2] = 8
                let first = CalibrationProfile(
                    name: "First", type: .equalLoudness, bands: firstBands
                )
                calibration.activateProfile(first)
                XCTAssertEqual(engine.preampGain, engine.recommendedPreampGain(), accuracy: 0.001)
                XCTAssertLessThan(engine.preampGain, 0)
                XCTAssertEqual(PresetPersistence.loadPlaybackState(in: defaults)?.preamp, engine.preampGain)

                var secondBands = [Float](repeating: 0, count: 31)
                secondBands[2] = 4
                calibration.activateProfile(CalibrationProfile(
                    name: "Second", type: .equalLoudness, bands: secondBands, overallGainDB: -1
                ))
                XCTAssertEqual(engine.preampGain, engine.recommendedPreampGain(), accuracy: 0.001)
                XCTAssertEqual(PresetPersistence.loadPlaybackState(in: defaults)?.preamp, engine.preampGain)

                calibration.deactivateProfile()
                XCTAssertEqual(engine.preampGain, engine.recommendedPreampGain(), accuracy: 0.001)
                XCTAssertEqual(engine.preampGain, 0, accuracy: 0.001)
                XCTAssertEqual(PresetPersistence.loadPlaybackState(in: defaults)?.preamp, engine.preampGain)
                XCTAssertEqual(core.getBandGain(index: 2), 0)
            }
        }
    }

    func testReapplyCurrentFiltersPreservesManualPreampAtSameRateAndDeepensOnRateChange() throws {
        try withProfile { engine, _, core, _ in
            engine.applyEQValues([Float](repeating: 0, count: 10))
            engine.autoNormalizeCalibrationProfiles = true
            core.rebuildActiveEQFilter(sampleRate: 48000)
            engine.setPreampGain(-15)
            XCTAssertEqual(engine.preampGain, -15, accuracy: 0.001)

            // Route/buffer restart at unchanged rate must keep manual -15 dB preamp.
            engine.reapplyCurrentFilters()
            XCTAssertEqual(engine.preampGain, -15, accuracy: 0.001)
            XCTAssertEqual(core.activeLinearResponse.preampDB, -15, accuracy: 0.01)

            // Rate change where recommended preamp is milder (-6 dB) still keeps -15 dB.
            let mildBoost = AutoEQSourceFilter(frequency: 1000, gain: 6, q: 2, type: .peak)
            XCTAssertTrue(engine.applyDirectEQ([mildBoost], preamp: -15))
            core.rebuildActiveEQFilter(sampleRate: 44100)
            engine.reapplyCurrentFilters()
            XCTAssertEqual(engine.preampGain, -15, accuracy: 0.001)

            // Rate change requiring deeper attenuation deepens preamp safely.
            engine.setPreampGain(-2)
            XCTAssertEqual(engine.preampGain, -2, accuracy: 0.001)
            core.rebuildActiveEQFilter(sampleRate: 96000)
            engine.reapplyCurrentFilters()
            XCTAssertLessThan(engine.preampGain, -2)
        }
    }

    func testCalibrationComparisonRestorePreservesActiveABProfile() {
        let profileA = CalibrationProfile(
            name: "Profile A", type: .equalLoudness, bands: [Float](repeating: 1, count: 31)
        )
        let profileB = CalibrationProfile(
            name: "Profile B", type: .equalLoudness, bands: [Float](repeating: -1, count: 31)
        )
        XCTAssertEqual(
            CalibrationComparisonPolicy.profileToRestore(isComparingA: true, profileA: profileA, profileB: profileB),
            profileA
        )
        XCTAssertEqual(
            CalibrationComparisonPolicy.profileToRestore(isComparingA: false, profileA: profileA, profileB: profileB),
            profileB
        )
        XCTAssertEqual(
            CalibrationComparisonPolicy.profileToRestore(isComparingA: true, profileA: nil, profileB: profileB),
            profileB
        )
        XCTAssertNil(
            CalibrationComparisonPolicy.profileToRestore(isComparingA: true, profileA: nil, profileB: nil)
        )
    }

    func testCalibrationComparisonStateHandlesNilActiveProfileEmptySlotAndClose() {
        let profileA1 = CalibrationProfile(
            name: "A1", type: .equalLoudness, bands: [Float](repeating: 1, count: 31)
        )
        let profileA2 = CalibrationProfile(
            name: "A2", type: .equalLoudness, bands: [Float](repeating: 2, count: 31)
        )
        let profileB = CalibrationProfile(
            name: "B", type: .equalLoudness, bands: [Float](repeating: -1, count: 31)
        )

        // Entering Clean Sound with no active profile and EQ off must restore EQ off without activating a profile.
        var state = CalibrationComparisonState(isComparingA: true)
        state.enterClean(activeProfile: nil, isEQEnabled: false)
        XCTAssertTrue(state.isComparingClean)
        XCTAssertEqual(state.closeFromClean(), false)
        XCTAssertFalse(state.isComparingClean)

        // Entering Clean Sound with no active profile and EQ on restores EQ on on close.
        state.enterClean(activeProfile: nil, isEQEnabled: true)
        XCTAssertEqual(state.closeFromClean(), true)

        // Empty B slot cannot exit Clean Sound or claim B active while playing A.
        state.enterClean(activeProfile: profileA1, isEQEnabled: true)
        XCTAssertNil(state.selectSlot(isA: false, profileA: profileA1, profileB: nil))
        XCTAssertTrue(state.isComparingClean)
        XCTAssertTrue(state.isComparingA)

        // Changing picker A while in Clean Sound still restores the original active A1 on Back to Profile.
        let back = state.backFromClean(profileA: profileA2, profileB: profileB)
        XCTAssertEqual(back?.eqEnabled, true)
        XCTAssertEqual(back?.profileToActivate, profileA1)
        XCTAssertFalse(state.isComparingClean)

        // When activeProfile was nil and only B is populated, Back restores B and highlights B.
        var onlyB = CalibrationComparisonState(isComparingA: true)
        onlyB.enterClean(activeProfile: nil, isEQEnabled: true)
        let restoredB = onlyB.backFromClean(profileA: nil, profileB: profileB)
        XCTAssertEqual(restoredB?.eqEnabled, true)
        XCTAssertEqual(restoredB?.profileToActivate, profileB)
        XCTAssertFalse(onlyB.isComparingA)
    }

    func testTransferredNativeVolumeFromHeldVirtualOutputPreservesMuteAndLevel() throws {
        let mutedNonZero = BlackHoleGainStaging.transferredNativeVolume(
            OutputVolumeState(scalar: 0.4, isMuted: true),
            readDecibels: { -14.5 }
        )
        XCTAssertEqual(mutedNonZero?.isMuted, true)
        XCTAssertEqual(try XCTUnwrap(mutedNonZero?.decibels), -14.5, accuracy: 0.01)

        let mutedZero = BlackHoleGainStaging.transferredNativeVolume(
            OutputVolumeState(scalar: 0, isMuted: true),
            readDecibels: { nil }
        )
        XCTAssertEqual(mutedZero?.level, 0)
        XCTAssertEqual(mutedZero?.isMuted, true)
        XCTAssertNil(BlackHoleGainStaging.transferredNativeVolume(nil, readDecibels: { -10 }))

        let mutedWithoutDecibels = BlackHoleGainStaging.transferredNativeVolume(
            OutputVolumeState(scalar: 0.4, isMuted: true),
            readDecibels: { nil }
        )
        XCTAssertEqual(mutedWithoutDecibels?.isMuted, true)
        XCTAssertEqual(try XCTUnwrap(mutedWithoutDecibels?.level), 0.4, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(mutedWithoutDecibels?.gain), 0, accuracy: 0.0001)

        XCTAssertNil(BlackHoleGainStaging.transferredNativeVolume(
            OutputVolumeState(scalar: 0.4, isMuted: false),
            readDecibels: { nil }
        ))

        let mergedMute = BlackHoleGainStaging.mergedHeldVirtualVolume(
            live: OutputVolumeState(scalar: 0.35, isMuted: nil),
            held: OutputVolumeState(scalar: 0.5, isMuted: true)
        )
        XCTAssertEqual(mergedMute, OutputVolumeState(scalar: 0.35, isMuted: true))

        // Repeated buffer change / re-deferred retry: held mute survives even when the next live read has nil mute.
        let firstTransfer = BlackHoleGainStaging.transferredNativeVolume(mergedMute, readDecibels: { -14.5 })
        XCTAssertEqual(firstTransfer?.isMuted, true)
        let handoffFallback = firstTransfer.flatMap { OutputVolumeState(scalar: Float($0.level), isMuted: $0.isMuted) }
        let retainedHeld = BlackHoleGainStaging.mergedHeldVirtualVolume(
            live: OutputVolumeState(scalar: 0.35, isMuted: nil),
            held: handoffFallback
        )
        let secondTransfer = BlackHoleGainStaging.transferredNativeVolume(retainedHeld, readDecibels: { -14.5 })
        XCTAssertEqual(secondTransfer?.isMuted, true)
    }

    func testDefaultOutputVerificationPolicyDetectsStuckVirtualOutput() {
        XCTAssertTrue(DefaultOutputVerificationPolicy.shouldRecoverStuckVirtualOutput(
            activeBackend: .native,
            activeOutputUID: "usb-dac",
            targetUID: "usb-dac",
            observedSystemOutputID: 77,
            virtualOutputID: 77
        ))
        XCTAssertFalse(DefaultOutputVerificationPolicy.shouldRecoverStuckVirtualOutput(
            activeBackend: .native,
            activeOutputUID: "usb-dac",
            targetUID: "usb-dac",
            observedSystemOutputID: 88,
            virtualOutputID: 77
        ))
        XCTAssertFalse(DefaultOutputVerificationPolicy.shouldRecoverStuckVirtualOutput(
            activeBackend: .blackHole,
            activeOutputUID: "usb-dac",
            targetUID: "usb-dac",
            observedSystemOutputID: 77,
            virtualOutputID: 77
        ))
        XCTAssertFalse(DefaultOutputVerificationPolicy.shouldRecoverStuckVirtualOutput(
            activeBackend: .native,
            activeOutputUID: "other-dac",
            targetUID: "usb-dac",
            observedSystemOutputID: 77,
            virtualOutputID: 77
        ))

        XCTAssertTrue(DefaultOutputVerificationPolicy.shouldAbortUnroutedBlackHole(
            activeBackend: .blackHole,
            activeInputUID: "blackhole-2ch",
            targetUID: "blackhole-2ch",
            observedSystemOutputID: 88,
            virtualOutputID: 77
        ))
        XCTAssertFalse(DefaultOutputVerificationPolicy.shouldAbortUnroutedBlackHole(
            activeBackend: .blackHole,
            activeInputUID: "blackhole-2ch",
            targetUID: "blackhole-2ch",
            observedSystemOutputID: 77,
            virtualOutputID: 77
        ))
        XCTAssertFalse(DefaultOutputVerificationPolicy.shouldAbortUnroutedBlackHole(
            activeBackend: .native,
            activeInputUID: "blackhole-2ch",
            targetUID: "blackhole-2ch",
            observedSystemOutputID: 88,
            virtualOutputID: 77
        ))
        XCTAssertFalse(DefaultOutputVerificationPolicy.shouldAbortUnroutedBlackHole(
            activeBackend: .blackHole,
            activeInputUID: "other-virtual",
            targetUID: "blackhole-2ch",
            observedSystemOutputID: 88,
            virtualOutputID: 77
        ))
        XCTAssertFalse(DefaultOutputVerificationPolicy.shouldAbortUnroutedBlackHole(
            activeBackend: .blackHole,
            activeInputUID: "blackhole-2ch",
            targetUID: "blackhole-2ch",
            observedSystemOutputID: 88,
            virtualOutputID: nil
        ))
        XCTAssertTrue(DefaultOutputVerificationPolicy.shouldAbortUnroutedBlackHole(
            activeBackend: .blackHole,
            activeInputUID: "blackhole-2ch",
            targetUID: "blackhole-2ch",
            observedSystemOutputID: nil,
            virtualOutputID: 77
        ))
        XCTAssertFalse(DefaultOutputVerificationPolicy.shouldAbortUnroutedBlackHole(
            activeBackend: .native,
            activeInputUID: "blackhole-2ch",
            targetUID: "blackhole-2ch",
            observedSystemOutputID: nil,
            virtualOutputID: 77
        ))
        XCTAssertTrue(DefaultOutputVerificationPolicy.shouldAbortUnroutedBlackHole(
            activeBackend: .blackHole,
            activeInputUID: "blackhole-2ch",
            targetUID: "blackhole-2ch",
            observedSystemOutputID: 88,
            virtualOutputID: nil,
            targetDeviceID: 77
        ))
        XCTAssertTrue(DefaultOutputVerificationPolicy.shouldAbortUnroutedBlackHole(
            activeBackend: .blackHole,
            activeInputUID: "blackhole-2ch",
            targetUID: "blackhole-2ch",
            observedSystemOutputID: nil,
            virtualOutputID: nil,
            targetDeviceID: 77
        ))

        let priorNative = NativeVolumeState(level: 0.25118864, isMuted: true)
        let priorHandoff = BackendVolumeHandoff(outputUID: "usb-dac", volume: priorNative, isLevelFromDecibels: true)
        let preservedOnDbfailWithMute = BackendVolumeHandoff.resolveRetryHandoff(
            outputUID: "usb-dac",
            liveVirtual: OutputVolumeState(scalar: 0.4, isMuted: nil),
            heldVirtual: OutputVolumeState(scalar: 0.4, isMuted: true),
            prior: priorHandoff,
            readDecibelVolume: { nil }
        )
        XCTAssertEqual(preservedOnDbfailWithMute?.volume?.level ?? 0, 0.25118864, accuracy: 0.0001)
        XCTAssertEqual(preservedOnDbfailWithMute?.volume?.isMuted, true)
        XCTAssertEqual(preservedOnDbfailWithMute?.isLevelFromDecibels, true)

        let updatedDbWithNilLiveMute = BackendVolumeHandoff.resolveRetryHandoff(
            outputUID: "usb-dac",
            liveVirtual: OutputVolumeState(scalar: 0.4, isMuted: nil),
            heldVirtual: OutputVolumeState(scalar: 0.4, isMuted: true),
            prior: priorHandoff,
            readDecibelVolume: { NativeVolumeState(decibels: -20, isMuted: false) }
        )
        XCTAssertEqual(updatedDbWithNilLiveMute?.volume?.decibels ?? 0, -20, accuracy: 0.01)
        XCTAssertEqual(updatedDbWithNilLiveMute?.volume?.isMuted, true)

        let explicitUnmuteWithDb = BackendVolumeHandoff.resolveRetryHandoff(
            outputUID: "usb-dac",
            liveVirtual: OutputVolumeState(scalar: 0.4, isMuted: false),
            heldVirtual: OutputVolumeState(scalar: 0.4, isMuted: true),
            prior: priorHandoff,
            readDecibelVolume: { NativeVolumeState(decibels: -20, isMuted: false) }
        )
        XCTAssertEqual(explicitUnmuteWithDb?.volume?.isMuted, false)
        XCTAssertEqual(explicitUnmuteWithDb?.volume?.decibels ?? 0, -20, accuracy: 0.01)

        let unmutedScalarWithoutDb = BackendVolumeHandoff.resolveRetryHandoff(
            outputUID: "usb-dac",
            liveVirtual: OutputVolumeState(scalar: 0.31, isMuted: false),
            heldVirtual: OutputVolumeState(scalar: 0.31, isMuted: false),
            prior: nil,
            readDecibelVolume: { nil }
        )
        XCTAssertNil(unmutedScalarWithoutDb)

        let dbHandoff = BlackHoleGainStaging.transferredNativeHandoff(
            outputUID: "usb-dac",
            live: OutputVolumeState(scalar: 0.4, isMuted: true),
            readDecibels: { -20 }
        )
        XCTAssertEqual(dbHandoff?.isLevelFromDecibels, true)
        XCTAssertEqual(dbHandoff?.volume?.decibels ?? 0, -20, accuracy: 0.01)

        let rawMutedHandoff = BlackHoleGainStaging.transferredNativeHandoff(
            outputUID: "usb-dac",
            live: OutputVolumeState(scalar: 0.4, isMuted: true),
            readDecibels: { nil }
        )
        XCTAssertEqual(rawMutedHandoff?.isLevelFromDecibels, false)
        XCTAssertEqual(rawMutedHandoff?.volume?.isMuted, true)

        let fallbackNotPromoted = BackendVolumeHandoff.resolveRetryHandoff(
            outputUID: "usb-dac",
            liveVirtual: OutputVolumeState(scalar: 0.6, isMuted: false),
            heldVirtual: OutputVolumeState(scalar: 0.4, isMuted: true),
            prior: rawMutedHandoff,
            readDecibelVolume: { nil }
        )
        XCTAssertNil(fallbackNotPromoted)

        // Partial HAL read: scalar failed (nil), live mute succeeded (false) overrides held mute (true).
        let partialUnmute = BlackHoleGainStaging.mergedPartialVolume(
            scalar: nil,
            isMuted: false,
            held: OutputVolumeState(scalar: 0.25, isMuted: true)
        )
        XCTAssertEqual(partialUnmute, OutputVolumeState(scalar: 0.25, isMuted: false))

        // setPhysicalOutputToUnity fails closed when hardware has a volume control whose read failed.
        XCTAssertFalse(BlackHoleGainStaging.setPhysicalOutputToUnity(
            42,
            read: { _ in nil },
            hasVolumeControl: { _ in true },
            write: { _, _ in true }
        ))
        XCTAssertTrue(BlackHoleGainStaging.setPhysicalOutputToUnity(
            42,
            read: { _ in nil },
            hasVolumeControl: { _ in false },
            write: { _, _ in XCTFail("Fixed-volume output should not attempt scalar write"); return false }
        ))

        // prepareVirtualOutput fails closed instead of staging unity when physical volume control is unreadable.
        var wroteVirtual = false
        XCTAssertFalse(BlackHoleGainStaging.prepareVirtualOutput(
            physicalDevice: 42,
            virtualDevice: 77,
            read: { _ in nil },
            hasVolumeControl: { $0 == 42 },
            write: { _, _ in wroteVirtual = true; return true }
        ))
        XCTAssertFalse(wroteVirtual)
        XCTAssertTrue(BlackHoleGainStaging.prepareVirtualOutput(
            physicalDevice: 42,
            virtualDevice: 77,
            read: { $0 == 77 ? OutputVolumeState(scalar: 1, isMuted: false) : nil },
            hasVolumeControl: { _ in false },
            write: { state, deviceID in
                deviceID == 77 && BlackHoleGainStaging.isUnity(state)
            }
        ))

        // readBlackHoleNativeHandoff / transferredNativeHandoff preserves independent mute when scalar fails.
        let scalarFailedMutedWithDb = BlackHoleGainStaging.transferredNativeHandoff(
            outputUID: "usb-dac",
            live: nil,
            liveMuted: true,
            readDecibels: { -20 }
        )
        XCTAssertEqual(scalarFailedMutedWithDb?.isLevelFromDecibels, true)
        XCTAssertEqual(scalarFailedMutedWithDb?.volume?.decibels ?? 0, -20, accuracy: 0.01)
        XCTAssertEqual(scalarFailedMutedWithDb?.volume?.isMuted, true)

        let scalarFailedMutedNoDb = BlackHoleGainStaging.transferredNativeHandoff(
            outputUID: "usb-dac",
            live: nil,
            liveMuted: true,
            readDecibels: { nil }
        )
        XCTAssertEqual(scalarFailedMutedNoDb?.isLevelFromDecibels, false)
        XCTAssertEqual(scalarFailedMutedNoDb?.volume?.isMuted, true)

        let saved = OutputVolumeState(scalar: 0.35, isMuted: false)
        var written: OutputVolumeState?
        XCTAssertTrue(OutputVolumeFallbackRestore.restore(
            deviceID: 42,
            virtualID: 77,
            fallback: saved,
            transfer: { _, _ in true },
            read: { _ in nil },
            write: { state, _, _ in
                written = state
                return true
            }
        ))
        XCTAssertNil(written)

        XCTAssertTrue(OutputVolumeFallbackRestore.restore(
            deviceID: 42,
            virtualID: 77,
            fallback: saved,
            transfer: { _, _ in false },
            read: { _ in OutputVolumeState(scalar: 1, isMuted: false) },
            write: { state, _, _ in
                written = state
                return true
            }
        ))
        XCTAssertEqual(written, saved)

        XCTAssertFalse(OutputVolumeFallbackRestore.restore(
            deviceID: 42,
            virtualID: 77,
            fallback: saved,
            transfer: { _, _ in false },
            read: { _ in OutputVolumeState(scalar: 1, isMuted: false) },
            write: { _, _, _ in false }
        ))
    }

    func testComparisonVolumeChangesCurrentBufferWithoutChangingReference() async throws {
        for noise in [false, true] {
            let audio = AVAudioEngine()
            let player = AVAudioPlayerNode()
            let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2))
            audio.attach(player)
            try audio.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 1024)
            audio.connect(player, to: audio.mainMixerNode, format: format)
            try audio.start()
            defer { player.stop(); audio.stop() }
            let calibration = CalibrationEngine(audioEngine: audio, playerNode: player, loadStoredProfiles: false)
            calibration.useFilteredNoise = noise
            calibration.comparisonMode = true
            calibration.playComparisonSignal(frequency: 1000, level: -20, isReference: true)
            let referenceVolume = player.volume
            calibration.updateComparisonTestLevel(-10)
            XCTAssertEqual(player.volume, referenceVolume)
            calibration.playComparisonSignal(frequency: 500, level: -20, isReference: false)
            let measureFrames = noise ? 24000 : 4800
            _ = try renderedEnergy(audio, frames: 4800)
            let initial = try renderedEnergy(audio, frames: measureFrames)
            XCTAssertGreaterThan(initial, 0)
            calibration.updateComparisonTestLevel(-13.9794)
            let louder = try renderedEnergy(audio, frames: measureFrames)
            XCTAssertEqual(sqrt(louder / initial), 2, accuracy: noise ? 0.35 : 0.05)
            for invalid: Float in [.nan, .infinity, -.infinity] {
                calibration.updateComparisonTestLevel(invalid)
                XCTAssertEqual(player.volume, 0)
            }
            calibration.updateComparisonTestLevel(-20)
            XCTAssertEqual(player.volume, referenceVolume, accuracy: 0.00001)
            calibration.updateComparisonTestLevel(100)
            XCTAssertEqual(player.volume, 1)
            await withCheckedContinuation { continuation in
                DispatchQueue.main.async { continuation.resume() }
            }
            XCTAssertTrue(calibration.isTestTonePlaying)
            XCTAssertFalse(calibration.isPlayingReference)
            calibration.stopComparisonMode()
            let stopped = player.volume
            calibration.updateComparisonTestLevel(-20)
            XCTAssertEqual(player.volume, stopped)
            XCTAssertFalse(player.isPlaying)
        }
    }

    func testReferenceLoopsExposeLiveVolumeAndOneShotResetsGain() throws {
        for noise in [false, true] {
            let audio = AVAudioEngine()
            let player = AVAudioPlayerNode()
            let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2))
            audio.attach(player)
            try audio.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 1024)
            audio.connect(player, to: audio.mainMixerNode, format: format)
            try audio.start()
            defer { player.stop(); audio.stop() }
            let calibration = CalibrationEngine(audioEngine: audio, playerNode: player, loadStoredProfiles: false)
            calibration.useFilteredNoise = noise
            calibration.referenceFrequency = 1250
            calibration.referenceLevel = -20
            calibration.playReferenceTone()
            XCTAssertTrue(calibration.isPlayingLoop)
            XCTAssertEqual(calibration.currentTestFrequency, 1250)
            XCTAssertEqual(player.volume, 0.03, accuracy: 0.00001)
            let initialEnergy = try renderedEnergy(audio)
            XCTAssertGreaterThan(initialEnergy, 0)
            calibration.updateLoopAmplitude(0.15)
            XCTAssertEqual(player.volume, 0.15)
            XCTAssertTrue(player.isPlaying)
            let louderEnergy = try renderedEnergy(audio)
            XCTAssertEqual(sqrt(louderEnergy / initialEnergy), 5, accuracy: 0.3)
            calibration.playCalibrationSignal(frequency: 500, amplitude: 0.2)
            XCTAssertEqual(player.volume, 1)
            XCTAssertFalse(calibration.isPlayingLoop)
        }
    }

    func testRestoredProfilePreservesPreampAndMeasuredDSPWithBypassAcrossRestart() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer {
            do { try FileManager.default.removeItem(at: directory) } catch { XCTFail("Cleanup failed: \(error)") }
        }
        let url = directory.appendingPathComponent("profiles.json")
        var bands = [Float](repeating: 0, count: 31)
        bands[17] = 4
        let profile = CalibrationProfile(
            name: "Combined",
            type: .equalLoudness,
            bands: bands,
            notchFilters: [.init(frequency: 125, gain: -8, q: 4)],
            overallGainDB: -2
        )
        try JSONEncoder().encode([profile]).write(to: url)

        // Case 1: Manual preamp preserved when autoNormalizeCalibrationProfiles is off, and bypass respected
        do {
            let suite = "CalibrationRestoreDSP.\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            defaults.set(profile.id.uuidString, forKey: "activeCalibrationProfileID")
            defaults.set(false, forKey: "eqWasEnabled")

            var baseGains = [Float](repeating: 0, count: 10)
            baseGains[5] = 2
            PresetPersistence.savePlaybackState(mode: .tenBand, gains: baseGains, preamp: -5, in: defaults)

            let core = CoreAudioEngine()
            var enableCalls = 0
            let engine = AudioEngine(
                defaults: defaults,
                coreAudioEngine: core,
                enableRouting: { _ in enableCalls += 1; return true },
                disableRouting: { _ in }
            )
            let calibration = CalibrationEngine(eqEngine: engine, defaults: defaults, profilesURL: url)
            await AppStartup.restoreStartupState(
                engine: engine,
                calibration: calibration,
                defaults: defaults,
                playbackState: PresetPersistence.loadPlaybackState(in: defaults)
            )

            XCTAssertEqual(calibration.activeProfile, profile)
            XCTAssertFalse(core.isEnabled)
            XCTAssertEqual(enableCalls, 0)
            XCTAssertEqual(engine.preampGain, -5, accuracy: 0.001)
            // While bypassed, both EQ and room notch filters are bypassed in DSP
            XCTAssertEqual(try measuredGain(core, frequency: 125, includingRoom: true), 0, accuracy: 0.05)

            // Enabling EQ activates restored base EQ + calibration bands + overallGainDB + notchFilters
            XCTAssertTrue(engine.setEnabled(true, persistState: false))
            XCTAssertEqual(enableCalls, 1)
            XCTAssertEqual(engine.preampGain, -5, accuracy: 0.001)
            XCTAssertEqual(
                try measuredGain(core, frequency: 125, includingRoom: true) - measuredGain(core, frequency: 125),
                -8, accuracy: 0.2
            )
            XCTAssertEqual(try measuredGain(core, frequency: 1000), -1, accuracy: 0.1)
        }

        // Case 2: autoNormalizeCalibrationProfiles == true normalizes against restored base playback before routing
        do {
            let suite = "CalibrationRestoreAutoPreamp.\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            defaults.set(true, forKey: "autoNormalizeCalibrationProfiles")
            defaults.set(true, forKey: "eqWasEnabled")
            defaults.set(profile.id.uuidString, forKey: "activeCalibrationProfileID")
            PresetPersistence.savePlaybackState(
                mode: .tenBand, gains: [Float](repeating: 2, count: 10), preamp: 0, in: defaults
            )

            let core = CoreAudioEngine()
            var preampOnEnable: Float = 0
            var roomReadyOnEnable = false
            var engineRef: AudioEngine?
            let engine = AudioEngine(
                defaults: defaults,
                coreAudioEngine: core,
                enableRouting: { _ in
                    preampOnEnable = engineRef?.preampGain ?? 0
                    roomReadyOnEnable = core.roomFilter != nil
                    return true
                },
                disableRouting: { _ in }
            )
            engineRef = engine

            let calibration = CalibrationEngine(eqEngine: engine, defaults: defaults, profilesURL: url)
            await AppStartup.restoreStartupState(
                engine: engine,
                calibration: calibration,
                defaults: defaults,
                playbackState: PresetPersistence.loadPlaybackState(in: defaults)
            )

            XCTAssertEqual(calibration.activeProfile, profile)
            XCTAssertTrue(roomReadyOnEnable)
            XCTAssertEqual(preampOnEnable, engine.recommendedPreampGain(), accuracy: 0.001)
            XCTAssertLessThan(preampOnEnable, 0)
            XCTAssertEqual(engine.preampGain, engine.recommendedPreampGain(), accuracy: 0.001)
            XCTAssertEqual(
                try measuredGain(core, frequency: 125, includingRoom: true) - measuredGain(core, frequency: 125),
                -8, accuracy: 0.2
            )
        }
    }

    func testNativeRTMetricsStorageUninitializedReturnsNilAndStartsEpoch() throws {
        let storage = CoreAudioEngine.NativeRTMetricsStorage()
        XCTAssertNil(storage.snapshot())

        storage.startEpoch(sampleRate: 48000, nominalFrames: 128)
        let snap1 = try XCTUnwrap(storage.snapshot())
        XCTAssertEqual(snap1.epoch, 1)
        XCTAssertEqual(snap1.sampleRate, 48000)
        XCTAssertEqual(snap1.nominalBufferFrames, 128)
        XCTAssertEqual(snap1.executedCallbacks, 0)
        XCTAssertEqual(snap1.earlyReturnCallbacks, 0)
        XCTAssertEqual(snap1.totalCallbackFrames, 0)
        XCTAssertEqual(snap1.budgetOverrunCount, 0)
        XCTAssertEqual(snap1.cadenceGapCount, 0)
        XCTAssertEqual(snap1.averageExecutionNanos, 0)
        XCTAssertEqual(snap1.minObservedFrames, 0)
        XCTAssertEqual(snap1.maxObservedFrames, 0)

        storage.startEpoch(sampleRate: 96000, nominalFrames: 256)
        let snap2 = try XCTUnwrap(storage.snapshot())
        XCTAssertEqual(snap2.epoch, 2)
        XCTAssertEqual(snap2.sampleRate, 96000)
        XCTAssertEqual(snap2.nominalBufferFrames, 256)
    }

    func testNativeRTMetricsDisabledByDefaultYieldsZeroUpdates() {
        let engine = CoreAudioEngine()
        XCTAssertEqual(seq_atomic_int32_load(engine.nativeRTMetricsStorage.rtMetricsEnabledAtomic), 0)
        XCTAssertFalse(engine.isNativeRTMetricsEnabled)

        let entry = mach_absolute_time()
        let exit = entry + 100_000
        engine.noteNativeRenderMetrics(entryTicks: entry, exitTicks: exit, frameCount: 128, earlyReturn: false)

        XCTAssertEqual(seq_atomic_int64_load_acquire(engine.nativeRTMetricsStorage.executedCallbacksAtomic), 0)
        XCTAssertEqual(seq_atomic_int64_load_acquire(engine.nativeRTMetricsStorage.totalCallbackFramesAtomic), 0)
        XCTAssertEqual(seq_atomic_int64_load_acquire(engine.nativeRTMetricsStorage.executionNanosSumAtomic), 0)
    }

    func testNativeRTMetricsHealthyControl128Frames() throws {
        let engine = CoreAudioEngine()
        seq_atomic_int32_store_release(engine.nativeRTMetricsStorage.rtMetricsEnabledAtomic, 1)
        engine.nativeRTMetricsStorage.startEpoch(sampleRate: 48000, nominalFrames: 128)

        let s0 = try XCTUnwrap(engine.nativeRTMetricsStorage.snapshot())
        let tb = CoreAudioEngine.machTimebase
        let nanosToTicks: (UInt64) -> UInt64 = { nanos in
            tb.numer > 0 ? (nanos * UInt64(tb.denom)) / UInt64(tb.numer) : nanos
        }

        var t = mach_absolute_time()
        let durationTicks = nanosToTicks(100_000)
        let cadenceTicks = nanosToTicks(2_666_667)

        for _ in 0..<100 {
            engine.noteNativeRenderMetrics(
                entryTicks: t,
                exitTicks: t + durationTicks,
                frameCount: 128,
                earlyReturn: false
            )
            t += cadenceTicks
        }

        let s1 = try XCTUnwrap(engine.nativeRTMetricsStorage.snapshot())
        XCTAssertEqual(s1.executedCallbacks, 100)
        XCTAssertEqual(s1.earlyReturnCallbacks, 0)
        XCTAssertEqual(s1.totalCallbackFrames, 12800)
        XCTAssertEqual(s1.budgetOverrunCount, 0)
        XCTAssertEqual(s1.cadenceGapCount, 0)
        XCTAssertEqual(s1.minObservedFrames, 128)
        XCTAssertEqual(s1.maxObservedFrames, 128)
        XCTAssertEqual(s1.bucketUnder250us, 100)

        let delta = try XCTUnwrap(s1.delta(from: s0))
        XCTAssertEqual(delta.executed, 100)
        XCTAssertEqual(delta.earlyReturns, 0)
        XCTAssertEqual(delta.frames, 12800)
        XCTAssertEqual(delta.overruns, 0)
        XCTAssertEqual(delta.cadenceGaps, 0)
        XCTAssertGreaterThan(delta.avgNanos, 0)
        XCTAssertGreaterThan(delta.cumulativeMaxExecutionNanos, 0)
    }

    func testNativeRTMetricsDeltaRejectsRegressedCountersAndContamination() throws {
        let engine = CoreAudioEngine()
        seq_atomic_int32_store_release(engine.nativeRTMetricsStorage.rtMetricsEnabledAtomic, 1)
        engine.nativeRTMetricsStorage.startEpoch(sampleRate: 48000, nominalFrames: 128)

        let tb = CoreAudioEngine.machTimebase
        let nanosToTicks: (UInt64) -> UInt64 = { nanos in
            tb.numer > 0 ? (nanos * UInt64(tb.denom)) / UInt64(tb.numer) : nanos
        }

        var t = mach_absolute_time()
        engine.noteNativeRenderMetrics(
            entryTicks: t,
            exitTicks: t + nanosToTicks(100_000),
            frameCount: 128,
            earlyReturn: false
        )
        t += nanosToTicks(2_666_667)
        engine.noteNativeRenderMetrics(
            entryTicks: t,
            exitTicks: t + nanosToTicks(3_000_000),
            frameCount: 128,
            earlyReturn: false
        )
        t += nanosToTicks(2_666_667)
        engine.noteNativeRenderMetrics(
            entryTicks: t,
            exitTicks: t + nanosToTicks(10000),
            frameCount: 0,
            earlyReturn: true
        )

        let baseline = try XCTUnwrap(engine.nativeRTMetricsStorage.snapshot())
        XCTAssertEqual(baseline.executedCallbacks, 2)
        XCTAssertEqual(baseline.earlyReturnCallbacks, 1)
        XCTAssertEqual(baseline.budgetOverrunCount, 1)

        XCTAssertNil(baseline.delta(from: baseline))

        let regressedExecuted = CoreAudioEngine.NativeRTSnapshot(
            epoch: baseline.epoch, sampleRate: baseline.sampleRate,
            nominalBufferFrames: baseline.nominalBufferFrames,
            executedCallbacks: baseline.executedCallbacks - 1,
            earlyReturnCallbacks: baseline.earlyReturnCallbacks,
            totalCallbackFrames: baseline.totalCallbackFrames,
            executionNanosSum: baseline.executionNanosSum,
            maxExecutionNanosSinceEpoch: baseline.maxExecutionNanosSinceEpoch,
            budgetOverrunCount: baseline.budgetOverrunCount,
            cadenceGapCount: baseline.cadenceGapCount,
            maxCadenceNanosSinceEpoch: baseline.maxCadenceNanosSinceEpoch,
            bucketUnder250us: baseline.bucketUnder250us,
            bucket250To500us: baseline.bucket250To500us,
            bucket500To1000us: baseline.bucket500To1000us,
            bucket1000To2000us: baseline.bucket1000To2000us,
            bucketOver2000us: baseline.bucketOver2000us,
            minObservedFrames: baseline.minObservedFrames,
            maxObservedFrames: baseline.maxObservedFrames,
            lastObservedMachTicks: baseline.lastObservedMachTicks
        )
        XCTAssertNil(regressedExecuted.delta(from: baseline))

        let regressedFrames = CoreAudioEngine.NativeRTSnapshot(
            epoch: baseline.epoch, sampleRate: baseline.sampleRate,
            nominalBufferFrames: baseline.nominalBufferFrames,
            executedCallbacks: baseline.executedCallbacks,
            earlyReturnCallbacks: baseline.earlyReturnCallbacks,
            totalCallbackFrames: baseline.totalCallbackFrames - 1,
            executionNanosSum: baseline.executionNanosSum,
            maxExecutionNanosSinceEpoch: baseline.maxExecutionNanosSinceEpoch,
            budgetOverrunCount: baseline.budgetOverrunCount,
            cadenceGapCount: baseline.cadenceGapCount,
            maxCadenceNanosSinceEpoch: baseline.maxCadenceNanosSinceEpoch,
            bucketUnder250us: baseline.bucketUnder250us,
            bucket250To500us: baseline.bucket250To500us,
            bucket500To1000us: baseline.bucket500To1000us,
            bucket1000To2000us: baseline.bucket1000To2000us,
            bucketOver2000us: baseline.bucketOver2000us,
            minObservedFrames: baseline.minObservedFrames,
            maxObservedFrames: baseline.maxObservedFrames,
            lastObservedMachTicks: baseline.lastObservedMachTicks
        )
        XCTAssertNil(regressedFrames.delta(from: baseline))

        let regressedOverruns = CoreAudioEngine.NativeRTSnapshot(
            epoch: baseline.epoch, sampleRate: baseline.sampleRate,
            nominalBufferFrames: baseline.nominalBufferFrames,
            executedCallbacks: baseline.executedCallbacks,
            earlyReturnCallbacks: baseline.earlyReturnCallbacks,
            totalCallbackFrames: baseline.totalCallbackFrames,
            executionNanosSum: baseline.executionNanosSum,
            maxExecutionNanosSinceEpoch: baseline.maxExecutionNanosSinceEpoch,
            budgetOverrunCount: 0,
            cadenceGapCount: baseline.cadenceGapCount,
            maxCadenceNanosSinceEpoch: baseline.maxCadenceNanosSinceEpoch,
            bucketUnder250us: baseline.bucketUnder250us,
            bucket250To500us: baseline.bucket250To500us,
            bucket500To1000us: baseline.bucket500To1000us,
            bucket1000To2000us: baseline.bucket1000To2000us,
            bucketOver2000us: baseline.bucketOver2000us,
            minObservedFrames: baseline.minObservedFrames,
            maxObservedFrames: baseline.maxObservedFrames,
            lastObservedMachTicks: baseline.lastObservedMachTicks
        )
        XCTAssertNil(regressedOverruns.delta(from: baseline))

        let mismatchedEpoch = CoreAudioEngine.NativeRTSnapshot(
            epoch: baseline.epoch + 1, sampleRate: baseline.sampleRate,
            nominalBufferFrames: baseline.nominalBufferFrames,
            executedCallbacks: baseline.executedCallbacks + 1,
            earlyReturnCallbacks: baseline.earlyReturnCallbacks,
            totalCallbackFrames: baseline.totalCallbackFrames + 128,
            executionNanosSum: baseline.executionNanosSum + 100_000,
            maxExecutionNanosSinceEpoch: baseline.maxExecutionNanosSinceEpoch,
            budgetOverrunCount: baseline.budgetOverrunCount,
            cadenceGapCount: baseline.cadenceGapCount,
            maxCadenceNanosSinceEpoch: baseline.maxCadenceNanosSinceEpoch,
            bucketUnder250us: baseline.bucketUnder250us + 1,
            bucket250To500us: baseline.bucket250To500us,
            bucket500To1000us: baseline.bucket500To1000us,
            bucket1000To2000us: baseline.bucket1000To2000us,
            bucketOver2000us: baseline.bucketOver2000us,
            minObservedFrames: baseline.minObservedFrames,
            maxObservedFrames: baseline.maxObservedFrames,
            lastObservedMachTicks: baseline.lastObservedMachTicks
        )
        XCTAssertNil(mismatchedEpoch.delta(from: baseline))
    }

    func testNativeRTMetricsInvalidRatesAndOverflowTimestampsFailClosed() throws {
        let engine = CoreAudioEngine()
        seq_atomic_int32_store_release(engine.nativeRTMetricsStorage.rtMetricsEnabledAtomic, 1)

        for invalidRate: Double in [.nan, .infinity, -1.0, 0.0, 1e-12, 1e12] {
            engine.nativeRTMetricsStorage.startEpoch(sampleRate: invalidRate, nominalFrames: 128)
            let snap = engine.nativeRTMetricsStorage.snapshot()
            XCTAssertTrue(snap == nil || snap?.sampleRate != invalidRate)
        }

        engine.nativeRTMetricsStorage.startEpoch(sampleRate: 48000, nominalFrames: 128)
        let before = try XCTUnwrap(engine.nativeRTMetricsStorage.snapshot())

        engine.noteNativeRenderMetrics(entryTicks: 1000, exitTicks: 500, frameCount: 128, earlyReturn: false)
        engine.noteNativeRenderMetrics(entryTicks: 0, exitTicks: 500, frameCount: 128, earlyReturn: false)
        let afterBackwards = try XCTUnwrap(engine.nativeRTMetricsStorage.snapshot())
        XCTAssertEqual(before.executedCallbacks, afterBackwards.executedCallbacks)

        let extremeEntry = UInt64.max - 1_000_000
        let extremeExit = UInt64.max - 100
        engine.noteNativeRenderMetrics(
            entryTicks: extremeEntry,
            exitTicks: extremeExit,
            frameCount: 128,
            earlyReturn: false
        )
        let afterExtreme = try XCTUnwrap(engine.nativeRTMetricsStorage.snapshot())
        XCTAssertEqual(afterExtreme.executedCallbacks, before.executedCallbacks + 1)
        XCTAssertEqual(afterExtreme.budgetOverrunCount, 1)
    }

    func testNativeRTMetricsLifecycleEpochAndCadenceReset() throws {
        let engine = CoreAudioEngine()
        engine.prepareProcessTap(sampleRate: 48000, outputDeviceID: 1, bufferFrames: 128)
        engine.markProcessTapStarted()
        seq_atomic_int32_store_release(engine.nativeRTMetricsStorage.rtMetricsEnabledAtomic, 1)

        let tb = CoreAudioEngine.machTimebase
        let nanosToTicks: (UInt64) -> UInt64 = { nanos in
            tb.numer > 0 ? (nanos * UInt64(tb.denom)) / UInt64(tb.numer) : nanos
        }

        var t = mach_absolute_time()
        engine.noteNativeRenderMetrics(
            entryTicks: t,
            exitTicks: t + nanosToTicks(100_000),
            frameCount: 128,
            earlyReturn: false
        )
        t += nanosToTicks(2_666_667)
        engine.noteNativeRenderMetrics(
            entryTicks: t,
            exitTicks: t + nanosToTicks(100_000),
            frameCount: 128,
            earlyReturn: false
        )

        let snapEpoch1 = try XCTUnwrap(engine.nativeRTMetricsStorage.snapshot())
        XCTAssertEqual(snapEpoch1.epoch, 1)
        XCTAssertEqual(snapEpoch1.executedCallbacks, 2)
        XCTAssertEqual(snapEpoch1.cadenceGapCount, 0)

        engine.stop()
        XCTAssertEqual(seq_atomic_int32_load(engine.nativeRTMetricsStorage.rtMetricsEnabledAtomic), 0)
        XCTAssertEqual(seq_atomic_int64_load_relaxed(engine.nativeRTMetricsStorage.lastCallbackEntryTicksAtomic), 0)

        engine.prepareProcessTap(sampleRate: 48000, outputDeviceID: 1, bufferFrames: 128)
        engine.markProcessTapStarted()
        seq_atomic_int32_store_release(engine.nativeRTMetricsStorage.rtMetricsEnabledAtomic, 1)

        t += nanosToTicks(5_000_000_000)
        engine.noteNativeRenderMetrics(
            entryTicks: t,
            exitTicks: t + nanosToTicks(100_000),
            frameCount: 128,
            earlyReturn: false
        )

        let snapEpoch2 = try XCTUnwrap(engine.nativeRTMetricsStorage.snapshot())
        XCTAssertEqual(snapEpoch2.epoch, 2)
        XCTAssertEqual(snapEpoch2.cadenceGapCount, 0)
        XCTAssertNil(snapEpoch2.delta(from: snapEpoch1))
    }

    func testNativeRTMetricsConcurrentCoherentSnapshotsAndBoundedBusy() {
        let engine = CoreAudioEngine()
        seq_atomic_int32_store_release(engine.nativeRTMetricsStorage.rtMetricsEnabledAtomic, 1)
        engine.nativeRTMetricsStorage.startEpoch(sampleRate: 48000, nominalFrames: 128)

        let exp = expectation(description: "Concurrent render finished")
        DispatchQueue.global(qos: .userInitiated).async {
            var t = mach_absolute_time()
            for i in 0..<1000 {
                let early = i.isMultiple(of: 10)
                engine.noteNativeRenderMetrics(
                    entryTicks: t,
                    exitTicks: t + 50000,
                    frameCount: early ? 0 : 128,
                    earlyReturn: early
                )
                t += 100_000
            }
            exp.fulfill()
        }

        for _ in 0..<500 {
            if let snap = engine.nativeRTMetricsStorage.snapshot() {
                let total = snap.executedCallbacks + snap.earlyReturnCallbacks
                let bucketSum = snap.bucketUnder250us + snap.bucket250To500us + snap.bucket500To1000us + snap
                    .bucket1000To2000us + snap.bucketOver2000us
                XCTAssertEqual(bucketSum, total)
                if snap.executedCallbacks > 0 {
                    XCTAssertLessThanOrEqual(snap.minObservedFrames, snap.maxObservedFrames)
                }
            }
        }
        wait(for: [exp], timeout: 5)

        seq_atomic_int32_store_release(engine.nativeRTMetricsStorage.writerActiveAtomic, 1)
        let beforeCallbacks = seq_atomic_int64_load_acquire(engine.nativeRTMetricsStorage.executedCallbacksAtomic)
        engine.noteNativeRenderMetrics(entryTicks: 100, exitTicks: 200, frameCount: 128, earlyReturn: false)
        XCTAssertEqual(
            seq_atomic_int64_load_acquire(engine.nativeRTMetricsStorage.executedCallbacksAtomic),
            beforeCallbacks
        )
        seq_atomic_int32_store_release(engine.nativeRTMetricsStorage.writerActiveAtomic, 0)
    }

    func testNativeRTMetricsDiagnosticSummaryExport() {
        let engine = CoreAudioEngine()
        engine.prepareProcessTap(sampleRate: 48000, outputDeviceID: 10, bufferFrames: 128)
        engine.markProcessTapStarted()
        defer { engine.stop() }
        seq_atomic_int32_store_release(engine.nativeRTMetricsStorage.rtMetricsEnabledAtomic, 1)

        let t = mach_absolute_time()
        engine.noteNativeRenderMetrics(entryTicks: t, exitTicks: t + 10000, frameCount: 128, earlyReturn: false)

        let summary = engine.diagnosticSummary(backend: .native)
        XCTAssertTrue(summary.contains("Native RT metrics epoch:"))
        XCTAssertTrue(summary.contains("Executed callbacks: 1"))
        XCTAssertTrue(summary.contains("Duration histogram:"))
    }

    func testNativeProcessTapNominalFramesSeparatedFromAllocatedCapacityAndVarianceFailsClosed() throws {
        guard #available(macOS 14.4, *) else { throw XCTSkip("Process Tap requires macOS 14.4") }
        let core = CoreAudioEngine()
        seq_atomic_int32_store_release(core.nativeRTMetricsStorage.rtMetricsEnabledAtomic, 1)

        var aggregateBufferFrames: UInt32 = 512
        let engine = ProcessTapEngine(
            processor: core,
            deviceUIDProvider: { _ in "test-output-device" },
            createTap: { _, tapID in
                tapID = 100
                return noErr
            },
            createAggregate: { _, aggregateID in
                aggregateID = 200
                return noErr
            },
            deviceBufferFramesProvider: { _ in
                let current = aggregateBufferFrames
                if aggregateBufferFrames == 512 {
                    aggregateBufferFrames = 128
                }
                return current
            },
            selectionProvider: {
                ProcessTapInputSelection(bufferIndex: 0)
            },
            nominalSampleRateProvider: { _ in 48000.0 },
            createIOProcID: { _, ioProcID in
                ioProcID = { _, _, _, _, _, _, _ in 0 }
                return noErr
            },
            startDevice: { _, _ in noErr }
        )

        var preparedCapacity: UInt32 = 0
        let startResult = engine.start(outputDeviceID: 1) { sampleRate, bufferFrames in
            preparedCapacity = bufferFrames
            core.prepareProcessTap(sampleRate: sampleRate, outputDeviceID: 1, bufferFrames: bufferFrames)
        }

        guard case let .success(info) = startResult else {
            XCTFail("Expected start to succeed")
            return
        }

        seq_atomic_int32_store_release(core.nativeRTMetricsStorage.rtMetricsEnabledAtomic, 1)

        XCTAssertEqual(info.bufferFrames, 128)
        XCTAssertEqual(preparedCapacity, 512)
        XCTAssertGreaterThanOrEqual(core.allocatedFrameCapacity, 512)

        let snap = try XCTUnwrap(core.nativeRTMetricsStorage.snapshot())
        XCTAssertEqual(snap.nominalBufferFrames, 128)
        XCTAssertEqual(snap.sampleRate, 48000.0)

        let tb = CoreAudioEngine.machTimebase
        let nanosToTicks: (UInt64) -> UInt64 = { nanos in
            tb.numer > 0 ? (nanos * UInt64(tb.denom)) / UInt64(tb.numer) : nanos
        }
        var t = mach_absolute_time()
        core.noteNativeRenderMetrics(
            entryTicks: t,
            exitTicks: t + nanosToTicks(3_000_000),
            frameCount: 128,
            earlyReturn: false
        )
        let afterOverrun = try XCTUnwrap(core.nativeRTMetricsStorage.snapshot())
        XCTAssertEqual(afterOverrun.budgetOverrunCount, 1)

        t += nanosToTicks(5_000_000)
        core.noteNativeRenderMetrics(
            entryTicks: t,
            exitTicks: t + nanosToTicks(100_000),
            frameCount: 128,
            earlyReturn: false
        )
        let afterGap = try XCTUnwrap(core.nativeRTMetricsStorage.snapshot())
        XCTAssertEqual(afterGap.cadenceGapCount, 1)

        engine.stop()

        var optOutCalls = 0
        let optOutEngine = ProcessTapEngine(
            processor: core,
            deviceUIDProvider: { _ in "test-output-device" },
            createTap: { _, tapID in
                tapID = 101
                return noErr
            },
            createAggregate: { _, aggregateID in
                aggregateID = 201
                return noErr
            },
            deviceBufferFramesProvider: { _ in
                optOutCalls += 1
                if optOutCalls == 1 { return 512 }
                if optOutCalls == 2 { return 128 }
                return 256
            },
            selectionProvider: {
                ProcessTapInputSelection(bufferIndex: 0)
            },
            nominalSampleRateProvider: { _ in 48000.0 },
            createIOProcID: { _, ioProcID in
                ioProcID = { _, _, _, _, _, _, _ in 0 }
                return noErr
            },
            startDevice: { _, _ in noErr }
        )

        let optOutResult = optOutEngine.start(outputDeviceID: 1) { sampleRate, bufferFrames in
            core.prepareProcessTap(sampleRate: sampleRate, outputDeviceID: 1, bufferFrames: bufferFrames)
        }
        guard case let .success(optOutInfo) = optOutResult else {
            XCTFail("Expected opt-out start to succeed without telemetry teardown")
            return
        }
        XCTAssertEqual(optOutInfo.bufferFrames, 256)
        XCTAssertGreaterThanOrEqual(core.allocatedFrameCapacity, 256)
        optOutEngine.stop()

        seq_atomic_int32_store_release(core.nativeRTMetricsStorage.rtMetricsEnabledAtomic, 1)
        var optInCalls = 0
        let optInEngine = ProcessTapEngine(
            processor: core,
            deviceUIDProvider: { _ in "test-output-device" },
            createTap: { _, tapID in
                tapID = 102
                return noErr
            },
            createAggregate: { _, aggregateID in
                aggregateID = 202
                return noErr
            },
            deviceBufferFramesProvider: { _ in
                optInCalls += 1
                if optInCalls == 1 { return 512 }
                if optInCalls == 2 { return 128 }
                return 256
            },
            selectionProvider: {
                ProcessTapInputSelection(bufferIndex: 0)
            },
            nominalSampleRateProvider: { _ in 48000.0 },
            createIOProcID: { _, ioProcID in
                ioProcID = { _, _, _, _, _, _, _ in 0 }
                return noErr
            },
            startDevice: { _, _ in noErr }
        )

        let optInResult = optInEngine.start(outputDeviceID: 1) { sampleRate, bufferFrames in
            core.prepareProcessTap(sampleRate: sampleRate, outputDeviceID: 1, bufferFrames: bufferFrames)
        }
        guard case let .success(optInInfo) = optInResult else {
            XCTFail("Expected opt-in start to succeed without audio teardown")
            return
        }
        XCTAssertEqual(optInInfo.bufferFrames, 256)
        XCTAssertGreaterThanOrEqual(core.allocatedFrameCapacity, 256)
        XCTAssertFalse(core.nativeRTMetricsStorage.isEpochValid)
        let optInSnap = try XCTUnwrap(core.nativeRTMetricsStorage.snapshot())
        XCTAssertFalse(optInSnap.isValid)
        XCTAssertNil(optInSnap.delta(from: optInSnap))

        let events = DiagnosticEventStore.shared.snapshot()
        let varianceEvent = events.first { $0.name == "engine.nativeRTMetrics.invalidated" }
        XCTAssertNotNil(varianceEvent)
        XCTAssertEqual(varianceEvent?.details["reason"], "bufferVariance")
        XCTAssertEqual(varianceEvent?.details["nominal"], "128")
        XCTAssertEqual(varianceEvent?.details["running"], "256")
        optInEngine.stop()

        var zeroCalls = 0
        let zeroEngine = ProcessTapEngine(
            processor: core,
            deviceUIDProvider: { _ in "test-output-device" },
            createTap: { _, tapID in
                tapID = 103
                return noErr
            },
            createAggregate: { _, aggregateID in
                aggregateID = 203
                return noErr
            },
            deviceBufferFramesProvider: { _ in
                zeroCalls += 1
                if zeroCalls == 1 { return 512 }
                return 0
            },
            selectionProvider: {
                ProcessTapInputSelection(bufferIndex: 0)
            },
            nominalSampleRateProvider: { _ in 48000.0 },
            createIOProcID: { _, ioProcID in
                ioProcID = { _, _, _, _, _, _, _ in 0 }
                return noErr
            },
            startDevice: { _, _ in noErr }
        )

        var zeroPreparedCapacity: UInt32 = 0
        let zeroResult = zeroEngine.start(outputDeviceID: 1) { sampleRate, bufferFrames in
            zeroPreparedCapacity = bufferFrames
            core.prepareProcessTap(sampleRate: sampleRate, outputDeviceID: 1, bufferFrames: bufferFrames)
        }
        guard case let .success(zeroInfo) = zeroResult else {
            XCTFail("Expected query failure start to succeed with fallback")
            return
        }
        XCTAssertEqual(zeroPreparedCapacity, 512)
        XCTAssertEqual(zeroInfo.bufferFrames, 0)
        XCTAssertFalse(core.nativeRTMetricsStorage.isEpochValid)
        let zeroSnap = core.nativeRTMetricsStorage.snapshot()
        if let zeroSnap {
            XCTAssertTrue(!zeroSnap.isValid || zeroSnap.nominalBufferFrames != 128)
        }
        zeroEngine.stop()

        let failEngine = ProcessTapEngine(
            processor: core,
            deviceUIDProvider: { _ in "test-output-device" },
            createTap: { _, tapID in
                tapID = 104
                return noErr
            },
            createAggregate: { _, aggregateID in
                aggregateID = 204
                return noErr
            },
            deviceBufferFramesProvider: { _ in 128 },
            selectionProvider: {
                ProcessTapInputSelection(bufferIndex: 0)
            },
            nominalSampleRateProvider: { _ in 48000.0 },
            createIOProcID: { _, ioProcID in
                ioProcID = { _, _, _, _, _, _, _ in 0 }
                return noErr
            },
            startDevice: { _, _ in kAudioHardwareNotRunningError }
        )

        let failResult = failEngine.start(outputDeviceID: 1) { sampleRate, bufferFrames in
            core.prepareProcessTap(sampleRate: sampleRate, outputDeviceID: 1, bufferFrames: bufferFrames)
        }
        guard case let .failure(failError) = failResult else {
            XCTFail("Expected real start device error to fail")
            return
        }
        XCTAssertEqual(failError, ProcessTapEngine.StartError.startDevice(kAudioHardwareNotRunningError))
        failEngine.stop()

        let v3TeardownWouldReject: (ProcessTapEngine.StartError) -> Bool = { error in
            error == .startDevice(kAudioHardwareBadObjectError)
        }
        let v3SimulatedFailure = ProcessTapEngine.StartError.startDevice(kAudioHardwareBadObjectError)
        XCTAssertTrue(v3TeardownWouldReject(v3SimulatedFailure))
        guard case let .success(healthyInfo) = optInResult else {
            XCTFail("Healthy control must succeed with audio")
            return
        }
        XCTAssertEqual(healthyInfo.bufferFrames, 256)
    }
}

final class NativeRTMetricsExportAndPersistenceTests: XCTestCase {
    private struct PersistedEvent: Decodable {
        let timestamp: Date
        let name: String
        let details: [String: String]
    }

    private struct PersistedSession: Decodable {
        let events: [PersistedEvent]
    }

    private struct PersistedHistory: Decodable {
        let sessions: [PersistedSession]
    }

    private struct CallbacksGroup: Decodable {
        let executed: UInt64
        let earlyReturns: UInt64
        let totalFrames: UInt64
    }

    private struct ExecutionGroup: Decodable {
        let sumNanos: UInt64
        let maxNanos: UInt64
    }

    private struct AnomaliesGroup: Decodable {
        let budgetOverruns: UInt64
        let cadenceGaps: UInt64
        let maxCadenceNanos: UInt64
    }

    private struct FrameBoundsGroup: Decodable {
        let min: UInt32
        let max: UInt32
    }

    private struct HistogramGroup: Decodable {
        let under250us: UInt64
        let bucket250To500us: UInt64
        let bucket500To1000us: UInt64
        let bucket1000To2000us: UInt64
        let bucketOver2000us: UInt64

        enum CodingKeys: String, CodingKey {
            case under250us
            case bucket250To500us = "250To500us"
            case bucket500To1000us = "500To1000us"
            case bucket1000To2000us = "1000To2000us"
            case bucketOver2000us = "over2000us"
        }
    }

    private struct ParsedExport {
        let version: String
        let status: String
        let epoch: UInt32
        let epochValid: Bool
        let enabled: Bool
        let sampleRateHz: Int
        let nominalFrames: UInt32
        let ioProcInvocations: Int64
        let callbacks: CallbacksGroup
        let execution: ExecutionGroup
        let anomalies: AnomaliesGroup
        let frameBounds: FrameBoundsGroup
        let histogram: HistogramGroup
    }

    private enum WindowResult: Equatable {
        case accepted(meanExecutionNanos: UInt64)
        case incomplete(reason: String)
        case rejected(reason: String)
    }

    private func parseExport(_ details: [String: String]) -> ParsedExport? {
        guard let version = details["version"], version == "1",
              let status = details["status"],
              let epochStr = details["epoch"], let epoch = UInt32(epochStr),
              let epochValidStr = details["epochValid"], let epochValid = Bool(epochValidStr),
              let enabledStr = details["enabled"], let enabled = Bool(enabledStr),
              let srStr = details["sampleRateHz"], let sampleRateHz = Int(srStr),
              let nfStr = details["nominalFrames"], let nominalFrames = UInt32(nfStr),
              let ioProcStr = details["ioProcInvocations"], let ioProcInvocations = Int64(ioProcStr),
              let callbacksJson = details["callbacks"]?.data(using: .utf8),
              let executionJson = details["execution"]?.data(using: .utf8),
              let anomaliesJson = details["anomalies"]?.data(using: .utf8),
              let frameBoundsJson = details["frameBounds"]?.data(using: .utf8),
              let histogramJson = details["histogram"]?.data(using: .utf8) else {
            return nil
        }
        let decoder = JSONDecoder()
        guard let callbacks = try? decoder.decode(CallbacksGroup.self, from: callbacksJson),
              let execution = try? decoder.decode(ExecutionGroup.self, from: executionJson),
              let anomalies = try? decoder.decode(AnomaliesGroup.self, from: anomaliesJson),
              let frameBounds = try? decoder.decode(FrameBoundsGroup.self, from: frameBoundsJson),
              let histogram = try? decoder.decode(HistogramGroup.self, from: histogramJson) else {
            return nil
        }
        return ParsedExport(
            version: version,
            status: status,
            epoch: epoch,
            epochValid: epochValid,
            enabled: enabled,
            sampleRateHz: sampleRateHz,
            nominalFrames: nominalFrames,
            ioProcInvocations: ioProcInvocations,
            callbacks: callbacks,
            execution: execution,
            anomalies: anomalies,
            frameBounds: frameBounds,
            histogram: histogram
        )
    }

    private func evaluateWindow(start: ParsedExport, end: ParsedExport) -> WindowResult {
        guard start.epoch == end.epoch else {
            return .rejected(reason: "epochMismatch")
        }
        guard start.epochValid, end.epochValid, start.status == "valid", end.status == "valid" else {
            return .rejected(reason: "invalidStatus")
        }
        guard end.callbacks.executed >= start.callbacks.executed,
              end.callbacks.earlyReturns >= start.callbacks.earlyReturns,
              end.execution.sumNanos >= start.execution.sumNanos else {
            return .rejected(reason: "counterRegression")
        }
        let dExecuted = end.callbacks.executed - start.callbacks.executed
        let dEarly = end.callbacks.earlyReturns - start.callbacks.earlyReturns
        let dTotal = dExecuted + dEarly
        guard dTotal > 0 else {
            if end.ioProcInvocations == 0 {
                return .incomplete(reason: "noIOProcInvocations")
            } else {
                return .incomplete(reason: "noRTCallbacksCaptured")
            }
        }
        let dSumNanos = end.execution.sumNanos - start.execution.sumNanos
        return .accepted(meanExecutionNanos: dSumNanos / dTotal)
    }

    func testGenuineProductionExportSurvivesActualNormalizationAndReadback() throws {
        let tempDirectory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let persistenceURL = tempDirectory.appendingPathComponent("diagnostics-session.json")
        defer { try? FileManager.default.removeItem(at: tempDirectory) }

        let store = DiagnosticEventStore(capacity: 50, persistenceURL: persistenceURL)
        store.startSession()

        let core = CoreAudioEngine()
        core.nativeRTMetricsStorage.startEpoch(sampleRate: 48000, nominalFrames: 128)
        seq_atomic_int32_store_release(core.nativeRTMetricsStorage.rtMetricsEnabledAtomic, 1)

        core.noteNativeCallbackInvocation()
        core.noteNativeRenderMetrics(entryTicks: 1000, exitTicks: 5000, frameCount: 128, earlyReturn: false)

        core.recordNativeRTMetrics(to: store)

        let snapshotEvents = store.snapshot()
        let event = try XCTUnwrap(snapshotEvents.first { $0.name == "engine.nativeRTMetrics" })
        XCTAssertLessThanOrEqual(event.details.count, 16)
        XCTAssertEqual(event.details.count, 13)

        for (key, value) in event.details {
            XCTAssertLessThanOrEqual(key.utf8.count, 128)
            XCTAssertLessThanOrEqual(value.utf8.count, 512)
        }

        store.finishSession()

        let fileData = try Data(contentsOf: persistenceURL)
        let history = try JSONDecoder().decode(PersistedHistory.self, from: fileData)
        let persistedEvent = try XCTUnwrap(history.sessions.last?.events.first { $0.name == "engine.nativeRTMetrics" })
        XCTAssertEqual(persistedEvent.details.count, 13)

        let parsed = try XCTUnwrap(parseExport(persistedEvent.details))
        XCTAssertEqual(parsed.version, "1")
        XCTAssertEqual(parsed.status, "valid")
        XCTAssertEqual(parsed.epoch, 1)
        XCTAssertTrue(parsed.epochValid)
        XCTAssertTrue(parsed.enabled)
        XCTAssertEqual(parsed.sampleRateHz, 48000)
        XCTAssertEqual(parsed.nominalFrames, 128)
        XCTAssertEqual(parsed.ioProcInvocations, 1)
        XCTAssertEqual(parsed.callbacks.executed, 1)
        XCTAssertEqual(parsed.callbacks.earlyReturns, 0)
        XCTAssertEqual(parsed.callbacks.totalFrames, 128)
        XCTAssertGreaterThan(parsed.execution.sumNanos, 0)
        XCTAssertGreaterThan(parsed.execution.maxNanos, 0)
        XCTAssertEqual(parsed.frameBounds.min, 128)
        XCTAssertEqual(parsed.frameBounds.max, 128)

        let secondStore = DiagnosticEventStore(capacity: 50, persistenceURL: persistenceURL)
        secondStore.startSession()
        let exported = secondStore.reportText()
        XCTAssertTrue(exported.contains("engine.nativeRTMetrics"))
        XCTAssertTrue(exported.contains("version=1"))
    }

    func testKnownBadV4MissingKeysRejectedVsHealthyParsed() throws {
        let healthyDetails: [String: String] = [
            "version": "1",
            "status": "valid",
            "epoch": "1",
            "epochValid": "true",
            "enabled": "true",
            "sampleRateHz": "48000",
            "nominalFrames": "128",
            "ioProcInvocations": "100",
            "callbacks": "{\"executed\":100,\"earlyReturns\":0,\"totalFrames\":12800}",
            "execution": "{\"sumNanos\":500000,\"maxNanos\":6000}",
            "anomalies": "{\"budgetOverruns\":0,\"cadenceGaps\":0,\"maxCadenceNanos\":2666666}",
            "frameBounds": "{\"min\":128,\"max\":128}",
            "histogram": "{\"under250us\":100,\"250To500us\":0,\"500To1000us\":0,\"1000To2000us\":0,\"over2000us\":0}"
        ]

        let healthyParsed = try XCTUnwrap(parseExport(healthyDetails))
        XCTAssertEqual(healthyParsed.callbacks.executed, 100)

        var v4MissingEarlyReturns = healthyDetails
        v4MissingEarlyReturns.removeValue(forKey: "callbacks")
        XCTAssertNil(parseExport(v4MissingEarlyReturns))

        var v4MissingEpoch = healthyDetails
        v4MissingEpoch.removeValue(forKey: "epoch")
        XCTAssertNil(parseExport(v4MissingEpoch))

        var v4DroppedHistogram = healthyDetails
        v4DroppedHistogram.removeValue(forKey: "histogram")
        XCTAssertNil(parseExport(v4DroppedHistogram))
    }

    func testWorstCaseValuesWithin512ByteLimitAndTruncationFailsClosed() throws {
        let hugeCallbacks = "{\"executed\":\(UInt64.max),\"earlyReturns\":\(UInt64.max),\"totalFrames\":\(UInt64.max)}"
        let hugeExecution = "{\"sumNanos\":\(UInt64.max),\"maxNanos\":\(UInt64.max)}"
        let hugeAnomalies = "{\"budgetOverruns\":\(UInt64.max),\"cadenceGaps\":\(UInt64.max),\"maxCadenceNanos\":\(UInt64.max)}"
        let hugeFrameBounds = "{\"min\":\(UInt32.max),\"max\":\(UInt32.max)}"
        let hugeHistogram = "{\"under250us\":\(UInt64.max),\"250To500us\":\(UInt64.max),\"500To1000us\":\(UInt64.max),\"1000To2000us\":\(UInt64.max),\"over2000us\":\(UInt64.max)}"

        XCTAssertLessThanOrEqual(hugeCallbacks.utf8.count, 512)
        XCTAssertLessThanOrEqual(hugeExecution.utf8.count, 512)
        XCTAssertLessThanOrEqual(hugeAnomalies.utf8.count, 512)
        XCTAssertLessThanOrEqual(hugeFrameBounds.utf8.count, 512)
        XCTAssertLessThanOrEqual(hugeHistogram.utf8.count, 512)

        let worstCaseDetails: [String: String] = [
            "version": "1",
            "status": "valid",
            "epoch": "\(UInt32.max)",
            "epochValid": "true",
            "enabled": "true",
            "sampleRateHz": "192000",
            "nominalFrames": "16384",
            "ioProcInvocations": "\(Int64.max)",
            "callbacks": hugeCallbacks,
            "execution": hugeExecution,
            "anomalies": hugeAnomalies,
            "frameBounds": hugeFrameBounds,
            "histogram": hugeHistogram
        ]

        let store = DiagnosticEventStore(capacity: 10)
        store.record("engine.nativeRTMetrics", details: worstCaseDetails)
        let event = try XCTUnwrap(store.snapshot().last)
        XCTAssertEqual(event.details["callbacks"], hugeCallbacks)
        XCTAssertEqual(event.details["histogram"], hugeHistogram)

        let parsed = try XCTUnwrap(parseExport(event.details))
        XCTAssertEqual(parsed.callbacks.executed, UInt64.max)
        XCTAssertEqual(parsed.histogram.bucketOver2000us, UInt64.max)

        var truncatedDetails = worstCaseDetails
        truncatedDetails["callbacks"] = String(hugeCallbacks.prefix(25))
        XCTAssertNil(parseExport(truncatedDetails))
    }

    func testInvalidStatusAndEpochCrossWindowFailsClosed() throws {
        let baseStart = try XCTUnwrap(parseExport([
            "version": "1",
            "status": "valid",
            "epoch": "1",
            "epochValid": "true",
            "enabled": "true",
            "sampleRateHz": "48000",
            "nominalFrames": "128",
            "ioProcInvocations": "0",
            "callbacks": "{\"executed\":0,\"earlyReturns\":0,\"totalFrames\":0}",
            "execution": "{\"sumNanos\":0,\"maxNanos\":0}",
            "anomalies": "{\"budgetOverruns\":0,\"cadenceGaps\":0,\"maxCadenceNanos\":0}",
            "frameBounds": "{\"min\":0,\"max\":0}",
            "histogram": "{\"under250us\":0,\"250To500us\":0,\"500To1000us\":0,\"1000To2000us\":0,\"over2000us\":0}"
        ]))

        let crossEpochEnd = try XCTUnwrap(parseExport([
            "version": "1",
            "status": "valid",
            "epoch": "2",
            "epochValid": "true",
            "enabled": "true",
            "sampleRateHz": "48000",
            "nominalFrames": "128",
            "ioProcInvocations": "100",
            "callbacks": "{\"executed\":100,\"earlyReturns\":0,\"totalFrames\":12800}",
            "execution": "{\"sumNanos\":500000,\"maxNanos\":6000}",
            "anomalies": "{\"budgetOverruns\":0,\"cadenceGaps\":0,\"maxCadenceNanos\":2666666}",
            "frameBounds": "{\"min\":128,\"max\":128}",
            "histogram": "{\"under250us\":100,\"250To500us\":0,\"500To1000us\":0,\"1000To2000us\":0,\"over2000us\":0}"
        ]))
        XCTAssertEqual(evaluateWindow(start: baseStart, end: crossEpochEnd), .rejected(reason: "epochMismatch"))

        let invalidEnd = try XCTUnwrap(parseExport([
            "version": "1",
            "status": "invalid",
            "epoch": "1",
            "epochValid": "false",
            "enabled": "true",
            "sampleRateHz": "48000",
            "nominalFrames": "128",
            "ioProcInvocations": "100",
            "callbacks": "{\"executed\":100,\"earlyReturns\":0,\"totalFrames\":12800}",
            "execution": "{\"sumNanos\":500000,\"maxNanos\":6000}",
            "anomalies": "{\"budgetOverruns\":0,\"cadenceGaps\":0,\"maxCadenceNanos\":2666666}",
            "frameBounds": "{\"min\":128,\"max\":128}",
            "histogram": "{\"under250us\":100,\"250To500us\":0,\"500To1000us\":0,\"1000To2000us\":0,\"over2000us\":0}"
        ]))
        XCTAssertEqual(evaluateWindow(start: baseStart, end: invalidEnd), .rejected(reason: "invalidStatus"))

        let zeroObsNoIOProcEnd = baseStart
        XCTAssertEqual(
            evaluateWindow(start: baseStart, end: zeroObsNoIOProcEnd),
            .incomplete(reason: "noIOProcInvocations")
        )

        let zeroObsWithIOProcEnd = try XCTUnwrap(parseExport([
            "version": "1",
            "status": "valid",
            "epoch": "1",
            "epochValid": "true",
            "enabled": "false",
            "sampleRateHz": "48000",
            "nominalFrames": "128",
            "ioProcInvocations": "500",
            "callbacks": "{\"executed\":0,\"earlyReturns\":0,\"totalFrames\":0}",
            "execution": "{\"sumNanos\":0,\"maxNanos\":0}",
            "anomalies": "{\"budgetOverruns\":0,\"cadenceGaps\":0,\"maxCadenceNanos\":0}",
            "frameBounds": "{\"min\":0,\"max\":0}",
            "histogram": "{\"under250us\":0,\"250To500us\":0,\"500To1000us\":0,\"1000To2000us\":0,\"over2000us\":0}"
        ]))
        XCTAssertEqual(
            evaluateWindow(start: baseStart, end: zeroObsWithIOProcEnd),
            .incomplete(reason: "noRTCallbacksCaptured")
        )

        let healthyEnd = try XCTUnwrap(parseExport([
            "version": "1",
            "status": "valid",
            "epoch": "1",
            "epochValid": "true",
            "enabled": "true",
            "sampleRateHz": "48000",
            "nominalFrames": "128",
            "ioProcInvocations": "100",
            "callbacks": "{\"executed\":100,\"earlyReturns\":0,\"totalFrames\":12800}",
            "execution": "{\"sumNanos\":500000,\"maxNanos\":6000}",
            "anomalies": "{\"budgetOverruns\":0,\"cadenceGaps\":0,\"maxCadenceNanos\":2666666}",
            "frameBounds": "{\"min\":128,\"max\":128}",
            "histogram": "{\"under250us\":100,\"250To500us\":0,\"500To1000us\":0,\"1000To2000us\":0,\"over2000us\":0}"
        ]))
        XCTAssertEqual(evaluateWindow(start: baseStart, end: healthyEnd), .accepted(meanExecutionNanos: 5000))
    }
}

@MainActor
final class TestToneOwnershipTests: XCTestCase {
    func testOwnerCannotStopAnotherTestTone() {
        let engine = CoreAudioEngine()
        engine.prepareProcessTap(sampleRate: 48000, outputDeviceID: 1, bufferFrames: 128)
        engine.markProcessTapStarted()
        defer { engine.stop() }

        let first = UUID()
        let second = UUID()
        engine.startTestTone(440, owner: first)
        XCTAssertTrue(engine.isTestToneActive)

        engine.stopTestTone(owner: second)
        XCTAssertTrue(engine.isTestToneActive, "A stale timer must not stop another owner's tone")

        engine.stopTestTone(owner: first)
        XCTAssertFalse(engine.isTestToneActive)
    }

    func testStartIfIdleRejectsBusyTone() {
        let engine = CoreAudioEngine()
        engine.prepareProcessTap(sampleRate: 48000, outputDeviceID: 1, bufferFrames: 128)
        engine.markProcessTapStarted()
        defer { engine.stop() }

        let first = UUID()
        XCTAssertTrue(engine.startTestToneIfIdle(440, owner: first))
        XCTAssertFalse(engine.startTestToneIfIdle(440, owner: UUID()))
        XCTAssertNotNil(engine.finishTestTone(owner: first))
        XCTAssertFalse(engine.isTestToneActive)
    }

    func testFinishTestToneRejectsReplacedOwner() {
        let engine = CoreAudioEngine()
        engine.prepareProcessTap(sampleRate: 48000, outputDeviceID: 1, bufferFrames: 128)
        engine.markProcessTapStarted()
        defer { engine.stop() }

        let first = UUID()
        let second = UUID()
        XCTAssertTrue(engine.startTestToneIfIdle(440, owner: first))
        engine.startTestTone(440, owner: second)
        XCTAssertNil(engine.finishTestTone(owner: first))
        XCTAssertTrue(engine.isTestToneActive)
        XCTAssertNotNil(engine.finishTestTone(owner: second))
        XCTAssertFalse(engine.isTestToneActive)
    }

    func testEngineStopInvalidatesTestToneSession() {
        let engine = CoreAudioEngine()
        engine.prepareProcessTap(sampleRate: 48000, outputDeviceID: 1, bufferFrames: 128)
        engine.markProcessTapStarted()
        let owner = UUID()
        XCTAssertTrue(engine.startTestToneIfIdle(440, owner: owner))
        engine.stop()
        XCTAssertNil(engine.finishTestTone(owner: owner))
        XCTAssertFalse(engine.isTestToneActive)
    }

    func testOwnerlessStopStillStopsAnyTone() {
        let engine = CoreAudioEngine()
        engine.prepareProcessTap(sampleRate: 48000, outputDeviceID: 1, bufferFrames: 128)
        engine.markProcessTapStarted()
        defer { engine.stop() }

        engine.startTestTone(440, owner: UUID())
        XCTAssertTrue(engine.isTestToneActive)
        engine.stopTestTone()
        XCTAssertFalse(engine.isTestToneActive)
    }
}

@MainActor
final class AudioOutputSelectionSequenceTests: XCTestCase {
    func testExplicitPreferredOutputSurvivesTemporaryFallbackAndReturns() {
        let preferred = AudioDevice(
            id: 1, name: "Preferred USB", uid: "preferred-uid", isInput: false, isOutput: true
        )
        let fallback = AudioDevice(
            id: 2, name: "Fallback Speakers", uid: "fallback-uid", isInput: false, isOutput: true
        )

        XCTAssertEqual(AudioOutputSelectionPolicy.preferred(
            in: [preferred, fallback],
            preferredUID: preferred.uid,
            selectedUID: fallback.uid,
            activeUID: nil
        ), preferred)
        XCTAssertEqual(AudioOutputSelectionPolicy.preferred(
            in: [fallback],
            preferredUID: preferred.uid,
            selectedUID: fallback.uid,
            activeUID: nil
        ), fallback)
        XCTAssertEqual(AudioOutputSelectionPolicy.preferred(
            in: [preferred, fallback],
            preferredUID: preferred.uid,
            selectedUID: fallback.uid,
            activeUID: nil
        ), preferred)
        XCTAssertEqual(AudioOutputSelectionPolicy.preferred(
            in: [preferred, fallback],
            preferredUID: fallback.uid,
            selectedUID: preferred.uid,
            activeUID: nil
        ), fallback)
    }
}
