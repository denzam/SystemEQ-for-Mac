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
