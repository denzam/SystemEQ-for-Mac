//
//  QRCalibrationSessionControllerTests.swift
//  SystemEQ for MacTests
//

import Foundation
@testable import SystemEQ_for_Mac
import XCTest

private actor ControllerSource: QRCalibrationSessionSourcing {
    let material: QRCalibrationSessionMaterial
    private var calls = 0

    init(_ material: QRCalibrationSessionMaterial) {
        self.material = material
    }

    func acquireSession() async throws -> QRCalibrationSessionMaterial {
        calls += 1
        return material
    }

    func callCount() -> Int {
        calls
    }
}

private actor ControllerCloser: QRCalibrationSessionClosing {
    private var closed = 0
    private var shouldBlock = false
    private var closeWaiter: CheckedContinuation<Void, Never>?

    func blockNextClose() {
        shouldBlock = true
    }

    func closeIsWaiting() -> Bool {
        closeWaiter != nil
    }

    func releaseClose() {
        shouldBlock = false
        closeWaiter?.resume()
        closeWaiter = nil
    }

    func closeSession(_ material: QRCalibrationSessionMaterial) async {
        if shouldBlock {
            await withCheckedContinuation { closeWaiter = $0 }
        }
        closed += 1
    }

    func count() -> Int {
        closed
    }
}

private struct ControllerVerifier: QRCalibrationRouteVerifying {
    func preflight(_ material: QRCalibrationSessionMaterial) async -> QRCalibrationRouteDecision {
        .allowed
    }

    func verify(
        _ material: QRCalibrationSessionMaterial,
        evidence: QRTransportEvidence
    ) async -> QRCalibrationRouteDecision {
        .allowed
    }
}

@MainActor
private final class ControllerBridge: QRCalibrationBridge {
    var onResult: QRCalibrationBridge.ResultHandler?
    var onError: QRCalibrationBridge.ErrorHandler?
    var onPairingLink: (@MainActor (URL) -> Void)?
    var onTransportEvidence: (@MainActor (QRTransportEvidence) -> Void)?
    var onRecordingStarted: (@MainActor (String, Int64) -> Void)?
    private(set) var closeCount = 0
    private var receiver: QRMeasurementReceiver?
    private var measurementId: String?

    func start(_ configuration: QRWebKitBridgeConfiguration) async throws {
        guard let receiver else {
            throw QRWebKitBridgeError.invalidConfiguration
        }
        measurementId = configuration.measurementId
        try await receiver.begin(
            pairingId: configuration.pairingId,
            measurementId: configuration.measurementId,
            expiresAt: configuration.expiresAt,
            userApproved: configuration.userApproved
        )
    }

    func attach(receiver: QRMeasurementReceiver) {
        self.receiver = receiver
    }

    func close() {
        closeCount += 1
    }

    func setTransportConfirmed(_ confirmed: Bool) {}

    func recordingStartConfirmed() {}

    func emitPairingLink(_ url: URL) {
        onPairingLink?(url)
    }

    func emitConnected() throws {
        try onTransportEvidence?(QRTransportEvidence(
            measurementId: XCTUnwrap(measurementId),
            generation: 1,
            pairId: "current",
            pairState: "succeeded",
            nominated: true,
            protocolName: "udp",
            localType: "host",
            remoteType: "host",
            relayCandidates: 0,
            transportCount: 1,
            selectedTransportCount: 1,
            dtlsState: "connected"
        ))
    }
}

@MainActor
final class QRCalibrationSessionControllerTests: XCTestCase {
    private func material() -> QRCalibrationSessionMaterial {
        QRCalibrationSessionMaterial(
            relayOrigin: URL(string: "https://127.0.0.1:8443")!,
            relaySessionId: String(repeating: "s", count: 22),
            macBearer: String(repeating: "m", count: 43),
            phoneBearer: String(repeating: "p", count: 43),
            phonePageURL: URL(string: "https://phone.test/stage3a/peer.html")!,
            sampleRate: 48000,
            expiresAt: Date().addingTimeInterval(60),
            networkScope: "fixture-loopback",
            relayCertificateSHA256: nil
        )
    }

    func testFeatureOffAndMissingDependenciesCreateNoCoordinator() async {
        let disabled = QRCalibrationSessionController(featureEnabled: { false })
        await disabled.start()
        XCTAssertEqual(disabled.state, .failed(.notConfigured))
        XCTAssertFalse(disabled.isCoordinatorCreated)
        XCTAssertNil(disabled.qrImage)

        let enabledWithoutDependencies = QRCalibrationSessionController(featureEnabled: { true })
        await enabledWithoutDependencies.start()
        XCTAssertEqual(enabledWithoutDependencies.state, .failed(.notConfigured))
        XCTAssertFalse(enabledWithoutDependencies.isCoordinatorCreated)
        XCTAssertTrue(enabledWithoutDependencies.qrImage == nil)
    }

    func testEnabledControllerShowsQRAndClosesWithCancel() async throws {
        let source = ControllerSource(material())
        let closer = ControllerCloser()
        let bridge = ControllerBridge()
        let dependencies = QRCalibrationSessionDependencies(
            source: source,
            closer: closer,
            routeVerifier: ControllerVerifier(),
            bridgeFactory: { receiver in
                bridge.attach(receiver: receiver)
                return bridge
            }
        )
        let controller = QRCalibrationSessionController(
            dependencies: dependencies,
            featureEnabled: { true }
        )
        await controller.start()
        XCTAssertTrue(controller.isCoordinatorCreated)
        XCTAssertEqual(controller.state.redactedDescription, "preparing")

        try bridge
            .emitPairingLink(XCTUnwrap(URL(string: "https://phone.test/stage3a/peer.html?role=phone#s3q1.secret")))
        try await waitForState(controller) {
            if case .waitingForPhone = $0 { return true }
            return false
        }
        XCTAssertNotNil(controller.qrImage)
        XCTAssertFalse(controller.canAllowTestSignal)
        XCTAssertNil(controller.result)

        await controller.stop()
        XCTAssertEqual(controller.state, .cancelled)
        XCTAssertNil(controller.qrImage)
        XCTAssertEqual(bridge.closeCount, 1)
        let closeCount = await closer.count()
        XCTAssertEqual(closeCount, 1)
    }

    func testCanRestartAfterBridgeFailure() async {
        let source = ControllerSource(material())
        let closer = ControllerCloser()
        let (controller, bridge) = makeController(source: source, closer: closer)
        await controller.start()
        bridge.onError?(.transportLost)
        XCTAssertEqual(controller.state, .failed(.bridge(.transportLost)))
        await controller.start()
        let calls = await source.callCount()
        XCTAssertEqual(calls, 2)
        XCTAssertEqual(controller.state, .preparing)
        await controller.stop()
    }

    func testConnectedPhoneHidesQRAndEarlyAllowDoesNotDiscardSession() async throws {
        let source = ControllerSource(material())
        let closer = ControllerCloser()
        let (controller, bridge) = makeController(source: source, closer: closer)
        await controller.start()
        try bridge
            .emitPairingLink(XCTUnwrap(URL(string: "https://phone.test/stage3a/peer.html?role=phone#s3q1.secret")))
        XCTAssertNotNil(controller.qrImage)
        try bridge.emitConnected()
        XCTAssertNil(controller.qrImage)
        await controller.allowTestSignal()
        XCTAssertEqual(controller.state, .phoneConnected)
        await controller.stop()
        let closed = await closer.count()
        XCTAssertEqual(closed, 1)
    }

    func testResetClosesOldSessionBeforeStartingReplacement() async throws {
        let source = ControllerSource(material())
        let closer = ControllerCloser()
        let (controller, _) = makeController(source: source, closer: closer)
        await controller.start()
        await closer.blockNextClose()
        let reset = Task { await controller.resetForFeatureOff() }
        for _ in 0..<100 {
            if await closer.closeIsWaiting() { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let closeIsWaiting = await closer.closeIsWaiting()
        XCTAssertTrue(closeIsWaiting)
        let restart = Task { await controller.start() }
        try await Task.sleep(for: .milliseconds(60))
        let callsBeforeCleanup = await source.callCount()
        XCTAssertEqual(callsBeforeCleanup, 1)
        await closer.releaseClose()
        await reset.value
        await restart.value
        let callsAfterCleanup = await source.callCount()
        XCTAssertEqual(callsAfterCleanup, 2)
        XCTAssertEqual(controller.state, .preparing)
        await controller.stop()
    }

    private func makeController(
        source: ControllerSource,
        closer: ControllerCloser
    ) -> (QRCalibrationSessionController, ControllerBridge) {
        let bridge = ControllerBridge()
        let controller = QRCalibrationSessionController(
            dependencies: QRCalibrationSessionDependencies(
                source: source,
                closer: closer,
                routeVerifier: ControllerVerifier(),
                bridgeFactory: { receiver in
                    bridge.attach(receiver: receiver)
                    return bridge
                }
            ),
            featureEnabled: { true }
        )
        return (controller, bridge)
    }

    private func waitForState(
        _ controller: QRCalibrationSessionController,
        timeout: TimeInterval = 2,
        _ predicate: (QRCalibrationSessionState) -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if predicate(controller.state) {
                return
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("controller state timeout: \(controller.state.redactedDescription)")
    }
}

@MainActor
final class QRCalibrationResultMapperTests: XCTestCase {
    func testDeviationsMapsValidBandsMarksThresholdAndFiltersInvalidEntries() {
        let result = PhoneMicAnalysisResult(
            sampleRate: 48000,
            durationSeconds: 5.5,
            syncOffsetSeconds: 0.2,
            peakLevel: 0.4,
            clipped: false,
            noiseFloorDbfs: -65,
            signalRmsDbfs: -20,
            snrDb: 45,
            bandsHz: [63, 125, 250, 0, -100, .nan, 1000],
            rawDb: Array(repeating: -10, count: 7),
            relativeDb: [-2.1, 3.49, 3.5, 4.0, 5.0, 2.0, .infinity],
            smoothedDb: Array(repeating: 0, count: 7),
            suggestions: [],
            warnings: []
        )

        let mapped = QRCalibrationResultMapper.deviations(from: result)
        XCTAssertEqual(mapped, [
            QRCalibrationBandDeviation(frequencyHz: 63, relativeDb: -2.1, isPeak: false),
            QRCalibrationBandDeviation(frequencyHz: 125, relativeDb: 3.49, isPeak: false),
            QRCalibrationBandDeviation(frequencyHz: 250, relativeDb: 3.5, isPeak: true)
        ])
    }

    func testResonancesAndNotchFiltersHandleSeverityAndRejectInvalidSuggestions() {
        let suggestions = [
            PhoneMicSuggestion(frequencyHz: 63, excessDb: 4.2, recommendedGainDb: -3.5, qFactor: 4.0),
            PhoneMicSuggestion(frequencyHz: 125, excessDb: 5.0, recommendedGainDb: -4.2, qFactor: 5.0),
            PhoneMicSuggestion(frequencyHz: 250, excessDb: 7.0, recommendedGainDb: -5.5, qFactor: 6.0),
            PhoneMicSuggestion(frequencyHz: 500, excessDb: 10.5, recommendedGainDb: -8.0, qFactor: 8.0),
            PhoneMicSuggestion(frequencyHz: 0, excessDb: 6.0, recommendedGainDb: -4.0, qFactor: 4.0),
            PhoneMicSuggestion(frequencyHz: 1000, excessDb: .nan, recommendedGainDb: -4.0, qFactor: 0),
            PhoneMicSuggestion(frequencyHz: 1e40, excessDb: 5.0, recommendedGainDb: -3.0, qFactor: 4.0)
        ]

        let resonances = QRCalibrationResultMapper.resonances(from: suggestions, label: "QR")
        XCTAssertEqual(resonances.map(\.frequency), [63, 125, 250, 500])
        XCTAssertEqual(resonances.map(\.severity), [.mild, .moderate, .severe, .extreme])
        XCTAssertEqual(resonances.first?.description, "+4.2 dB (QR)")

        let validSuggestions = QRCalibrationResultMapper.validSuggestions(from: suggestions)
        XCTAssertEqual(validSuggestions.map(\.frequencyHz), [63, 125, 250, 500])

        let filters = QRCalibrationResultMapper.notchFilters(from: suggestions, label: "QR")
        XCTAssertEqual(filters.map(\.frequency), [63, 125, 250, 500])
        XCTAssertEqual(filters.map(\.gain), [-3.5, -4.2, -5.5, -8.0])
        XCTAssertEqual(filters.map(\.q), [4.0, 5.0, 6.0, 8.0])
    }

    func testRoomProfileCreatesUpdatesAndRejectsEmptyOrInvalidFilters() {
        let validFilter = NotchFilterConfig(frequency: 125, gain: -4.5, q: 5.0, description: "QR 125 Hz")

        XCTAssertNil(
            QRCalibrationResultMapper.roomProfile(name: "QR", notes: "empty", filters: [], existing: nil)
        )

        let invalidFilter = NotchFilterConfig(frequency: 125, gain: .nan, q: 0, description: "bad")
        XCTAssertNil(
            QRCalibrationResultMapper.roomProfile(name: "QR", notes: "bad", filters: [invalidFilter], existing: nil)
        )

        let created = QRCalibrationResultMapper.roomProfile(
            name: "Room QR",
            notes: "48000 Hz",
            filters: [validFilter],
            existing: nil
        )
        XCTAssertNotNil(created)
        XCTAssertEqual(created?.type, .roomCorrection)
        XCTAssertEqual(created?.bands.count, 31)
        XCTAssertEqual(created?.notchFilters.count, 1)
        XCTAssertEqual(created?.notchFilters.first?.frequency, 125)

        var existing = CalibrationProfile(
            name: "Existing Room",
            type: .roomCorrection,
            bands: Array(repeating: 1.5, count: 31),
            notes: "old",
            notchFilters: []
        )
        existing.overallGainDB = -2.0

        let replacement = NotchFilterConfig(frequency: 250, gain: -5.0, q: 6.0, description: "QR 250 Hz")
        let updated = QRCalibrationResultMapper.roomProfile(
            name: "Ignored",
            notes: "updated",
            filters: [replacement],
            existing: existing
        )
        XCTAssertEqual(updated?.id, existing.id)
        XCTAssertEqual(updated?.name, "Existing Room")
        XCTAssertEqual(updated?.bands, existing.bands)
        XCTAssertEqual(updated?.overallGainDB, -2.0)
        XCTAssertEqual(updated?.notes, "updated")
        XCTAssertEqual(updated?.notchFilters.map(\.frequency), [250])
    }

    func testCanApplyCorrectionsRejectsClippedLowSnrAndEmptySuggestions() {
        func makeResult(clipped: Bool, snrDb: Double, suggestions: [PhoneMicSuggestion]) -> PhoneMicAnalysisResult {
            PhoneMicAnalysisResult(
                sampleRate: 48000,
                durationSeconds: 5.5,
                syncOffsetSeconds: 0.2,
                peakLevel: clipped ? 1.0 : 0.4,
                clipped: clipped,
                noiseFloorDbfs: -60,
                signalRmsDbfs: -60 + snrDb,
                snrDb: snrDb,
                bandsHz: [125],
                rawDb: [-20],
                relativeDb: [6],
                smoothedDb: [6],
                suggestions: suggestions,
                warnings: []
            )
        }

        let validSuggestion = [PhoneMicSuggestion(frequencyHz: 125, excessDb: 6, recommendedGainDb: -4.5, qFactor: 5)]
        XCTAssertTrue(QRCalibrationResultMapper.canApplyCorrections(
            from: makeResult(clipped: false, snrDb: 20, suggestions: validSuggestion)
        ))
        XCTAssertFalse(QRCalibrationResultMapper.canApplyCorrections(
            from: makeResult(clipped: true, snrDb: 20, suggestions: validSuggestion)
        ))
        XCTAssertFalse(QRCalibrationResultMapper.canApplyCorrections(
            from: makeResult(clipped: false, snrDb: 1.5, suggestions: validSuggestion)
        ))
        XCTAssertFalse(QRCalibrationResultMapper.canApplyCorrections(
            from: makeResult(clipped: false, snrDb: .nan, suggestions: validSuggestion)
        ))
        XCTAssertFalse(QRCalibrationResultMapper.canApplyCorrections(
            from: makeResult(clipped: false, snrDb: 20, suggestions: [])
        ))
    }
}
