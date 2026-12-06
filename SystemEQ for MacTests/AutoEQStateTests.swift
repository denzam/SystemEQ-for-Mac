import Combine
@testable import SystemEQ_for_Mac
import XCTest

@MainActor
final class AutoEQStateTests: XCTestCase {
    private final class Harness {
        var mode = EQBandMode.tenBand
        var gains = [Float](repeating: 0, count: 10)
        var preamp: Float = 0
        var enabled = true
        var limit: Float? = -3
        var uid: String? = "A"
        var rate = 48000.0
        var applyCount = 0
        var modeChangeCount = 0
        var preampChangeCount = 0
        var enableCount = 0
        var records: [(DevicePresetRecord, String?)] = []
        var saved: [(EQBandMode, [Float], Float, Float)] = []
        var direct: [AutoEQSourceFilter]?
        var acceptsDirect = true

        var engine: AutoEQState.Engine {
            AutoEQState.Engine(
                mode: { self.mode },
                setMode: { self.mode = $0; self.modeChangeCount += 1 },
                gains: { self.gains },
                preamp: { self.preamp },
                setPreamp: { self.preamp = $0; self.preampChangeCount += 1 },
                headroom: { _, _ in self.limit },
                apply: { self.gains = $0; self.direct = nil; self.applyCount += 1 },
                enabled: { self.enabled },
                enable: { self.enabled = true; self.enableCount += 1 },
                directFilters: { self.direct },
                applyDirect: { filters, preamp in
                    guard self.acceptsDirect else { return false }
                    self.direct = filters
                    self.preamp = preamp
                    return true
                }
            )
        }
    }

    private actor PreparationGate {
        private var continuation: CheckedContinuation<AutoEQPreparedPreset, Error>?
        private(set) var started = false

        func prepare() async throws -> AutoEQPreparedPreset {
            try await withCheckedThrowingContinuation {
                continuation = $0
                started = true
            }
        }

        func complete(_ prepared: AutoEQPreparedPreset) {
            continuation?.resume(returning: prepared)
            continuation = nil
        }

        func fail() {
            continuation?.resume(throwing: AutoEQImportError.invalidSource)
            continuation = nil
        }
    }

    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUpWithError() throws {
        try super.setUpWithError()
        suiteName = "AutoEQStateTests.\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
        suiteName = nil
        super.tearDown()
    }

    private func owner(
        _ harness: Harness,
        bassBoost: Double = 0,
        prepare: @escaping @Sendable (AutoEQImportedPreset, Double) async throws -> AutoEQPreparedPreset = {
            AutoEQStateTests.prepared($0, rate: $1)
        }
    ) -> AutoEQState {
        AutoEQState(
            engine: harness.engine,
            defaults: defaults,
            outputUID: { harness.uid },
            sampleRate: { harness.rate },
            initialBassBoost: bassBoost,
            persist: { harness.saved.append(($0, $1, $2, $3)) },
            recordApply: { harness.records.append(($0, $1)) },
            prepare: prepare
        )
    }

    private func input() throws -> AutoEQImportedPreset {
        try AutoEQImportParser.parse("Preamp: -4 dB\nFilter 1: ON PK Fc 1000 Hz Gain 1 dB Q 1")
    }

    private func identity(_ name: String) -> AutoEQState.Identity {
        AutoEQState.Identity(name: name, source: "Custom", path: nil, rawText: "Preamp: -4 dB")
    }

    private func primaryAppliesDirect(_ state: AutoEQState) -> Bool {
        AutoEQView.shouldPrimaryApplyDirect(
            canApplyDirect: state.canApplyDirect,
            fixedApplySelected: state.fixedApplySelected,
            importCurveEdited: state.importCurveEdited,
            bassBoost: state.bassBoost,
            bandMode: state.bandMode,
            mapped: state.mapped,
            preparedImport: state.preparedImport
        )
    }

    func testDirectImportCanApplyOriginalFiltersAfterFittingFails() async throws {
        let harness = Harness()
        let state = owner(harness, prepare: { _, _ in throw AutoEQImportError.insufficientHeadroom })
        let original = try input()
        state.startImport(original, identity: identity("Exact"), autoApply: true, preservePlayback: false)
        try await waitForImport(state)
        XCTAssertEqual(harness.applyCount, 0)
        XCTAssertTrue(state.canApplyDirect)
        XCTAssertTrue(state.applyDirect())
        XCTAssertEqual(harness.direct, original.directFilters)
        XCTAssertEqual(harness.preamp, -4)
        XCTAssertEqual(harness.gains, [Float](repeating: 0, count: 10))
        XCTAssertEqual(harness.records.last?.0.directFilters, original.directFilters)
        XCTAssertEqual(state.appliedIdentity?.name, "Exact")
    }

    func testDirectApplyAcceptsPreampBelowTwenty() async throws {
        let harness = Harness()
        let state = owner(harness)
        let deep = try AutoEQImportParser.parse("Preamp: -25 dB\nFilter 1: ON PK Fc 1000 Hz Gain 1 dB Q 1")
        state.startImport(deep, identity: identity("Deep"), autoApply: false, preservePlayback: false)
        try await waitForImport(state)

        XCTAssertTrue(state.applyDirect())
        XCTAssertEqual(harness.preamp, -25)
        XCTAssertEqual(harness.direct, deep.directFilters)
    }

    func testRejectedDirectImportDoesNotWritePlaybackIdentityOrDeviceRecord() async throws {
        let harness = Harness()
        harness.acceptsDirect = false
        let state = owner(harness)
        try state.startImport(input(), identity: identity("Rejected"), autoApply: false, preservePlayback: false)
        try await waitForImport(state)
        XCTAssertFalse(state.applyDirect())
        XCTAssertNil(harness.direct)
        XCTAssertNil(state.appliedIdentity)
        XCTAssertTrue(harness.records.isEmpty)
        XCTAssertNil(defaults.string(forKey: "lastAppliedPresetJSON"))
    }

    func testDirectImportRejectsCurrentNyquistAndStaleOutput() async throws {
        let harness = Harness()
        let state = owner(harness)
        let original = try AutoEQImportParser.parse("Filter 1: ON PK Fc 18000 Hz Gain -6 dB Q 8")
        state.startImport(original, identity: identity("Exact"), autoApply: false, preservePlayback: false)
        try await waitForImport(state)
        harness.rate = 36000
        XCTAssertFalse(state.applyDirect())
        XCTAssertEqual(state.importError, .invalidSampleRate)
        harness.rate = 48000
        harness.uid = "B"
        XCTAssertFalse(state.applyDirect())
        XCTAssertTrue(harness.records.isEmpty)
    }

    nonisolated private static func prepared(
        _ input: AutoEQImportedPreset,
        rate: Double = 48000,
        gain: Float = 1,
        requiresReview: Bool = false
    ) -> AutoEQPreparedPreset {
        func result(_ count: Int) -> AutoEQFitResult {
            AutoEQFitResult(
                gains: [Float](repeating: gain, count: count),
                preamp: -4,
                rms: requiresReview ? 2 : 0,
                maximumError: requiresReview ? 5 : 0,
                sampleRate: rate,
                preampAdjusted: requiresReview
            )
        }
        return AutoEQPreparedPreset(input: input, ten: result(10), thirtyOne: result(31))
    }

    private func waitForImport(_ state: AutoEQState, file: StaticString = #filePath, line: UInt = #line) async throws {
        for _ in 0..<500 {
            if !state.isImporting { return }
            try await Task.sleep(nanoseconds: 1_000_000)
        }
        XCTFail("Import did not finish", file: file, line: line)
    }

    private func waitForGate(_ gate: PreparationGate) async throws {
        for _ in 0..<500 {
            if await gate.started { return }
            try await Task.sleep(nanoseconds: 1_000_000)
        }
        XCTFail("Preparation did not start")
    }

    private func importPreset(_ state: AutoEQState, name: String = "first", autoApply: Bool = true) async throws {
        try state.startImport(input(), identity: identity(name), autoApply: autoApply, preservePlayback: false)
        try await waitForImport(state)
    }

    private func restoreDevice(
        _ state: AutoEQState,
        harness: Harness,
        uid: String,
        revision: UInt64,
        gains: [Float],
        name: String,
        bassBoost: Float = 0
    ) throws {
        harness.uid = uid
        let context = DevicePresetManager.OutputContext(outputUID: uid, revision: revision)
        state.outputChanged(context)
        harness.gains = gains
        harness.mode = gains.count == 10 ? .tenBand : .thirtyOneBand
        harness.preamp = -5
        let json = try String(decoding: JSONEncoder().encode(identity(name)), as: UTF8.self)
        defaults.set(json, forKey: "lastAppliedPresetJSON")
        state.devicePresetApplied(DevicePresetManager.AppliedPreset(
            context: context,
            record: DevicePresetRecord(
                mode: harness.mode.rawValue,
                appliedGains: gains,
                cleanGains: gains,
                preamp: -5,
                bassBoost: bassBoost,
                descriptorJSON: json
            )
        ))
    }

    private func restoreEditedPlayback(
        _ state: AutoEQState,
        harness: Harness,
        mode: AutoEQState.BandMode,
        uid: String = "A",
        revision: UInt64 = 1,
        name: String = "saved"
    ) throws -> [Double] {
        let clean = (0..<mode.audioEngineMode.bandCount).map { Float($0 % 5) - 2 }
        let gains = zip(mode.audioEngineMode.frequencies, clean).map {
            $0.1 + Float(BassBoostCurve.gain(at: Double($0.0), amount: 3))
        }
        try restoreDevice(
            state,
            harness: harness,
            uid: uid,
            revision: revision,
            gains: gains,
            name: name,
            bassBoost: 3
        )
        harness.gains = harness.gains.map { $0 - 0.5 }
        harness.preamp = -9
        harness.enabled = false
        state.synchronizePlayback()
        return clean.map { Double($0) - 0.5 }
    }

    private func assertPlaybackRestore(
        _ state: AutoEQState,
        harness: Harness,
        clean: [Double],
        playback: [Float],
        name: String = "saved",
        persistedDefaults: NSDictionary,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertEqual(state.appliedIdentity, identity(name), file: file, line: line)
        XCTAssertEqual(state.previewIdentity, identity(name), file: file, line: line)
        XCTAssertEqual(state.bandMode.audioEngineMode, harness.mode, file: file, line: line)
        XCTAssertEqual(state.mapped.count, clean.count, file: file, line: line)
        for (actual, expected) in zip(state.mapped.map(\.gain), clean) {
            XCTAssertEqual(actual, expected, accuracy: 0.000001, file: file, line: line)
        }
        XCTAssertEqual(state.bassBoost, 3, file: file, line: line)
        XCTAssertEqual(state.preampDB, -9, file: file, line: line)
        XCTAssertEqual(harness.gains, playback, file: file, line: line)
        XCTAssertEqual(harness.preamp, -9, file: file, line: line)
        XCTAssertFalse(harness.enabled, file: file, line: line)
        XCTAssertFalse(state.importNeedsApply, file: file, line: line)
        XCTAssertTrue(state.importCurveEdited, file: file, line: line)
        XCTAssertNil(state.importError, file: file, line: line)
        XCTAssertEqual(harness.applyCount, 0, file: file, line: line)
        XCTAssertEqual(harness.modeChangeCount, 0, file: file, line: line)
        XCTAssertEqual(harness.preampChangeCount, 0, file: file, line: line)
        XCTAssertEqual(harness.enableCount, 0, file: file, line: line)
        XCTAssertTrue(harness.saved.isEmpty, file: file, line: line)
        XCTAssertTrue(harness.records.isEmpty, file: file, line: line)
        XCTAssertEqual(
            NSDictionary(dictionary: defaults.persistentDomain(forName: suiteName) ?? [:]),
            persistedDefaults,
            file: file,
            line: line
        )
    }

    func testPlaybackRestoreKeepsManualCurveAndPreampWithoutApplyingInEitherMode() async throws {
        for mode in [AutoEQState.BandMode.ten, .thirtyOne] {
            let harness = Harness()
            let state = owner(harness, prepare: { Self.prepared($0, rate: $1, gain: -6, requiresReview: true) })
            let clean = try restoreEditedPlayback(state, harness: harness, mode: mode)
            let playback = harness.gains
            let persistedDefaults = NSDictionary(dictionary: defaults.persistentDomain(forName: suiteName) ?? [:])
            harness.limit = nil
            let source = try input()
            state.startImport(source, identity: identity("saved"), autoApply: false, preservePlayback: true)
            try await waitForImport(state)
            assertPlaybackRestore(
                state, harness: harness, clean: clean, playback: playback, persistedDefaults: persistedDefaults
            )
            XCTAssertFalse(state.isImporting)
            XCTAssertEqual(state.parsed.map(\.freq), source.displayBands.map(\.freq))
            XCTAssertEqual(state.parsed.map(\.gain), source.displayBands.map(\.gain))
            XCTAssertEqual(state.parsed.map(\.q), source.displayBands.map(\.q))
            XCTAssertEqual(state.parsed.map(\.type), source.displayBands.map(\.type))
            XCTAssertEqual(
                try XCTUnwrap(state.preparedImport).result(for: mode.audioEngineMode).gains,
                Array(repeating: -6, count: mode.audioEngineMode.bandCount)
            )
            harness.limit = -3
            XCTAssertTrue(state.apply())
            for (actual, expected) in zip(harness.gains, playback) {
                XCTAssertEqual(actual, expected, accuracy: 0.000001)
            }
            XCTAssertEqual(harness.preamp, -9)
            XCTAssertEqual(harness.applyCount, 1)
            XCTAssertEqual(harness.enableCount, 1)
            XCTAssertEqual(harness.saved.count, 1)
            XCTAssertEqual(harness.records.count, 1)
            XCTAssertEqual(harness.records.last?.1, "A")
            for (actual, expected) in try zip(XCTUnwrap(harness.saved.last).1, clean) {
                XCTAssertEqual(Double(actual), expected, accuracy: 0.000001)
            }
        }
    }

    func testPlaybackRestoreFromClosedSessionCannotReplaceReopenedPreparation() async throws {
        for mode in [AutoEQState.BandMode.ten, .thirtyOne] {
            let harness = Harness()
            let oldGate = PreparationGate()
            let currentGate = PreparationGate()
            let state = owner(harness, prepare: { input, _ in
                try await (input.preamp == -4 ? oldGate : currentGate).prepare()
            })
            let clean = try restoreEditedPlayback(state, harness: harness, mode: mode)
            let playback = harness.gains
            let persistedDefaults = NSDictionary(dictionary: defaults.persistentDomain(forName: suiteName) ?? [:])
            try state.startImport(input(), identity: identity("closed"), autoApply: false, preservePlayback: true)
            try await waitForGate(oldGate)
            state.close()
            state.open()
            let currentInput = try AutoEQImportParser.parse("Preamp: -5 dB\nFilter 1: ON PK Fc 2000 Hz Gain 2 dB Q 1")
            state.startImport(currentInput, identity: identity("saved"), autoApply: false, preservePlayback: true)
            try await waitForGate(currentGate)
            try await oldGate.complete(Self.prepared(input(), gain: -6))
            try await Task.sleep(nanoseconds: 10_000_000)
            XCTAssertTrue(state.isImporting)
            XCTAssertNil(state.preparedImport)
            assertPlaybackRestore(
                state, harness: harness, clean: clean, playback: playback, persistedDefaults: persistedDefaults
            )
            await currentGate.complete(Self.prepared(currentInput, gain: -5))
            try await waitForImport(state)
            assertPlaybackRestore(
                state, harness: harness, clean: clean, playback: playback, persistedDefaults: persistedDefaults
            )
            XCTAssertEqual(state.parsed.map(\.freq), currentInput.displayBands.map(\.freq))
            XCTAssertEqual(state.parsed.map(\.gain), currentInput.displayBands.map(\.gain))
            XCTAssertEqual(state.parsed.map(\.q), currentInput.displayBands.map(\.q))
            XCTAssertEqual(state.parsed.map(\.type), currentInput.displayBands.map(\.type))
            XCTAssertEqual(
                try XCTUnwrap(state.preparedImport).result(for: mode.audioEngineMode).gains,
                Array(repeating: -5, count: mode.audioEngineMode.bandCount)
            )
        }
    }

    func testPlaybackRestoreFromPreviousOutputCannotReplaceCurrentDevice() async throws {
        for mode in [AutoEQState.BandMode.ten, .thirtyOne] {
            let harness = Harness()
            let gate = PreparationGate()
            let state = owner(harness, prepare: { _, _ in try await gate.prepare() })
            _ = try restoreEditedPlayback(state, harness: harness, mode: mode)
            try state.startImport(input(), identity: identity("old A"), autoApply: false, preservePlayback: true)
            try await waitForGate(gate)
            let clean = try restoreEditedPlayback(
                state, harness: harness, mode: mode, uid: "B", revision: 2, name: "B"
            )
            let playback = harness.gains
            let persistedDefaults = NSDictionary(dictionary: defaults.persistentDomain(forName: suiteName) ?? [:])
            try await gate.complete(Self.prepared(input(), gain: -6))
            try await Task.sleep(nanoseconds: 10_000_000)
            assertPlaybackRestore(
                state, harness: harness, clean: clean, playback: playback, name: "B",
                persistedDefaults: persistedDefaults
            )
            XCTAssertFalse(state.isImporting)
            XCTAssertNil(state.preparedImport)
        }
    }

    func testCancelledPlaybackRestoreCannotClearNewRequestOrAdoptOldFit() async throws {
        for mode in [AutoEQState.BandMode.ten, .thirtyOne] {
            let harness = Harness()
            let gate = PreparationGate()
            let state = owner(harness, prepare: { _, _ in try await gate.prepare() })
            let clean = try restoreEditedPlayback(state, harness: harness, mode: mode)
            let playback = harness.gains
            let persistedDefaults = NSDictionary(dictionary: defaults.persistentDomain(forName: suiteName) ?? [:])
            try state.startImport(input(), identity: identity("cancelled"), autoApply: false, preservePlayback: true)
            try await waitForGate(gate)
            state.cancelPending()
            let current = state.beginRequest()
            try await gate.complete(Self.prepared(input(), gain: -6))
            try await Task.sleep(nanoseconds: 10_000_000)
            XCTAssertTrue(state.isImporting)
            XCTAssertTrue(state.isCurrent(current))
            XCTAssertNil(state.preparedImport)
            assertPlaybackRestore(
                state, harness: harness, clean: clean, playback: playback, persistedDefaults: persistedDefaults
            )
            state.finishFetch(current)
            XCTAssertFalse(state.isImporting)
            assertPlaybackRestore(
                state, harness: harness, clean: clean, playback: playback, persistedDefaults: persistedDefaults
            )
        }
    }

    func testSameModeDeviceSwitchAdoptsNewGainsAndIdentity() throws {
        let harness = Harness()
        let state = owner(harness)
        try restoreDevice(
            state,
            harness: harness,
            uid: "A",
            revision: 1,
            gains: Array(repeating: 1, count: 10),
            name: "A"
        )
        try restoreDevice(
            state,
            harness: harness,
            uid: "B",
            revision: 2,
            gains: Array(repeating: 3, count: 10),
            name: "B"
        )
        XCTAssertEqual(state.mapped.map(\.gain), Array(repeating: 3, count: 10))
        XCTAssertEqual(state.activePresetName, "B")
        XCTAssertEqual(state.preampDB, -5)
        XCTAssertEqual(harness.applyCount, 0)
    }

    func testSameDescriptorDeviceSwitchStillAdoptsDifferentGains() throws {
        let harness = Harness()
        let state = owner(harness)
        try restoreDevice(
            state,
            harness: harness,
            uid: "A",
            revision: 1,
            gains: Array(repeating: 1, count: 31),
            name: "same"
        )
        try restoreDevice(
            state,
            harness: harness,
            uid: "B",
            revision: 2,
            gains: Array(repeating: -2, count: 31),
            name: "same"
        )
        XCTAssertEqual(state.bandMode, .thirtyOne)
        XCTAssertEqual(state.mapped.map(\.gain), Array(repeating: -2, count: 31))
        XCTAssertEqual(harness.applyCount, 0)
    }

    func testFlatFallbackClearsOldIdentityAndBassWithoutApplyingAgain() throws {
        let harness = Harness()
        let state = owner(harness)
        try restoreDevice(
            state,
            harness: harness,
            uid: "A",
            revision: 1,
            gains: Array(repeating: 4, count: 10),
            name: "A",
            bassBoost: 2
        )
        harness.uid = "B"
        let context = DevicePresetManager.OutputContext(outputUID: "B", revision: 2)
        state.outputChanged(context)
        harness.gains = Array(repeating: 0, count: 10)
        harness.preamp = 0
        defaults.removeObject(forKey: "lastAppliedPresetJSON")
        state.devicePresetApplied(DevicePresetManager.AppliedPreset(context: context, record: nil))
        XCTAssertNil(state.appliedIdentity)
        XCTAssertNil(state.previewIdentity)
        XCTAssertTrue(state.parsed.isEmpty)
        XCTAssertEqual(state.bassBoost, 0)
        XCTAssertEqual(state.mapped.map(\.gain), Array(repeating: 0, count: 10))
        XCTAssertEqual(harness.applyCount, 0)
    }

    func testLatePreparationFromAPreventsReplayAfterSwitchToB() async throws {
        let harness = Harness()
        let gate = PreparationGate()
        let state = owner(harness, prepare: { _, _ in try await gate.prepare() })
        try state.startImport(input(), identity: identity("pending A"), autoApply: true, preservePlayback: false)
        try await waitForGate(gate)
        try restoreDevice(
            state,
            harness: harness,
            uid: "B",
            revision: 1,
            gains: Array(repeating: -2, count: 10),
            name: "B"
        )
        try await gate.complete(Self.prepared(input()))
        try await Task.sleep(nanoseconds: 10_000_000)
        XCTAssertEqual(state.activePresetName, "B")
        XCTAssertEqual(state.mapped.map(\.gain), Array(repeating: -2, count: 10))
        XCTAssertEqual(harness.applyCount, 0)
        XCTAssertFalse(state.isImporting)
    }

    func testPendingDebounceFromAPreventsReplayAfterSwitchToB() async throws {
        let harness = Harness()
        let state = owner(harness)
        try await importPreset(state)
        state.editBand(at: 0, gain: 7)
        state.scheduleApply(delay: 20_000_000)
        let before = harness.applyCount
        try restoreDevice(
            state,
            harness: harness,
            uid: "B",
            revision: 1,
            gains: Array(repeating: 2, count: 10),
            name: "B"
        )
        try await Task.sleep(nanoseconds: 40_000_000)
        XCTAssertEqual(harness.gains, Array(repeating: 2, count: 10))
        XCTAssertEqual(harness.applyCount, before)
    }

    func testDisabledAutoSwitchCancelsPendingWithoutChangingPlaybackIdentity() async throws {
        let harness = Harness()
        let state = owner(harness)
        try await importPreset(state)
        let original = harness.gains
        let originalIdentity = state.appliedIdentity
        let request = state.beginRequest()
        harness.uid = "B"
        state.outputChanged(DevicePresetManager.OutputContext(outputUID: "B", revision: 1))
        XCTAssertFalse(state.isCurrent(request))
        XCTAssertFalse(state.isImporting)
        XCTAssertEqual(harness.gains, original)
        XCTAssertEqual(state.appliedIdentity, originalIdentity)
        XCTAssertEqual(harness.applyCount, 1)
    }

    func testCancelledBassDraftUsesAppliedBassAfterCloseAndDisabledSwitch() async throws {
        for close in [true, false] {
            let harness = Harness()
            let state = owner(harness)
            try await importPreset(state)
            state.setBassBoost(2)
            XCTAssertTrue(state.apply())
            let playback = harness.gains
            let before = harness.applyCount
            state.setBassBoost(6)
            if close {
                state.close()
            } else {
                harness.uid = "B"
                state.outputChanged(DevicePresetManager.OutputContext(outputUID: "B", revision: 1))
            }
            try await Task.sleep(nanoseconds: 65_000_000)
            XCTAssertEqual(state.bassBoost, 2)
            XCTAssertEqual(harness.gains, playback)
            XCTAssertEqual(harness.applyCount, before)
            for gain in state.mapped.map(\.gain) {
                XCTAssertEqual(gain, 1, accuracy: 0.000001)
            }
        }
    }

    func testLostUIDOrChangedRateFinishesStaleFetchWithoutBusyState() {
        let harness = Harness()
        let state = owner(harness)
        var request = state.beginRequest()
        harness.uid = nil
        state.finishFetch(request)
        XCTAssertFalse(state.isImporting)
        XCTAssertFalse(state.isCurrent(request))
        harness.uid = "A"
        request = state.beginRequest()
        harness.rate = 96000
        state.finishFetch(request)
        XCTAssertFalse(state.isImporting)
        XCTAssertFalse(state.isCurrent(request))
    }

    func testNonfiniteRateCannotLeaveImportBusy() throws {
        let harness = Harness()
        harness.rate = .nan
        let state = owner(harness)
        try state.startImport(input(), identity: identity("invalid rate"), autoApply: true, preservePlayback: false)
        XCTAssertFalse(state.isImporting)
        XCTAssertNil(state.previewIdentity)
        XCTAssertEqual(harness.applyCount, 0)
    }

    func testNewRequestIsNotCancelledByOldFetchCompletion() {
        let harness = Harness()
        let state = owner(harness)
        let old = state.beginRequest()
        let current = state.beginRequest()
        state.finishFetch(old)
        XCTAssertTrue(state.isImporting)
        XCTAssertTrue(state.isCurrent(current))
        state.cancelPending()
    }

    func testManualChangeDuringFetchRequiresExplicitApply() async throws {
        let harness = Harness()
        let state = owner(harness)
        let request = state.beginRequest()
        harness.gains[0] = 6
        harness.preamp = -8
        try state.startImport(
            input(),
            identity: identity("new"),
            autoApply: true,
            preservePlayback: false,
            request: request
        )
        try await waitForImport(state)
        XCTAssertTrue(state.importNeedsApply)
        XCTAssertEqual(harness.gains[0], 6)
        XCTAssertEqual(harness.preamp, -8)
        XCTAssertNil(state.appliedIdentity)
        XCTAssertEqual(state.previewIdentity?.name, "new")
        XCTAssertTrue(state.apply())
        XCTAssertEqual(state.activePresetName, "new")
    }

    func testManualMappedEditCancelsPreparationAndKeepsUserGain() async throws {
        let harness = Harness()
        let gate = PreparationGate()
        let state = owner(harness, prepare: { _, _ in try await gate.prepare() })
        try state.startImport(input(), identity: identity("pending"), autoApply: true, preservePlayback: false)
        try await waitForGate(gate)
        state.editBand(at: 0, gain: 6)
        XCTAssertFalse(state.isImporting)
        try await gate.complete(Self.prepared(input()))
        try await Task.sleep(nanoseconds: 45_000_000)
        XCTAssertEqual(harness.gains[0], 6)
        XCTAssertNil(state.appliedIdentity)
        XCTAssertNil(state.previewIdentity)
        XCTAssertEqual(harness.applyCount, 1)
    }

    func testManualBassEditCancelsPreparationAndDoesNotAdoptPendingIdentity() async throws {
        let harness = Harness()
        let gate = PreparationGate()
        let state = owner(harness, prepare: { _, _ in try await gate.prepare() })
        try state.startImport(input(), identity: identity("pending"), autoApply: true, preservePlayback: false)
        try await waitForGate(gate)
        state.setBassBoost(3)
        try await gate.complete(Self.prepared(input()))
        try await Task.sleep(nanoseconds: 65_000_000)
        XCTAssertEqual(state.bassBoost, 3)
        XCTAssertNil(state.appliedIdentity)
        XCTAssertNil(state.previewIdentity)
        XCTAssertGreaterThan(harness.gains[0], 2)
        XCTAssertEqual(harness.applyCount, 1)
    }

    func testRequiresApplyMetadataDoesNotBlockSafeAutoapply() async throws {
        let harness = Harness()
        let state = owner(harness, prepare: { Self.prepared($0, rate: $1, requiresReview: true) })
        try await importPreset(state)
        XCTAssertTrue(try XCTUnwrap(state.preparedImport).ten.requiresApply)
        XCTAssertFalse(state.importNeedsApply)
        XCTAssertEqual(harness.gains, Array(repeating: 1, count: 10))
        XCTAssertEqual(state.activePresetName, "first")
    }

    func testDisabledModeChangePreviewsWithoutMutatingEngineUntilApply() async throws {
        let harness = Harness()
        let state = owner(harness)
        try await importPreset(state)
        harness.enabled = false
        let before = harness.applyCount
        let modeChangesBefore = harness.modeChangeCount
        state.selectBandMode(.thirtyOne)
        XCTAssertEqual(harness.mode, .tenBand)
        XCTAssertEqual(harness.modeChangeCount, modeChangesBefore)
        XCTAssertEqual(state.bandMode, .thirtyOne)
        XCTAssertEqual(state.mapped.count, 31)
        XCTAssertTrue(state.importNeedsApply)
        XCTAssertFalse(harness.enabled)
        XCTAssertEqual(harness.applyCount, before)
        harness.gains = Array(repeating: 2, count: 31)
        state.synchronizePlayback()
        XCTAssertEqual(state.mapped.map(\.gain), Array(repeating: 1, count: 31))
        XCTAssertTrue(state.apply())
        XCTAssertEqual(harness.mode, .thirtyOneBand)
        XCTAssertEqual(harness.modeChangeCount, modeChangesBefore + 1)
        XCTAssertEqual(harness.gains, Array(repeating: 1, count: 31))
        XCTAssertTrue(harness.enabled)
    }

    func testModeChangeCannotBypassExistingManualConflictReview() async throws {
        let harness = Harness()
        let state = owner(harness)
        let request = state.beginRequest()
        harness.gains[0] = 8
        try state.startImport(
            input(),
            identity: identity("pending"),
            autoApply: true,
            preservePlayback: false,
            request: request
        )
        try await waitForImport(state)
        XCTAssertTrue(state.importNeedsApply)
        state.selectBandMode(.thirtyOne)
        XCTAssertEqual(state.mapped.count, 31)
        XCTAssertTrue(state.importNeedsApply)
        XCTAssertEqual(harness.gains[0], 8)
        XCTAssertEqual(harness.applyCount, 0)
        XCTAssertNil(state.appliedIdentity)
    }

    func testModeHeadroomFailureKeepsMatchingPreviewBandCount() async throws {
        let harness = Harness()
        let state = owner(harness)
        try await importPreset(state)
        harness.limit = nil
        let before = harness.applyCount
        let modeChangesBefore = harness.modeChangeCount
        state.selectBandMode(.thirtyOne)
        XCTAssertEqual(harness.mode, .tenBand)
        XCTAssertEqual(harness.modeChangeCount, modeChangesBefore)
        XCTAssertEqual(state.bandMode, .thirtyOne)
        XCTAssertEqual(state.mapped.count, 31)
        XCTAssertTrue(state.importNeedsApply)
        XCTAssertEqual(state.importError, .insufficientHeadroom)
        XCTAssertEqual(harness.applyCount, before)
        XCTAssertEqual(state.activePresetName, "first")
    }

    func testManualModeChangeWithoutPreparedImportUsesEngineMode() {
        let harness = Harness()
        let state = owner(harness)

        XCTAssertNil(state.preparedImport)
        state.selectBandMode(.thirtyOne)

        XCTAssertEqual(harness.mode, .thirtyOneBand)
        XCTAssertEqual(harness.modeChangeCount, 1)
        XCTAssertEqual(state.bandMode, .thirtyOne)
    }

    func testClosingBlockedModePreviewDiscardsIt() async throws {
        let harness = Harness()
        let state = owner(harness)
        try await importPreset(state)
        harness.enabled = false
        let savedBefore = harness.saved.count

        state.selectBandMode(.thirtyOne)
        XCTAssertEqual(state.bandMode, .thirtyOne)
        XCTAssertEqual(harness.mode, .tenBand)

        state.close()

        XCTAssertEqual(state.bandMode, .ten)
        XCTAssertEqual(harness.mode, .tenBand)
        XCTAssertEqual(harness.saved.count, savedBefore)
    }

    func testFailedApplyKeepsAppliedIdentityAndPersistenceWhilePreviewIsSeparate() async throws {
        let harness = Harness()
        let state = owner(harness)
        try await importPreset(state)
        let descriptor = defaults.string(forKey: "lastAppliedPresetJSON")
        try await importPreset(state, name: "preview", autoApply: false)
        harness.limit = nil
        XCTAssertFalse(state.apply())
        XCTAssertEqual(state.activePresetName, "first")
        XCTAssertEqual(state.previewIdentity?.name, "preview")
        XCTAssertEqual(defaults.string(forKey: "lastAppliedPresetJSON"), descriptor)
        XCTAssertEqual(harness.applyCount, 1)
        XCTAssertEqual(harness.records.count, 1)
    }

    func testFailedPreparationKeepsAppliedAndEditableState() async throws {
        let harness = Harness()
        let state = owner(harness, prepare: { input, rate in
            if input.preamp == -10 { throw AutoEQImportError.invalidSource }
            return Self.prepared(input, rate: rate)
        })
        try await importPreset(state)
        let before = state.mapped.map(\.gain)
        let invalid = try AutoEQImportParser.parse("Preamp: -10 dB\nGraphicEQ: 20 0; 1000 2; 20000 0")
        XCTAssertNil(invalid.directFilters)
        state.startImport(invalid, identity: identity("bad"), autoApply: true, preservePlayback: false)
        try await waitForImport(state)
        XCTAssertEqual(state.activePresetName, "first")
        XCTAssertEqual(state.previewIdentity?.name, "first")
        XCTAssertEqual(state.mapped.map(\.gain), before)
        XCTAssertEqual(state.importError, .invalidSource)
    }

    func testCloseCancelsLateImportAndRestoresAppliedPreview() async throws {
        let harness = Harness()
        let gate = PreparationGate()
        let state = owner(harness, prepare: { _, _ in try await gate.prepare() })
        try state.startImport(input(), identity: identity("late"), autoApply: true, preservePlayback: false)
        try await waitForGate(gate)
        state.close()
        try await gate.complete(Self.prepared(input()))
        try await Task.sleep(nanoseconds: 10_000_000)
        XCTAssertNil(state.appliedIdentity)
        XCTAssertNil(state.previewIdentity)
        XCTAssertFalse(state.isImporting)
        XCTAssertEqual(harness.applyCount, 0)
    }

    func testDeferredFetchAndPreparationCannotStartAfterCloseOrReopen() async throws {
        let harness = Harness()
        let state = owner(harness)
        let oldSession = state.open()
        let oldRequest = state.beginRequest()
        state.close()
        XCTAssertFalse(state.isOpen(oldSession))
        var started = false
        await state.fetch(oldRequest) { _ in started = true }
        XCTAssertFalse(started)
        try state.startImport(input(), identity: identity("closed"), autoApply: true, preservePlayback: false)
        XCTAssertFalse(state.isImporting)
        let newSession = state.open()
        XCTAssertNotEqual(oldSession, newSession)
        await state.fetch(oldRequest) { _ in started = true }
        XCTAssertFalse(started)
        XCTAssertNil(state.previewIdentity)
        try await importPreset(state, name: "current session")
        XCTAssertEqual(state.activePresetName, "current session")
        XCTAssertEqual(harness.applyCount, 1)
    }

    func testExternalResetCancelsUnappliedBassDraftAndSynchronizesPlayback() async throws {
        let harness = Harness()
        let state = owner(harness)
        try await importPreset(state)
        state.setBassBoost(2)
        XCTAssertTrue(state.apply())
        state.setBassBoost(6)
        harness.gains = harness.gains.map { $0 - 0.5 }
        harness.preamp = -9
        state.synchronizePlayback()
        let resetGains = harness.gains
        let before = harness.applyCount
        try await Task.sleep(nanoseconds: 65_000_000)
        XCTAssertEqual(harness.gains, resetGains)
        XCTAssertEqual(harness.applyCount, before)
        XCTAssertEqual(state.bassBoost, 2)
        XCTAssertEqual(state.preampDB, -9)
        for gain in state.mapped.map(\.gain) {
            XCTAssertEqual(gain, 0.5, accuracy: 0.000001)
        }
    }

    func testRestoreFlatPlaybackClearsAppliedBassAndCancelsPendingBassChange() async throws {
        let harness = Harness()
        let state = owner(harness)
        try await importPreset(state)
        state.setBassBoost(2)
        XCTAssertTrue(state.apply())
        state.setBassBoost(6)

        harness.gains = harness.gains.map { _ in 0 }
        harness.preamp = 0
        state.restoreFlatPlayback()
        let applyCount = harness.applyCount
        try await Task.sleep(nanoseconds: 65_000_000)

        XCTAssertNil(state.activePresetName)
        XCTAssertEqual(state.bassBoost, 0)
        XCTAssertEqual(state.preampDB, 0)
        XCTAssertTrue(state.mapped.allSatisfy { $0.gain == 0 })
        XCTAssertEqual(harness.applyCount, applyCount)
    }

    func testSampleRateChangeRejectsLateImportAndDebounce() async throws {
        let harness = Harness()
        let gate = PreparationGate()
        let state = owner(harness, prepare: { _, _ in try await gate.prepare() })
        try state.startImport(input(), identity: identity("old rate"), autoApply: true, preservePlayback: false)
        try await waitForGate(gate)
        harness.rate = 96000
        try await gate.complete(Self.prepared(input(), rate: 48000))
        try await waitForImport(state)
        XCTAssertNil(state.previewIdentity)
        XCTAssertEqual(harness.applyCount, 0)
        state.scheduleApply(delay: 10_000_000)
        harness.rate = 48000
        try await Task.sleep(nanoseconds: 25_000_000)
        XCTAssertEqual(harness.applyCount, 0)
    }

    func testBassDoesNotAccumulateInEitherModeOrAfterReopen() async throws {
        for mode in [AutoEQState.BandMode.ten, .thirtyOne] {
            let harness = Harness()
            harness.mode = mode.audioEngineMode
            harness.gains = Array(repeating: 0, count: mode.audioEngineMode.bandCount)
            let state = owner(harness)
            try await importPreset(state)
            state.setBassBoost(3)
            XCTAssertTrue(state.apply())
            let once = harness.gains
            XCTAssertTrue(state.apply())
            XCTAssertEqual(harness.gains, once)
            XCTAssertEqual(harness.saved.last?.1, Array(repeating: 1, count: mode.audioEngineMode.bandCount))
            state.close()
            state.open()
            XCTAssertTrue(state.apply())
            XCTAssertEqual(harness.gains, once)
            XCTAssertEqual(state.activePresetName, "first")
            XCTAssertEqual(harness.saved.last?.1.count, mode.audioEngineMode.bandCount)
        }
    }

    func testForeignAndOldDeviceEventsCannotReplaceCurrentContext() throws {
        let harness = Harness()
        let state = owner(harness)
        try restoreDevice(
            state,
            harness: harness,
            uid: "B",
            revision: 2,
            gains: Array(repeating: 3, count: 10),
            name: "B"
        )
        state.outputChanged(DevicePresetManager.OutputContext(outputUID: "A", revision: 3))
        state.devicePresetApplied(DevicePresetManager.AppliedPreset(
            context: DevicePresetManager.OutputContext(outputUID: "B", revision: 1), record: nil
        ))
        XCTAssertEqual(state.activePresetName, "B")
        XCTAssertEqual(state.mapped.map(\.gain), Array(repeating: 3, count: 10))
    }

    func testRepeatedApplyAndImportBeforeDeviceEventCannotSaveOldStateToNewOutput() async throws {
        for withContext in [false, true] {
            let harness = Harness()
            let state = owner(harness)
            if withContext {
                state.outputChanged(DevicePresetManager.OutputContext(outputUID: "A", revision: 1))
            }
            try await importPreset(state)
            let before = harness.applyCount
            harness.uid = "B"
            XCTAssertFalse(state.apply())
            XCTAssertFalse(state.apply())
            state.close()
            state.open()
            XCTAssertFalse(state.apply())
            try state.startImport(input(), identity: identity("stale B"), autoApply: true, preservePlayback: false)
            XCTAssertFalse(state.isImporting)
            XCTAssertEqual(harness.applyCount, before)
            XCTAssertEqual(harness.records.count, 1)
            XCTAssertEqual(harness.records.first?.1, "A")
            try restoreDevice(
                state,
                harness: harness,
                uid: "B",
                revision: 2,
                gains: Array(repeating: 2, count: 10),
                name: "B"
            )
            XCTAssertTrue(state.apply())
            XCTAssertEqual(harness.records.last?.1, "B")
            XCTAssertEqual(harness.records.last?.0.appliedGains, Array(repeating: 2, count: 10))
        }
    }

    func testHeadroomFailureNeverEnablesOrPersistsPendingPreset() async throws {
        let harness = Harness()
        harness.limit = nil
        harness.enabled = false
        let state = owner(harness)
        try await importPreset(state)
        XCTAssertEqual(state.importError, .insufficientHeadroom)
        XCTAssertEqual(state.previewIdentity?.name, "first")
        XCTAssertTrue(state.canApplyDirect)
        XCTAssertTrue(state.mapped.isEmpty)
        XCTAssertNil(state.appliedIdentity)
        XCTAssertTrue(harness.saved.isEmpty)
        XCTAssertTrue(harness.records.isEmpty)
        XCTAssertFalse(harness.enabled)
        XCTAssertEqual(harness.applyCount, 0)
    }

    private func drainRunLoop() async {
        await withCheckedContinuation { continuation in
            RunLoop.main.perform {
                continuation.resume()
            }
        }
    }

    func testAutoEQOpenedBeforeStartupDiscoveryRecoversOutputContextAndRejectsStaleRequest() async throws {
        let previousManagerDefaults = DevicePresetManager.defaults
        let previousPersistenceDefaults = PresetPersistence.defaults
        DevicePresetManager.defaults = defaults
        PresetPersistence.defaults = defaults
        defer {
            DevicePresetManager.defaults = previousManagerDefaults
            PresetPersistence.defaults = previousPersistenceDefaults
        }

        for initialIsNil in [false, true] {
            defaults.removePersistentDomain(forName: suiteName)
            defaults.set(true, forKey: DevicePresetManager.autoSwitchKey)

            let harness = Harness()
            harness.uid = nil
            let gate = PreparationGate()
            let state = owner(harness, prepare: { input, rate in
                if input.preamp == -4 { return try await gate.prepare() }
                return Self.prepared(input, rate: rate)
            })
            let manager = DevicePresetManager()
            state.bind(to: manager)

            // Pre-discovery async import while outputUID == nil
            try state.startImport(
                input(),
                identity: identity("pre-discovery"),
                autoApply: true,
                preservePlayback: false
            )
            try await waitForGate(gate)

            // If discovery sets outputUID = "A" before DevicePresetManager.bind(), state waits safely until bind seeds
            // A
            if !initialIsNil {
                harness.uid = "A"
                XCTAssertFalse(state.canApplyDirect)
                XCTAssertFalse(state.apply())
            }

            // Startup restores saved preset and discovers device A
            let startupJSON = try String(decoding: JSONEncoder().encode(identity("startup")), as: UTF8.self)
            defaults.set(startupJSON, forKey: "lastAppliedPresetJSON")
            let startupGains = [Float](repeating: 2, count: 10)
            let engine = AudioEngine(defaults: defaults, enableRouting: { _ in true }, disableRouting: { _ in })
            engine.applyEQValues(startupGains)
            engine.setPreampGain(-4)
            harness.gains = startupGains
            harness.preamp = -4

            let mappedB = try DevicePresetRecord(
                mode: EQBandMode.tenBand.rawValue,
                appliedGains: [Float](repeating: -1, count: 10),
                cleanGains: [Float](repeating: -1, count: 10),
                preamp: -2,
                bassBoost: 0,
                descriptorJSON: String(decoding: JSONEncoder().encode(identity("B-preset")), as: UTF8.self)
            )
            manager.recordApply(mappedB, outputUID: "B")

            let subject = CurrentValueSubject<String?, Never>(initialIsNil ? nil : "A")
            if !initialIsNil {
                harness.uid = "A"
            }
            manager.bind(outputUIDs: subject.eraseToAnyPublisher(), engine: engine)
            await drainRunLoop()

            if initialIsNil {
                XCTAssertNil(manager.outputContext)
                XCTAssertEqual(engine.bands.map(\.gain), startupGains)
                harness.uid = "A"
                subject.send("A")
                await drainRunLoop()
            }

            // Initial valid A seeds context without resetting startup preset and cancels stale nil request
            XCTAssertEqual(manager.outputContext, DevicePresetManager.OutputContext(outputUID: "A", revision: 1))
            XCTAssertNil(manager.appliedPreset)
            XCTAssertEqual(engine.bands.map(\.gain), startupGains)
            XCTAssertEqual(state.activePresetName, "startup")

            try await gate.complete(Self.prepared(input(), gain: 5))
            try await Task.sleep(nanoseconds: 10_000_000)
            XCTAssertEqual(state.activePresetName, "startup")
            XCTAssertEqual(harness.applyCount, 0)
            XCTAssertFalse(state.isImporting)

            // Duplicate A must not cancel a live import on A
            let liveGate = PreparationGate()
            let liveState = owner(harness, prepare: { _, _ in try await liveGate.prepare() })
            liveState.bind(to: manager)
            try liveState.startImport(input(), identity: identity("live-A"), autoApply: true, preservePlayback: false)
            try await waitForGate(liveGate)
            subject.send("A")
            await drainRunLoop()
            XCTAssertTrue(liveState.isImporting)
            try await liveGate.complete(Self.prepared(input(), gain: 1.5))
            try await waitForImport(liveState)
            XCTAssertEqual(liveState.activePresetName, "live-A")
            XCTAssertEqual(harness.applyCount, 1)
            XCTAssertEqual(harness.records.last?.1, "A")

            // Now use `state` for A -> B switch & stale request rejection
            let nextInput = try AutoEQImportParser.parse("Preamp: -5 dB\nFilter 1: ON PK Fc 2000 Hz Gain 2 dB Q 1")
            state.startImport(nextInput, identity: identity("user-A"), autoApply: true, preservePlayback: false)
            try await waitForImport(state)
            XCTAssertEqual(state.activePresetName, "user-A")
            XCTAssertEqual(harness.records.last?.1, "A")

            let staleRequest = state.beginRequest()
            harness.uid = "B"
            subject.send("B")
            await drainRunLoop()

            XCTAssertFalse(state.isCurrent(staleRequest))
            XCTAssertFalse(state.isImporting)
            XCTAssertEqual(manager.outputContext, DevicePresetManager.OutputContext(outputUID: "B", revision: 2))
            XCTAssertEqual(manager.appliedPreset?.record, mappedB)
            XCTAssertEqual(engine.bands.map(\.gain), mappedB.appliedGains)
            XCTAssertEqual(state.activePresetName, "B-preset")
        }
    }

    func testReopeningActiveDirectPresetRestoresRealStateAndKeepsPrimaryApplyDirect() async throws {
        let harness = Harness()
        let state = owner(harness)
        let original = try input()
        state.startImport(original, identity: identity("Direct"), autoApply: false, preservePlayback: false)
        try await waitForImport(state)
        XCTAssertTrue(state.applyDirect())
        XCTAssertEqual(harness.direct, original.directFilters)
        XCTAssertEqual(harness.applyCount, 0)

        let beforeToken = state.playbackRestoreToken
        state.close()
        state.open()
        XCTAssertNotEqual(state.playbackRestoreToken, beforeToken)
        XCTAssertTrue(state.canApplyDirect)
        XCTAssertFalse(state.importCurveEdited)
        XCTAssertEqual(state.parsed.map(\.freq), original.displayBands.map(\.freq))
        XCTAssertEqual(state.parsed.map(\.gain), original.displayBands.map(\.gain))

        // Simulated UI restore via restoreLastAppliedPresetUI (preservePlayback: true)
        state.startImport(original, identity: identity("Direct"), autoApply: false, preservePlayback: true)
        try await waitForImport(state)

        XCTAssertFalse(state.importCurveEdited)
        XCTAssertEqual(state.bassBoost, 0)
        XCTAssertEqual(state.preampDB, -4)
        XCTAssertEqual(state.mapped.map(\.gain), Array(repeating: 1, count: 10))
        XCTAssertTrue(primaryAppliesDirect(state))

        // Repeated primary Apply runs applyDirect() and does not fall back to fixed bands
        XCTAssertTrue(state.applyDirect())
        XCTAssertEqual(harness.direct, original.directFilters)
        XCTAssertEqual(harness.applyCount, 0)
        XCTAssertFalse(state.importCurveEdited)
    }

    func testDeviceSwitchToActiveDirectPresetRestoresDirectStateAndRepeatedApplyDoesNotReplaceWithFixed() async throws {
        let harness = Harness()
        let state = owner(harness)
        let directA = try input()
        let directB = try AutoEQImportParser.parse("Preamp: -6 dB\nFilter 1: ON PK Fc 2500 Hz Gain -3 dB Q 2")
        state.startImport(directA, identity: identity("A-direct"), autoApply: false, preservePlayback: false)
        try await waitForImport(state)
        XCTAssertTrue(state.applyDirect())

        // Output switch to B with saved Direct filters
        let beforeToken = state.playbackRestoreToken
        harness.uid = "B"
        let contextB = DevicePresetManager.OutputContext(outputUID: "B", revision: 2)
        state.outputChanged(contextB)
        harness.direct = directB.directFilters
        harness.preamp = -6
        harness.gains = Array(repeating: 0, count: 10)
        let jsonB = try String(decoding: JSONEncoder().encode(identity("B-direct")), as: UTF8.self)
        defaults.set(jsonB, forKey: "lastAppliedPresetJSON")
        state.devicePresetApplied(DevicePresetManager.AppliedPreset(
            context: contextB,
            record: DevicePresetRecord(
                mode: EQBandMode.tenBand.rawValue,
                appliedGains: Array(repeating: 0, count: 10),
                cleanGains: Array(repeating: 0, count: 10),
                preamp: -6,
                bassBoost: 0,
                descriptorJSON: jsonB,
                directFilters: directB.directFilters
            )
        ))

        XCTAssertNotEqual(state.playbackRestoreToken, beforeToken)
        XCTAssertEqual(state.activePresetName, "B-direct")
        XCTAssertTrue(state.canApplyDirect)
        XCTAssertFalse(state.importCurveEdited)
        XCTAssertEqual(state.parsed.map(\.freq), directB.displayBands.map(\.freq))
        XCTAssertEqual(state.parsed.map(\.gain), directB.displayBands.map(\.gain))
        XCTAssertTrue(primaryAppliesDirect(state))

        // Even after full UI re-hydration with preservePlayback: true, primary Apply stays Direct
        state.startImport(directB, identity: identity("B-direct"), autoApply: false, preservePlayback: true)
        try await waitForImport(state)
        XCTAssertFalse(state.importCurveEdited)
        XCTAssertEqual(state.mapped.map(\.gain), Array(repeating: 1, count: 10))
        XCTAssertTrue(primaryAppliesDirect(state))
        XCTAssertTrue(state.applyDirect())
        XCTAssertEqual(harness.direct, directB.directFilters)
        XCTAssertEqual(harness.applyCount, 0)

        // Explicit user 10/31 selection and fixed curve edits still switch out of Direct intentionally
        state.selectBandMode(.thirtyOne)
        XCTAssertEqual(state.bandMode, .thirtyOne)
        XCTAssertEqual(harness.mode, .thirtyOneBand)
        XCTAssertEqual(state.mapped.count, 31)
        XCTAssertEqual(harness.applyCount, 1)
        XCTAssertNil(harness.direct)
        XCTAssertTrue(state.canApplyDirect)
        XCTAssertFalse(state.importCurveEdited)
        XCTAssertFalse(primaryAppliesDirect(state))

        XCTAssertTrue(state.applyDirect())
        XCTAssertTrue(primaryAppliesDirect(state))
        state.editBand(at: 0, gain: 4)
        XCTAssertTrue(state.importCurveEdited)
        XCTAssertFalse(state.fixedApplySelected)
        XCTAssertFalse(primaryAppliesDirect(state))
    }

    func testRepeatedDirectApplyAfterFailedFitKeepsPrimaryApplyDirect() async throws {
        let harness = Harness()
        let state = owner(harness, prepare: { _, _ in throw AutoEQImportError.insufficientHeadroom })
        let original = try input()
        state.startImport(original, identity: identity("DirectOnly"), autoApply: false, preservePlayback: false)
        try await waitForImport(state)

        XCTAssertTrue(primaryAppliesDirect(state))
        XCTAssertTrue(state.applyDirect())
        XCTAssertFalse(state.importCurveEdited)
        XCTAssertTrue(primaryAppliesDirect(state))
        XCTAssertTrue(state.applyDirect())
        XCTAssertEqual(harness.applyCount, 0)
        XCTAssertEqual(harness.direct, original.directFilters)
    }

    func testExplicitFixedApplyKeepsDirectAsAnAlternative() async throws {
        let harness = Harness()
        let state = owner(harness)
        try await importPreset(state, autoApply: false)
        XCTAssertTrue(state.applyDirect())
        XCTAssertTrue(primaryAppliesDirect(state))

        XCTAssertTrue(state.applyFixed())
        XCTAssertNil(harness.direct)
        XCTAssertTrue(state.canApplyDirect)
        XCTAssertFalse(primaryAppliesDirect(state))

        XCTAssertTrue(state.applyDirect())
        XCTAssertTrue(primaryAppliesDirect(state))
    }

    func testFailedFetchAndFitPreserveMatchingRestoredDirectPreview() async throws {
        let harness = Harness()
        let original = try input()
        harness.direct = original.directFilters
        harness.preamp = -4
        let restored = identity("Restored")
        let descriptor = try JSONEncoder().encode(restored)
        defaults.set(String(bytes: descriptor, encoding: .utf8), forKey: "lastAppliedPresetJSON")
        let state = owner(harness, prepare: { _, _ in throw AutoEQImportError.invalidSource })
        XCTAssertTrue(primaryAppliesDirect(state))

        let request = state.beginRequest(preservePlayback: true)
        await state.fetch(request) { request in
            state.report(AutoEQImportError.invalidSource, request: request)
        }
        XCTAssertTrue(primaryAppliesDirect(state))
        XCTAssertEqual(state.directPreviewName, restored.name)

        let hydration = try AutoEQImportParser.parse("Preamp: -6 dB\nFilter 1: ON PK Fc 2500 Hz Gain -3 dB Q 2")
        state.startImport(hydration, identity: restored, autoApply: false, preservePlayback: true)
        try await waitForImport(state)
        XCTAssertEqual(state.importError, .invalidSource)
        XCTAssertTrue(primaryAppliesDirect(state))
        XCTAssertEqual(state.parsed.map(\.freq), original.displayBands.map(\.freq))
        XCTAssertTrue(state.applyDirect())
        XCTAssertEqual(harness.direct, original.directFilters)
    }

    func testFailedHydrationCannotRestoreMismatchedOrSupersededDirectPreview() async throws {
        let harness = Harness()
        let original = try input()
        let restored = identity("Restored")
        let descriptor = try JSONEncoder().encode(restored)
        defaults.set(String(bytes: descriptor, encoding: .utf8), forKey: "lastAppliedPresetJSON")
        harness.direct = original.directFilters
        let state = owner(harness)

        let mismatch = state.beginRequest(preservePlayback: true)
        harness.direct = nil
        state.finishFetch(mismatch)
        XCTAssertFalse(state.canApplyDirect)

        harness.direct = original.directFilters
        state.restorePlayback()
        let oldRequest = state.beginRequest(preservePlayback: true)
        let newRequest = state.beginRequest()
        state.finishFetch(oldRequest)
        XCTAssertTrue(state.isCurrent(newRequest))
        state.finishFetch(newRequest)
        XCTAssertFalse(state.canApplyDirect)

        state.restorePlayback()
        let oldOutput = state.beginRequest(preservePlayback: true)
        harness.uid = "B"
        harness.direct = nil
        state.outputChanged(.init(outputUID: "B", revision: 2))
        await state.fetch(oldOutput) { _ in XCTFail("Stale hydration started after output change") }
        state.finishFetch(oldOutput)
        XCTAssertFalse(state.canApplyDirect)
    }

    func testNewDirectFitFailureClearsPreviousPresetDraftAndKeepsNewDirectAvailable() async throws {
        let harness = Harness()
        let state = owner(harness, prepare: { input, rate in
            if input.preamp == -6 { throw AutoEQImportError.insufficientHeadroom }
            return Self.prepared(input, rate: rate)
        })
        try await importPreset(state, name: "A", autoApply: false)
        state.editBand(at: 0, gain: 4)
        state.setBassBoost(3)
        XCTAssertTrue(state.applyFixed())
        XCTAssertEqual(state.appliedIdentity?.name, "A")

        let next = try AutoEQImportParser.parse("Preamp: -6 dB\nFilter 1: ON PK Fc 2500 Hz Gain -3 dB Q 2")
        state.startImport(next, identity: identity("B"), autoApply: true, preservePlayback: false)
        try await waitForImport(state)

        XCTAssertEqual(state.importError, .insufficientHeadroom)
        XCTAssertEqual(state.appliedIdentity?.name, "A")
        XCTAssertEqual(state.previewIdentity?.name, "B")
        XCTAssertEqual(state.parsed.map(\.freq), next.displayBands.map(\.freq))
        XCTAssertNil(state.preparedImport)
        XCTAssertTrue(state.mapped.isEmpty)
        XCTAssertEqual(state.bassBoost, 0)
        XCTAssertEqual(state.preampDB, -6)
        XCTAssertTrue(primaryAppliesDirect(state))
        XCTAssertTrue(state.applyDirect())
        XCTAssertEqual(harness.direct, next.directFilters)
        XCTAssertEqual(state.appliedIdentity?.name, "B")
    }
}
