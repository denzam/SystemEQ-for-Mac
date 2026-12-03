import CryptoKit
import Foundation
@testable import SystemEQ_for_Mac
import XCTest

private final class LockedClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Date

    init(_ value: Date) {
        self.value = value
    }

    var now: Date {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func set(_ date: Date) {
        lock.lock()
        value = date
        lock.unlock()
    }

    func advance(_ seconds: TimeInterval) {
        lock.lock()
        value = value.addingTimeInterval(seconds)
        lock.unlock()
    }
}

private final class LockedCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    private var rates: [Int] = []

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    var recordedRates: [Int] {
        lock.lock()
        defer { lock.unlock() }
        return rates
    }

    func increment() {
        lock.lock()
        value += 1
        lock.unlock()
    }

    func record(_ rate: Int) {
        lock.lock()
        rates.append(rate)
        lock.unlock()
    }
}

private final class AnalyzerGate: @unchecked Sendable {
    let entered = DispatchSemaphore(value: 0)
    let release = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var value = 0

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func analyze(_ data: Data) throws -> PhoneMicAnalysisResult {
        lock.lock()
        value += 1
        lock.unlock()
        entered.signal()
        release.wait()
        return try PhoneMicRoomAnalyzer.analyzeRecording(data)
    }
}

private final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false

    var isSet: Bool {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func set() {
        lock.lock()
        value = true
        lock.unlock()
    }
}

final class QRMeasurementReceiverTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_700_000_000)

    private func wav(rate: Int = 48000, amplitude: Double = 0.35) -> Data {
        PhoneMicRoomAnalyzer.encodeWAV(
            samples: PhoneMicRoomAnalyzer.generateTestSignalSamples(sampleRate: rate, amplitude: amplitude),
            sampleRate: rate
        )
    }

    private func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private func expectError(
        _ expected: QRMeasurementReceiverError,
        _ operation: () async throws -> some Any,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        do {
            _ = try await operation()
            XCTFail("expected \(expected)", file: file, line: line)
        } catch let error as QRMeasurementReceiverError {
            XCTAssertEqual(error, expected, file: file, line: line)
        } catch {
            XCTFail("unexpected error \(error)", file: file, line: line)
        }
    }

    private func approved(
        _ receiver: QRMeasurementReceiver,
        rate: Int = 48000,
        pairingId: String = "pair-local",
        measurementId: String = "measure-local"
    ) async throws {
        _ = try await receiver.begin(
            pairingId: pairingId,
            measurementId: measurementId,
            expiresAt: start.addingTimeInterval(120),
            userApproved: true
        )
        try await receiver.phoneReady(
            pairingId: pairingId,
            measurementId: measurementId,
            sampleRate: rate
        )
        _ = try await permitAndConfirm(
            receiver,
            pairingId: pairingId,
            measurementId: measurementId
        )
    }

    @discardableResult
    private func permitAndConfirm(
        _ receiver: QRMeasurementReceiver,
        pairingId: String = "pair-local",
        measurementId: String = "measure-local"
    ) async throws -> String {
        let token = try await receiver.permitSweep(
            pairingId: pairingId,
            measurementId: measurementId,
            transportConfirmed: true
        )
        try await receiver.confirmRecordingStarted(
            pairingId: pairingId,
            measurementId: measurementId,
            token: token,
            deadline: start.addingTimeInterval(120),
            transportConfirmed: true
        )
        return token
    }

    func testFullApprovalUsesExistingAnalyzerAtBothRates() async throws {
        for rate in [48000, 44100] {
            let clock = LockedClock(start)
            let playback = LockedCounter()
            let receiver = QRMeasurementReceiver(playback: { playback.record($0) }, clock: { clock.now })
            try await approved(receiver, rate: rate)
            let data = wav(rate: rate)
            let expected = try PhoneMicRoomAnalyzer.analyzeRecording(data)
            let result = try await receiver.acceptResult(
                pairingId: "pair-local",
                measurementId: "measure-local",
                wavData: data,
                expectedSampleRate: rate,
                expectedSHA256: digest(data),
                transportConfirmed: true
            )
            XCTAssertEqual(result, expected)
            XCTAssertEqual(playback.recordedRates, [rate])
            let phase = await receiver.currentPhase
            XCTAssertEqual(phase, .completed)
        }
    }

    func testDeniedApprovalCreatesNoSession() async {
        let clock = LockedClock(start)
        let playback = LockedCounter()
        let receiver = QRMeasurementReceiver(playback: { playback.record($0) }, clock: { clock.now })
        await expectError(.notApproved) {
            try await receiver.begin(
                pairingId: "pair-local",
                measurementId: "measure-local",
                expiresAt: self.start.addingTimeInterval(120),
                userApproved: false
            )
        }
        XCTAssertEqual(playback.recordedRates, [])
        let phase = await receiver.currentPhase
        XCTAssertEqual(phase, .closed)
    }

    func testExpiryBeforeReadyAndDuringAnalysis() async throws {
        let clock = LockedClock(start)
        let receiver = QRMeasurementReceiver(clock: { clock.now })
        _ = try await receiver.begin(
            pairingId: "pair-local",
            measurementId: "measure-local",
            expiresAt: start.addingTimeInterval(10),
            userApproved: true
        )
        clock.advance(11)
        await expectError(.sessionExpired) {
            try await receiver.phoneReady(
                pairingId: "pair-local",
                measurementId: "measure-local",
                sampleRate: 48000
            )
        }
        let phase = await receiver.currentPhase
        XCTAssertEqual(phase, .closed)

        let secondClock = LockedClock(start)
        let gate = AnalyzerGate()
        let second = QRMeasurementReceiver(analyzer: { try gate.analyze($0) }, clock: { secondClock.now })
        try await approved(second)
        let data = wav()
        let task = Task {
            try await second.acceptResult(
                pairingId: "pair-local",
                measurementId: "measure-local",
                wavData: data,
                expectedSampleRate: 48000,
                expectedSHA256: self.digest(data),
                transportConfirmed: true
            )
        }
        XCTAssertEqual(gate.entered.wait(timeout: .now() + 2), .success)
        secondClock.advance(121)
        gate.release.signal()
        await expectError(.sessionExpired) { try await task.value }
        let finalPhase = await second.currentPhase
        XCTAssertEqual(finalPhase, .closed)
    }

    func testCloseDuringAnalysisDoesNotPublish() async throws {
        let clock = LockedClock(start)
        let gate = AnalyzerGate()
        let receiver = QRMeasurementReceiver(analyzer: { try gate.analyze($0) }, clock: { clock.now })
        try await approved(receiver)
        let data = wav()
        let task = Task {
            try await receiver.acceptResult(
                pairingId: "pair-local",
                measurementId: "measure-local",
                wavData: data,
                expectedSampleRate: 48000,
                expectedSHA256: self.digest(data),
                transportConfirmed: true
            )
        }
        XCTAssertEqual(gate.entered.wait(timeout: .now() + 2), .success)
        await receiver.close()
        gate.release.signal()
        await expectError(.cancelled) { try await task.value }
        let phase = await receiver.currentPhase
        XCTAssertEqual(phase, .closed)
        XCTAssertEqual(gate.count, 1)
    }

    func testWrongIdentifiersRateSizeAndHashDoNotReachAnalyzer() async throws {
        let clock = LockedClock(start)
        let analyzer = LockedCounter()
        let receiver = QRMeasurementReceiver(analyzer: {
            analyzer.increment()
            return try PhoneMicRoomAnalyzer.analyzeRecording($0)
        }, clock: { clock.now })
        _ = try await receiver.begin(
            pairingId: "pair-local",
            measurementId: "measure-local",
            expiresAt: start.addingTimeInterval(120),
            userApproved: true
        )
        await expectError(.unexpectedMeasurement) {
            try await receiver.phoneReady(
                pairingId: "pair-foreign",
                measurementId: "measure-local",
                sampleRate: 48000
            )
        }
        await expectError(.unsupportedSampleRate) {
            try await receiver.phoneReady(
                pairingId: "pair-local",
                measurementId: "measure-local",
                sampleRate: 22050
            )
        }
        try await receiver.phoneReady(
            pairingId: "pair-local",
            measurementId: "measure-local",
            sampleRate: 48000
        )
        try await permitAndConfirm(
            receiver,
            pairingId: "pair-local",
            measurementId: "measure-local"
        )
        let data = wav()
        await expectError(.unexpectedMeasurement) {
            try await receiver.acceptResult(
                pairingId: "pair-local",
                measurementId: "measure-foreign",
                wavData: data,
                expectedSampleRate: 48000,
                expectedSHA256: self.digest(data),
                transportConfirmed: true
            )
        }
        await expectError(.unsupportedSampleRate) {
            try await receiver.acceptResult(
                pairingId: "pair-local",
                measurementId: "measure-local",
                wavData: data,
                expectedSampleRate: 44100,
                expectedSHA256: self.digest(data),
                transportConfirmed: true
            )
        }
        let wrongRateData = wav(rate: 44100)
        await expectError(.unsupportedSampleRate) {
            try await receiver.acceptResult(
                pairingId: "pair-local",
                measurementId: "measure-local",
                wavData: wrongRateData,
                expectedSampleRate: 48000,
                expectedSHA256: self.digest(wrongRateData),
                transportConfirmed: true
            )
        }
        await expectError(.invalidSize) {
            try await receiver.acceptResult(
                pairingId: "pair-local",
                measurementId: "measure-local",
                wavData: data.prefix(20),
                expectedSampleRate: 48000,
                expectedSHA256: self.digest(data),
                transportConfirmed: true
            )
        }
        await expectError(.invalidSize) {
            try await receiver.acceptResult(
                pairingId: "pair-local",
                measurementId: "measure-local",
                wavData: Data(count: 4 * 1024 * 1024 + 1),
                expectedSampleRate: 48000,
                expectedSHA256: String(repeating: "0", count: 64),
                transportConfirmed: true
            )
        }
        await expectError(.hashMismatch) {
            try await receiver.acceptResult(
                pairingId: "pair-local",
                measurementId: "measure-local",
                wavData: data,
                expectedSampleRate: 48000,
                expectedSHA256: String(repeating: "0", count: 64),
                transportConfirmed: true
            )
        }
        XCTAssertEqual(analyzer.count, 0)
        let result = try await receiver.acceptResult(
            pairingId: "pair-local",
            measurementId: "measure-local",
            wavData: data,
            expectedSampleRate: 48000,
            expectedSHA256: self.digest(data),
            transportConfirmed: true
        )
        XCTAssertEqual(result.sampleRate, 48000)
        XCTAssertEqual(analyzer.count, 1)
    }

    func testIncompleteAndRepeatedResultAreRejected() async throws {
        let clock = LockedClock(start)
        let analyzer = LockedCounter()
        let receiver = QRMeasurementReceiver(analyzer: {
            analyzer.increment()
            return try PhoneMicRoomAnalyzer.analyzeRecording($0)
        }, clock: { clock.now })
        try await approved(receiver)
        let data = wav()
        await expectError(.invalidWAV) {
            try await receiver.acceptResult(
                pairingId: "pair-local",
                measurementId: "measure-local",
                wavData: data.dropLast(2),
                expectedSampleRate: 48000,
                expectedSHA256: self.digest(data),
                transportConfirmed: true
            )
        }
        let first = try await receiver.acceptResult(
            pairingId: "pair-local",
            measurementId: "measure-local",
            wavData: data,
            expectedSampleRate: 48000,
            expectedSHA256: self.digest(data),
            transportConfirmed: true
        )
        XCTAssertEqual(first.sampleRate, 48000)
        await expectError(.duplicateResult) {
            try await receiver.acceptResult(
                pairingId: "pair-local",
                measurementId: "measure-local",
                wavData: data,
                expectedSampleRate: 48000,
                expectedSHA256: self.digest(data),
                transportConfirmed: true
            )
        }
        XCTAssertEqual(analyzer.count, 1)
    }

    func testTransportMustBeConfirmedForSweepAndResult() async throws {
        let clock = LockedClock(start)
        let playback = LockedCounter()
        let analyzer = LockedCounter()
        let receiver = QRMeasurementReceiver(analyzer: {
            analyzer.increment()
            return try PhoneMicRoomAnalyzer.analyzeRecording($0)
        }, playback: { playback.record($0) }, clock: { clock.now })
        _ = try await receiver.begin(
            pairingId: "pair-local",
            measurementId: "measure-local",
            expiresAt: start.addingTimeInterval(120),
            userApproved: true
        )
        try await receiver.phoneReady(
            pairingId: "pair-local",
            measurementId: "measure-local",
            sampleRate: 48000
        )
        await expectError(.transportUnavailable) {
            try await receiver.permitSweep(
                pairingId: "pair-local",
                measurementId: "measure-local",
                transportConfirmed: false
            )
        }
        XCTAssertEqual(playback.recordedRates, [])
        try await permitAndConfirm(
            receiver,
            pairingId: "pair-local",
            measurementId: "measure-local"
        )
        await expectError(.unexpectedPhase) {
            try await receiver.permitSweep(
                pairingId: "pair-local",
                measurementId: "measure-local",
                transportConfirmed: true
            )
        }
        XCTAssertEqual(playback.recordedRates, [48000])
        let data = wav()
        await expectError(.transportUnavailable) {
            try await receiver.acceptResult(
                pairingId: "pair-local",
                measurementId: "measure-local",
                wavData: data,
                expectedSampleRate: 48000,
                expectedSHA256: self.digest(data),
                transportConfirmed: false
            )
        }
        XCTAssertEqual(analyzer.count, 0)
    }

    func testTwoConcurrentResultsOnlyAnalyzeOnce() async throws {
        let clock = LockedClock(start)
        let gate = AnalyzerGate()
        let receiver = QRMeasurementReceiver(analyzer: { try gate.analyze($0) }, clock: { clock.now })
        try await approved(receiver)
        let data = wav()
        let first = Task {
            try await receiver.acceptResult(
                pairingId: "pair-local",
                measurementId: "measure-local",
                wavData: data,
                expectedSampleRate: 48000,
                expectedSHA256: self.digest(data),
                transportConfirmed: true
            )
        }
        XCTAssertEqual(gate.entered.wait(timeout: .now() + 2), .success)
        await expectError(.duplicateResult) {
            try await receiver.acceptResult(
                pairingId: "pair-local",
                measurementId: "measure-local",
                wavData: data,
                expectedSampleRate: 48000,
                expectedSHA256: self.digest(data),
                transportConfirmed: true
            )
        }
        gate.release.signal()
        let result = try await first.value
        XCTAssertEqual(result.sampleRate, 48000)
        XCTAssertEqual(gate.count, 1)
    }

    func testCallerCancellationDiscardsCompletedAnalysis() async throws {
        let clock = LockedClock(start)
        let gate = AnalyzerGate()
        let receiver = QRMeasurementReceiver(analyzer: { try gate.analyze($0) }, clock: { clock.now })
        try await approved(receiver)
        let data = wav()
        let sha = digest(data)
        let measurement = Task {
            try await receiver.acceptResult(
                pairingId: "pair-local",
                measurementId: "measure-local",
                wavData: data,
                expectedSampleRate: 48000,
                expectedSHA256: sha,
                transportConfirmed: true
            )
        }
        XCTAssertEqual(gate.entered.wait(timeout: .now() + 2), .success)
        measurement.cancel()
        gate.release.signal()
        await expectError(.cancelled) { try await measurement.value }
        let phase = await receiver.currentPhase
        XCTAssertEqual(phase, .closed)
    }

    func testFinishingOldAnalysisDoesNotClearActiveReplacement() async throws {
        let clock = LockedClock(start)
        let oldGate = AnalyzerGate()
        let newGate = AnalyzerGate()
        let oldData = wav(rate: 48000)
        let newData = wav(rate: 44100)
        let oldSHA = digest(oldData)
        let newSHA = digest(newData)
        let receiver = QRMeasurementReceiver(analyzer: { data in
            try (data.count == oldData.count ? oldGate : newGate).analyze(data)
        }, clock: { clock.now })

        try await approved(receiver)
        let old = Task {
            try await receiver.acceptResult(
                pairingId: "pair-local",
                measurementId: "measure-local",
                wavData: oldData,
                expectedSampleRate: 48000,
                expectedSHA256: oldSHA,
                transportConfirmed: true
            )
        }
        defer { oldGate.release.signal() }
        XCTAssertEqual(oldGate.entered.wait(timeout: .now() + 2), .success)
        try await approved(receiver, rate: 44100, measurementId: "measure-new")
        let current = Task {
            try await receiver.acceptResult(
                pairingId: "pair-local",
                measurementId: "measure-new",
                wavData: newData,
                expectedSampleRate: 44100,
                expectedSHA256: newSHA,
                transportConfirmed: true
            )
        }
        defer { newGate.release.signal() }
        XCTAssertEqual(newGate.entered.wait(timeout: .now() + 2), .success)
        oldGate.release.signal()
        await expectError(.cancelled) { try await old.value }
        let phase = await receiver.currentPhase
        XCTAssertEqual(phase, .analyzing)
        newGate.release.signal()
        let result = try await current.value
        XCTAssertEqual(result.sampleRate, 44100)
    }

    func testAcceptsValidWAVInNonzeroBasedDataSlice() async throws {
        let clock = LockedClock(start)
        let receiver = QRMeasurementReceiver(clock: { clock.now })
        try await approved(receiver)
        var prefixed = Data([0, 0, 0])
        prefixed.append(wav())
        let slice = prefixed.dropFirst(3)
        XCTAssertNotEqual(slice.startIndex, 0)
        let result = try await receiver.acceptResult(
            pairingId: "pair-local",
            measurementId: "measure-local",
            wavData: slice,
            expectedSampleRate: 48000,
            expectedSHA256: digest(slice),
            transportConfirmed: true
        )
        XCTAssertEqual(result.sampleRate, 48000)
    }

    func testAnalysisRunsOffMainThread() async throws {
        let clock = LockedClock(start)
        let offMain = LockedFlag()
        let receiver = QRMeasurementReceiver(analyzer: { data in
            if !Thread.isMainThread {
                offMain.set()
            }
            return try PhoneMicRoomAnalyzer.analyzeRecording(data)
        }, clock: { clock.now })
        try await approved(receiver)
        let data = wav()
        _ = try await receiver.acceptResult(
            pairingId: "pair-local",
            measurementId: "measure-local",
            wavData: data,
            expectedSampleRate: 48000,
            expectedSHA256: self.digest(data),
            transportConfirmed: true
        )
        XCTAssertTrue(offMain.isSet)
    }

    func testReplacementBlocksOldResultAndAllowsNewSession() async throws {
        let clock = LockedClock(start)
        let analyzer = LockedCounter()
        let receiver = QRMeasurementReceiver(analyzer: {
            analyzer.increment()
            return try PhoneMicRoomAnalyzer.analyzeRecording($0)
        }, clock: { clock.now })
        try await approved(receiver)
        let oldData = wav()
        _ = try await receiver.begin(
            pairingId: "pair-local",
            measurementId: "measure-new",
            expiresAt: start.addingTimeInterval(120),
            userApproved: true
        )
        await expectError(.unexpectedMeasurement) {
            try await receiver.acceptResult(
                pairingId: "pair-local",
                measurementId: "measure-local",
                wavData: oldData,
                expectedSampleRate: 48000,
                expectedSHA256: self.digest(oldData),
                transportConfirmed: true
            )
        }
        try await receiver.phoneReady(
            pairingId: "pair-local",
            measurementId: "measure-new",
            sampleRate: 48000
        )
        await expectError(.unexpectedMeasurement) {
            try await receiver.permitSweep(
                pairingId: "pair-local",
                measurementId: "measure-local",
                transportConfirmed: true
            )
        }
        try await permitAndConfirm(
            receiver,
            pairingId: "pair-local",
            measurementId: "measure-new"
        )
        let result = try await receiver.acceptResult(
            pairingId: "pair-local",
            measurementId: "measure-new",
            wavData: oldData,
            expectedSampleRate: 48000,
            expectedSHA256: self.digest(oldData),
            transportConfirmed: true
        )
        XCTAssertEqual(result.sampleRate, 48000)
        XCTAssertEqual(analyzer.count, 1)
    }

    func testRecordingStartTokenIsSingleUseAndDelaysPlayback() async throws {
        let clock = LockedClock(start)
        let playback = LockedCounter()
        let analyzer = LockedCounter()
        let receiver = QRMeasurementReceiver(
            analyzer: {
                analyzer.increment()
                return try PhoneMicRoomAnalyzer.analyzeRecording($0)
            },
            playback: { playback.record($0) },
            clock: { clock.now }
        )
        _ = try await receiver.begin(
            pairingId: "pair-local",
            measurementId: "measure-local",
            expiresAt: start.addingTimeInterval(120),
            userApproved: true
        )
        try await receiver.phoneReady(
            pairingId: "pair-local",
            measurementId: "measure-local",
            sampleRate: 48000
        )
        let token = try await receiver.permitSweep(
            pairingId: "pair-local",
            measurementId: "measure-local",
            transportConfirmed: true
        )
        XCTAssertEqual(token.count, 22)
        var phase = await receiver.currentPhase
        XCTAssertEqual(phase, .awaitingRecordingStart)
        XCTAssertEqual(playback.recordedRates, [])

        let data = wav()
        await expectError(.unexpectedPhase) {
            try await receiver.acceptResult(
                pairingId: "pair-local",
                measurementId: "measure-local",
                wavData: data,
                expectedSampleRate: 48000,
                expectedSHA256: self.digest(data),
                transportConfirmed: true
            )
        }
        await expectError(.invalidRecordingStart) {
            try await receiver.confirmRecordingStarted(
                pairingId: "pair-local",
                measurementId: "measure-local",
                token: String(repeating: "a", count: 22),
                deadline: start.addingTimeInterval(120),
                transportConfirmed: true
            )
        }
        phase = await receiver.currentPhase
        XCTAssertEqual(phase, .awaitingRecordingStart)
        XCTAssertEqual(playback.recordedRates, [])

        try await receiver.confirmRecordingStarted(
            pairingId: "pair-local",
            measurementId: "measure-local",
            token: token,
            deadline: start.addingTimeInterval(120),
            transportConfirmed: true
        )
        await expectError(.duplicateRecordingStart) {
            try await receiver.confirmRecordingStarted(
                pairingId: "pair-local",
                measurementId: "measure-local",
                token: token,
                deadline: start.addingTimeInterval(120),
                transportConfirmed: true
            )
        }
        phase = await receiver.currentPhase
        XCTAssertEqual(phase, .sweeping)
        XCTAssertEqual(playback.recordedRates, [48000])

        _ = try await receiver.acceptResult(
            pairingId: "pair-local",
            measurementId: "measure-local",
            wavData: data,
            expectedSampleRate: 48000,
            expectedSHA256: self.digest(data),
            transportConfirmed: true
        )
        XCTAssertEqual(playback.recordedRates, [48000])
        XCTAssertEqual(analyzer.count, 1)
    }

    func testCloseBeforeRecordingStartDoesNotPlay() async throws {
        let playback = LockedCounter()
        let receiver = QRMeasurementReceiver(
            playback: { playback.record($0) },
            clock: { self.start }
        )
        _ = try await receiver.begin(
            pairingId: "pair-local",
            measurementId: "measure-local",
            expiresAt: start.addingTimeInterval(120),
            userApproved: true
        )
        try await receiver.phoneReady(
            pairingId: "pair-local",
            measurementId: "measure-local",
            sampleRate: 48000
        )
        _ = try await receiver.permitSweep(
            pairingId: "pair-local",
            measurementId: "measure-local",
            transportConfirmed: true
        )
        await receiver.close()
        await expectError(.notApproved) {
            try await receiver.confirmRecordingStarted(
                pairingId: "pair-local",
                measurementId: "measure-local",
                token: String(repeating: "b", count: 22),
                deadline: start.addingTimeInterval(120),
                transportConfirmed: true
            )
        }
        XCTAssertEqual(playback.recordedRates, [])
        let phase = await receiver.currentPhase
        XCTAssertEqual(phase, .closed)
    }

    func testRecordingStartExpiresBeforeConfirmation() async throws {
        let clock = LockedClock(start)
        let playback = LockedCounter()
        let receiver = QRMeasurementReceiver(
            playback: { playback.record($0) },
            clock: { clock.now }
        )
        _ = try await receiver.begin(
            pairingId: "pair-local",
            measurementId: "measure-local",
            expiresAt: start.addingTimeInterval(10),
            userApproved: true
        )
        try await receiver.phoneReady(
            pairingId: "pair-local",
            measurementId: "measure-local",
            sampleRate: 48000
        )
        let token = try await receiver.permitSweep(
            pairingId: "pair-local",
            measurementId: "measure-local",
            transportConfirmed: true
        )
        clock.advance(11)
        await expectError(.sessionExpired) {
            try await receiver.confirmRecordingStarted(
                pairingId: "pair-local",
                measurementId: "measure-local",
                token: token,
                deadline: start.addingTimeInterval(10),
                transportConfirmed: true
            )
        }
        XCTAssertEqual(playback.recordedRates, [])
        let phase = await receiver.currentPhase
        XCTAssertEqual(phase, .closed)
    }
}
