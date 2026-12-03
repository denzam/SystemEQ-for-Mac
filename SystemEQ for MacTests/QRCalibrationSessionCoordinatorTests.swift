import Foundation
@preconcurrency @testable import SystemEQ_for_Mac
import XCTest

private enum CoordinatorTestFailure: Error {
    case noMaterial
    case noBridge
    case noConfiguration
    case stateTimeout
}

private actor TestGate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        if isOpen {
            return
        }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }

    func open() {
        isOpen = true
        let current = waiters
        waiters.removeAll()
        for waiter in current {
            waiter.resume()
        }
    }
}

private actor FakeSessionSource: QRCalibrationSessionSourcing {
    private let material: QRCalibrationSessionMaterial?
    private let gate: TestGate?
    private var calls = 0

    init(material: QRCalibrationSessionMaterial?, gate: TestGate? = nil) {
        self.material = material
        self.gate = gate
    }

    func acquireSession() async throws -> QRCalibrationSessionMaterial {
        calls += 1
        if let gate {
            await gate.wait()
        }
        guard let material else {
            throw CoordinatorTestFailure.noMaterial
        }
        return material
    }

    func callCount() -> Int {
        calls
    }
}

private actor FakeSessionCloser: QRCalibrationSessionClosing {
    private var closed: [QRCalibrationSessionMaterial] = []
    private var closeGate: TestGate?

    func setCloseGate(_ gate: TestGate?) {
        closeGate = gate
    }

    func closeSession(_ material: QRCalibrationSessionMaterial) async {
        if let closeGate {
            await closeGate.wait()
        }
        closed.append(material)
    }

    func closeCount() -> Int {
        closed.count
    }
}

private actor FakeRouteVerifier: QRCalibrationRouteVerifying {
    private var preflightDecision: QRCalibrationRouteDecision
    private var verifyDecision: QRCalibrationRouteDecision
    private var preflightCalls = 0
    private var verifyCalls = 0
    private var lastEvidence: QRTransportEvidence?
    private var preflightGate: TestGate?
    private var verifyGate: TestGate?

    init(
        preflight: QRCalibrationRouteDecision = .allowed,
        verify: QRCalibrationRouteDecision = .allowed
    ) {
        preflightDecision = preflight
        verifyDecision = verify
    }

    func preflight(_ material: QRCalibrationSessionMaterial) async -> QRCalibrationRouteDecision {
        preflightCalls += 1
        if let preflightGate {
            await preflightGate.wait()
        }
        return preflightDecision
    }

    func verify(
        _ material: QRCalibrationSessionMaterial,
        evidence: QRTransportEvidence
    ) async -> QRCalibrationRouteDecision {
        verifyCalls += 1
        lastEvidence = evidence
        if let verifyGate {
            await verifyGate.wait()
        }
        return verifyDecision
    }

    func setPreflightGate(_ gate: TestGate?) {
        preflightGate = gate
    }

    func setVerifyGate(_ gate: TestGate?) {
        verifyGate = gate
    }

    func setVerifyDecision(_ decision: QRCalibrationRouteDecision) {
        verifyDecision = decision
    }

    func counts() -> (preflight: Int, verify: Int) {
        (preflightCalls, verifyCalls)
    }

    func evidence() -> QRTransportEvidence? {
        lastEvidence
    }
}

@MainActor
private final class FakeCalibrationBridge: QRCalibrationBridge {
    var onResult: QRCalibrationBridge.ResultHandler?
    var onError: QRCalibrationBridge.ErrorHandler?
    var onPairingLink: (@MainActor (URL) -> Void)?
    var onTransportEvidence: (@MainActor (QRTransportEvidence) -> Void)?
    var onRecordingStarted: (@MainActor (String, Int64) -> Void)?

    let receiver: QRMeasurementReceiver?
    private(set) var startedConfigurations: [QRWebKitBridgeConfiguration] = []
    private(set) var transportConfirmations: [Bool] = []
    private(set) var recordingConfirmations = 0
    private(set) var closeCount = 0
    private var isClosed = false
    var startGate: TestGate?
    var startError: QRWebKitBridgeError?
    var autoSweepOnTransportConfirmation = false
    private var phoneReadySimulated = false

    init(receiver: QRMeasurementReceiver?) {
        self.receiver = receiver
    }

    func start(_ configuration: QRWebKitBridgeConfiguration) async throws {
        startedConfigurations.append(configuration)
        if let startError {
            throw startError
        }
        guard let receiver, let page = configuration.page else {
            throw CoordinatorTestFailure.noConfiguration
        }
        try await receiver.begin(
            pairingId: configuration.pairingId,
            measurementId: configuration.measurementId,
            expiresAt: configuration.expiresAt,
            userApproved: configuration.userApproved
        )
        _ = page
        if let startGate {
            await startGate.wait()
        }
        if isClosed {
            throw QRWebKitBridgeError.closed
        }
    }

    func close() {
        isClosed = true
        closeCount += 1
        if let startGate {
            Task { await startGate.open() }
        }
    }

    func setTransportConfirmed(_ confirmed: Bool) {
        transportConfirmations.append(confirmed)
        guard confirmed,
              autoSweepOnTransportConfirmation,
              phoneReadySimulated,
              let receiver,
              let configuration = startedConfigurations.last else {
            return
        }
        _ = configuration
        Task {
            try? await simulateSweep()
        }
    }

    func recordingStartConfirmed() {
        recordingConfirmations += 1
    }

    func emitPairingLink(_ url: URL) {
        onPairingLink?(url)
    }

    func emitTransportEvidence(_ evidence: QRTransportEvidence) {
        onTransportEvidence?(evidence)
    }

    func emitResult(_ result: PhoneMicAnalysisResult) {
        onResult?(result)
    }

    func emitError(_ error: QRWebKitBridgeError) {
        onError?(error)
    }

    func simulatePhoneReady() async throws {
        guard let receiver, let configuration = startedConfigurations.last,
              let page = configuration.page else {
            throw CoordinatorTestFailure.noConfiguration
        }
        try await receiver.phoneReady(
            pairingId: configuration.pairingId,
            measurementId: configuration.measurementId,
            sampleRate: page.sampleRate
        )
        phoneReadySimulated = true
    }

    func prepareSweep() async throws -> String {
        guard let receiver, let configuration = startedConfigurations.last else {
            throw CoordinatorTestFailure.noConfiguration
        }
        return try await receiver.permitSweep(
            pairingId: configuration.pairingId,
            measurementId: configuration.measurementId,
            transportConfirmed: true
        )
    }

    func simulateSweep() async throws {
        let token = try await prepareSweep()
        onRecordingStarted?(token, Self.recordingDeadline())
    }

    func simulateRecordingStarted(
        token: String,
        expiresAt: Int64? = nil
    ) {
        onRecordingStarted?(token, expiresAt ?? Self.recordingDeadline())
    }

    private static func recordingDeadline() -> Int64 {
        Int64(Date().addingTimeInterval(5).timeIntervalSince1970 * 1000)
    }

    func simulatePhoneReadyAndSweep() async throws {
        try await simulatePhoneReady()
        try await simulateSweep()
    }

    func evidence() throws -> QRTransportEvidence {
        guard let configuration = startedConfigurations.last else {
            throw CoordinatorTestFailure.noConfiguration
        }
        return QRTransportEvidence(
            measurementId: configuration.measurementId,
            generation: 1,
            pairId: "pair-local",
            pairState: "succeeded",
            nominated: true,
            protocolName: "udp",
            localType: "host",
            remoteType: "host",
            relayCandidates: 0,
            transportCount: 1,
            selectedTransportCount: 1,
            dtlsState: "connected"
        )
    }
}

@MainActor
private final class FakeBridgeFactory {
    private(set) var bridges: [FakeCalibrationBridge] = []
    var startGate: TestGate?
    var startError: QRWebKitBridgeError?

    func make(receiver: QRMeasurementReceiver) -> any QRCalibrationBridge {
        let bridge = FakeCalibrationBridge(receiver: receiver)
        bridge.startGate = startGate
        bridge.startError = startError
        bridges.append(bridge)
        return bridge
    }

    func makeCount() -> Int {
        bridges.count
    }
}

@MainActor
private final class PlaybackRecorder {
    private(set) var rates: [Int] = []

    func record(_ rate: Int) {
        rates.append(rate)
    }
}

@MainActor
final class QRCalibrationSessionCoordinatorTests: XCTestCase {
    private let qrURL = URL(string: "https://phone.test/stage3a/peer.html?role=phone#s3q1.secret.payload")!

    private func material(
        expiresIn: TimeInterval = 60,
        macBearer: String = String(repeating: "m", count: 43),
        phoneBearer: String = String(repeating: "p", count: 43),
        relayCertificateSHA256: String? = nil
    ) -> QRCalibrationSessionMaterial {
        QRCalibrationSessionMaterial(
            relayOrigin: URL(string: "https://127.0.0.1:8443")!,
            relaySessionId: String(repeating: "s", count: 22),
            macBearer: macBearer,
            phoneBearer: phoneBearer,
            phonePageURL: URL(string: "https://phone.test/stage3a/peer.html")!,
            sampleRate: 48000,
            expiresAt: Date().addingTimeInterval(expiresIn),
            networkScope: "fixture-loopback",
            relayCertificateSHA256: relayCertificateSHA256
        )
    }

    private func result(rate: Int = 48000) -> PhoneMicAnalysisResult {
        PhoneMicAnalysisResult(
            sampleRate: rate,
            durationSeconds: 3.89,
            syncOffsetSeconds: 0,
            peakLevel: 0.5,
            clipped: false,
            noiseFloorDbfs: -60,
            signalRmsDbfs: -20,
            snrDb: 40,
            bandsHz: Array(repeating: 1000, count: 20),
            rawDb: Array(repeating: 0, count: 20),
            relativeDb: Array(repeating: 0, count: 20),
            smoothedDb: Array(repeating: 0, count: 20),
            suggestions: [],
            warnings: []
        )
    }

    private func makeCoordinator(
        source: (any QRCalibrationSessionSourcing)?,
        closer: FakeSessionCloser?,
        verifier: FakeRouteVerifier?,
        factory: FakeBridgeFactory,
        playback: PlaybackRecorder,
        acquisitionTimeout: TimeInterval = 5,
        sweepTimeout: TimeInterval = 0.5
    ) -> QRCalibrationSessionCoordinator {
        QRCalibrationSessionCoordinator(
            source: source,
            closer: closer as (any QRCalibrationSessionClosing)?,
            routeVerifier: verifier,
            bridgeFactory: { receiver in factory.make(receiver: receiver) },
            playback: { playback.record($0) },
            acquisitionTimeout: acquisitionTimeout,
            sweepAuthorizationTimeout: sweepTimeout
        )
    }

    private func waitForState(
        _ coordinator: QRCalibrationSessionCoordinator,
        timeout: TimeInterval = 2,
        file: StaticString = #filePath,
        line: UInt = #line,
        _ predicate: (QRCalibrationSessionState) -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if predicate(coordinator.state) {
                return
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("state timeout: \(coordinator.state.redactedDescription)", file: file, line: line)
        throw CoordinatorTestFailure.stateTimeout
    }

    @discardableResult
    private func startToConnected(
        _ coordinator: QRCalibrationSessionCoordinator,
        factory: FakeBridgeFactory,
        verifier: FakeRouteVerifier
    ) async throws -> FakeCalibrationBridge {
        let before = await verifier.counts()
        let startError = await coordinator.start()
        XCTAssertNil(startError)
        let bridge = try XCTUnwrap(factory.bridges.last)
        bridge.emitPairingLink(qrURL)
        try await waitForState(coordinator) {
            if case .waitingForPhone = $0 {
                return true
            }
            return false
        }
        try bridge.emitTransportEvidence(bridge.evidence())
        try await waitForState(coordinator) { $0 == .phoneConnected }
        let after = await verifier.counts()
        XCTAssertEqual(after.preflight, before.preflight + 1)
        return bridge
    }

    private func phoneReady(
        _ coordinator: QRCalibrationSessionCoordinator,
        _ bridge: FakeCalibrationBridge
    ) async throws {
        try await bridge.simulatePhoneReady()
        try await waitForState(coordinator) { $0 == .awaitingSweepPermission }
    }

    private func grant(_ coordinator: QRCalibrationSessionCoordinator) async throws {
        let error = await coordinator.grantSweepPermission()
        XCTAssertNil(error)
        try await waitForState(coordinator) { $0 == .awaitingSweepStart }
    }

    private func assertCloseCount(
        _ closer: FakeSessionCloser,
        _ expected: Int,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        let deadline = Date().addingTimeInterval(1)
        var count = 0
        while Date() < deadline {
            count = await closer.closeCount()
            if count == expected {
                return
            }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(count, expected, file: file, line: line)
    }

    private func assertSourceCalls(
        _ source: FakeSessionSource,
        _ expected: Int,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        let count = await source.callCount()
        XCTAssertEqual(count, expected, file: file, line: line)
    }

    private func assertReceiverClosed(
        _ receiver: QRMeasurementReceiver?,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        guard let receiver else {
            XCTFail("missing receiver", file: file, line: line)
            return
        }
        let deadline = Date().addingTimeInterval(1)
        while Date() < deadline {
            if await receiver.currentPhase == .closed {
                return
            }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        let phase = await receiver.currentPhase
        XCTFail("receiver phase \(phase)", file: file, line: line)
    }

    // MARK: Tests

    func testNormalSessionCompletesAndCleansUp() async throws {
        let source = FakeSessionSource(material: material())
        let closer = FakeSessionCloser()
        let verifier = FakeRouteVerifier()
        let factory = FakeBridgeFactory()
        let playback = PlaybackRecorder()
        let coordinator = makeCoordinator(
            source: source,
            closer: closer,
            verifier: verifier,
            factory: factory,
            playback: playback
        )
        defer { Task { await coordinator.close() } }

        let bridge = try await startToConnected(coordinator, factory: factory, verifier: verifier)
        XCTAssertEqual(coordinator.state.redactedDescription, "phoneConnected")
        XCTAssertTrue(playback.rates.isEmpty)
        XCTAssertTrue(bridge.transportConfirmations.isEmpty)

        try await phoneReady(coordinator, bridge)
        try await grant(coordinator)
        XCTAssertEqual(bridge.transportConfirmations, [true])
        XCTAssertTrue(playback.rates.isEmpty)

        try await bridge.simulateSweep()
        try await waitForState(coordinator) { $0 == .sweeping }
        XCTAssertEqual(playback.rates, [48000])

        let resultClosure = bridge.onResult
        bridge.emitResult(result())
        try await waitForState(coordinator) {
            if case .completed = $0 {
                return true
            }
            return false
        }
        XCTAssertEqual(bridge.closeCount, 1)
        await assertCloseCount(closer, 1)
        await assertReceiverClosed(bridge.receiver)
        XCTAssertEqual(playback.rates, [48000])
        let completed = coordinator.state
        resultClosure?(result())
        XCTAssertEqual(coordinator.state, completed)
        await coordinator.close()
        XCTAssertEqual(bridge.closeCount, 1)
        await assertCloseCount(closer, 1)
    }

    func testRestartAfterCompletionUsesNewIdentifiers() async throws {
        let source = FakeSessionSource(material: material())
        let closer = FakeSessionCloser()
        let verifier = FakeRouteVerifier()
        let factory = FakeBridgeFactory()
        let coordinator = makeCoordinator(
            source: source,
            closer: closer,
            verifier: verifier,
            factory: factory,
            playback: PlaybackRecorder()
        )
        defer { Task { await coordinator.close() } }

        let first = try await startToConnected(coordinator, factory: factory, verifier: verifier)
        try await phoneReady(coordinator, first)
        try await grant(coordinator)
        try await first.simulateSweep()
        try await waitForState(coordinator) { $0 == .sweeping }
        first.emitResult(result())
        try await waitForState(coordinator) {
            if case .completed = $0 {
                return true
            }
            return false
        }

        let second = try await startToConnected(coordinator, factory: factory, verifier: verifier)
        let firstPairing = first.startedConfigurations.first?.pairingId
        let secondPairing = second.startedConfigurations.first?.pairingId
        XCTAssertNotNil(firstPairing)
        XCTAssertNotNil(secondPairing)
        XCTAssertNotEqual(firstPairing, secondPairing)
        XCTAssertEqual(factory.makeCount(), 2)
        XCTAssertEqual(first.closeCount, 1)
        await assertCloseCount(closer, 1)

        try await phoneReady(coordinator, second)
        try await grant(coordinator)
        try await second.simulateSweep()
        try await waitForState(coordinator) { $0 == .sweeping }
        second.emitResult(result())
        try await waitForState(coordinator) {
            if case .completed = $0 {
                return true
            }
            return false
        }
        XCTAssertEqual(second.closeCount, 1)
        await assertCloseCount(closer, 2)
    }

    func testMissingSourceOrRouteRefusesBeforeBridge() async {
        let closer = FakeSessionCloser()
        let factory = FakeBridgeFactory()
        let playback = PlaybackRecorder()
        let noSource = makeCoordinator(
            source: nil,
            closer: closer,
            verifier: FakeRouteVerifier(),
            factory: factory,
            playback: playback
        )
        let error = await noSource.start()
        XCTAssertEqual(error, .notConfigured)
        XCTAssertEqual(noSource.state, .failed(.notConfigured))
        XCTAssertEqual(factory.makeCount(), 0)
        XCTAssertTrue(playback.rates.isEmpty)

        let source = FakeSessionSource(material: material())
        let noRoute = makeCoordinator(
            source: source,
            closer: closer,
            verifier: nil,
            factory: factory,
            playback: playback
        )
        let routeError = await noRoute.start()
        XCTAssertEqual(routeError, .notConfigured)
        XCTAssertEqual(noRoute.state, .failed(.notConfigured))
        XCTAssertEqual(factory.makeCount(), 0)
        await assertSourceCalls(source, 0)

        let noCloserSource = FakeSessionSource(material: material())
        let noCloser = makeCoordinator(
            source: noCloserSource,
            closer: nil,
            verifier: FakeRouteVerifier(),
            factory: factory,
            playback: playback
        )
        let closerError = await noCloser.start()
        XCTAssertEqual(closerError, .notConfigured)
        XCTAssertEqual(noCloser.state, .failed(.notConfigured))
        XCTAssertEqual(factory.makeCount(), 0)
        await assertSourceCalls(noCloserSource, 0)
    }

    func testInvalidOrEqualCredentialsRefuseAndCloseMaterial() async {
        let closer = FakeSessionCloser()
        let factory = FakeBridgeFactory()
        let playback = PlaybackRecorder()

        let equal = FakeSessionSource(material: material(
            macBearer: String(repeating: "x", count: 43),
            phoneBearer: String(repeating: "x", count: 43)
        ))
        let equalCoordinator = makeCoordinator(
            source: equal,
            closer: closer,
            verifier: FakeRouteVerifier(),
            factory: factory,
            playback: playback
        )
        let equalError = await equalCoordinator.start()
        XCTAssertEqual(equalError, .invalidCredentials)
        XCTAssertEqual(equalCoordinator.state, .failed(.invalidCredentials))
        XCTAssertEqual(factory.makeCount(), 0)
        await assertCloseCount(closer, 1)

        let invalid = FakeSessionSource(material: material(
            macBearer: "short",
            phoneBearer: String(repeating: "p", count: 43)
        ))
        let invalidCoordinator = makeCoordinator(
            source: invalid,
            closer: closer,
            verifier: FakeRouteVerifier(),
            factory: factory,
            playback: playback
        )
        let invalidError = await invalidCoordinator.start()
        XCTAssertEqual(invalidError, .invalidSessionMaterial)
        XCTAssertEqual(invalidCoordinator.state, .failed(.invalidSessionMaterial))
        XCTAssertEqual(factory.makeCount(), 0)
        await assertCloseCount(closer, 2)
    }

    func testRelayCertificatePinIsValidatedAndForwarded() async throws {
        let pin = String(repeating: "a", count: 64)
        let source = FakeSessionSource(material: material(relayCertificateSHA256: pin))
        let closer = FakeSessionCloser()
        let verifier = FakeRouteVerifier()
        let factory = FakeBridgeFactory()
        let coordinator = makeCoordinator(
            source: source,
            closer: closer,
            verifier: verifier,
            factory: factory,
            playback: PlaybackRecorder()
        )
        defer { Task { await coordinator.close() } }

        let bridge = try await startToConnected(coordinator, factory: factory, verifier: verifier)
        XCTAssertEqual(
            bridge.startedConfigurations.first?.page?.relayCertificateSHA256,
            pin
        )
        await coordinator.cancel()
        await assertCloseCount(closer, 1)

        let invalidSource = FakeSessionSource(
            material: material(relayCertificateSHA256: "not-a-pin")
        )
        let invalidFactory = FakeBridgeFactory()
        let invalidCoordinator = makeCoordinator(
            source: invalidSource,
            closer: closer,
            verifier: FakeRouteVerifier(),
            factory: invalidFactory,
            playback: PlaybackRecorder()
        )
        let error = await invalidCoordinator.start()
        XCTAssertEqual(error, .invalidSessionMaterial)
        XCTAssertEqual(invalidCoordinator.state, .failed(.invalidSessionMaterial))
        XCTAssertEqual(invalidFactory.makeCount(), 0)
        await assertCloseCount(closer, 2)
    }

    func testLifetimeOverMaximumRefuses() async {
        let source = FakeSessionSource(material: material(expiresIn: 601))
        let closer = FakeSessionCloser()
        let factory = FakeBridgeFactory()
        let coordinator = makeCoordinator(
            source: source,
            closer: closer,
            verifier: FakeRouteVerifier(),
            factory: factory,
            playback: PlaybackRecorder()
        )
        let error = await coordinator.start()
        XCTAssertEqual(error, .invalidSessionMaterial)
        XCTAssertEqual(coordinator.state, .failed(.invalidSessionMaterial))
        XCTAssertEqual(factory.makeCount(), 0)
        await assertCloseCount(closer, 1)
    }

    func testRouteDeniedBeforeBridgeRefuses() async {
        let source = FakeSessionSource(material: material())
        let closer = FakeSessionCloser()
        let verifier = FakeRouteVerifier(preflight: .denied("outside-allowed-network"))
        let factory = FakeBridgeFactory()
        let playback = PlaybackRecorder()
        let coordinator = makeCoordinator(
            source: source,
            closer: closer,
            verifier: verifier,
            factory: factory,
            playback: playback
        )
        let error = await coordinator.start()
        XCTAssertEqual(error, .routeUnavailable("outside-allowed-network"))
        XCTAssertEqual(factory.makeCount(), 0)
        await assertCloseCount(closer, 1)
        XCTAssertTrue(playback.rates.isEmpty)
    }

    func testRouteLossAtSweepDoesNotPlay() async throws {
        let source = FakeSessionSource(material: material())
        let closer = FakeSessionCloser()
        let verifier = FakeRouteVerifier()
        let factory = FakeBridgeFactory()
        let playback = PlaybackRecorder()
        let coordinator = makeCoordinator(
            source: source,
            closer: closer,
            verifier: verifier,
            factory: factory,
            playback: playback
        )
        defer { Task { await coordinator.close() } }
        let bridge = try await startToConnected(coordinator, factory: factory, verifier: verifier)
        try await phoneReady(coordinator, bridge)
        await verifier.setVerifyDecision(.denied("route-changed"))
        let error = await coordinator.grantSweepPermission()
        XCTAssertEqual(error, .routeUnavailable("route-changed"))
        XCTAssertTrue(bridge.transportConfirmations.isEmpty)
        XCTAssertTrue(playback.rates.isEmpty)
        XCTAssertEqual(bridge.closeCount, 1)
        await assertCloseCount(closer, 1)
    }

    func testCancelDuringAcquisitionClosesMaterialWithoutBridge() async throws {
        let gate = TestGate()
        let source = FakeSessionSource(material: material(), gate: gate)
        let closer = FakeSessionCloser()
        let factory = FakeBridgeFactory()
        let coordinator = makeCoordinator(
            source: source,
            closer: closer,
            verifier: FakeRouteVerifier(),
            factory: factory,
            playback: PlaybackRecorder()
        )
        let startTask = Task { await coordinator.start() }
        try await waitForState(coordinator) { $0 == .preparing }
        for _ in 0..<100 {
            if await source.callCount() > 0 {
                break
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        await assertSourceCalls(source, 1)
        await coordinator.cancel()
        XCTAssertEqual(coordinator.state, .cancelled)
        await gate.open()
        _ = await startTask.value
        XCTAssertEqual(factory.makeCount(), 0)
        await assertCloseCount(closer, 1)
    }

    func testCancelDuringBridgeStartClosesBridgeAndMaterial() async throws {
        let gate = TestGate()
        let source = FakeSessionSource(material: material())
        let closer = FakeSessionCloser()
        let factory = FakeBridgeFactory()
        factory.startGate = gate
        let coordinator = makeCoordinator(
            source: source,
            closer: closer,
            verifier: FakeRouteVerifier(),
            factory: factory,
            playback: PlaybackRecorder()
        )
        let startTask = Task { await coordinator.start() }
        for _ in 0..<100 {
            if factory.makeCount() > 0 {
                break
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let bridge = try XCTUnwrap(factory.bridges.first)
        await coordinator.cancel()
        XCTAssertEqual(coordinator.state, .cancelled)
        _ = await startTask.value
        XCTAssertEqual(bridge.closeCount, 1)
        await assertCloseCount(closer, 1)
    }

    func testExternalCancellationDuringBridgeStartClosesBridge() async throws {
        let gate = TestGate()
        let source = FakeSessionSource(material: material())
        let closer = FakeSessionCloser()
        let factory = FakeBridgeFactory()
        factory.startGate = gate
        let coordinator = makeCoordinator(
            source: source,
            closer: closer,
            verifier: FakeRouteVerifier(),
            factory: factory,
            playback: PlaybackRecorder()
        )
        let startTask = Task { await coordinator.start() }
        for _ in 0..<100 {
            if factory.makeCount() > 0 {
                break
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let bridge = try XCTUnwrap(factory.bridges.first)
        startTask.cancel()
        await gate.open()
        let startError = await startTask.value
        XCTAssertEqual(startError, .cancelled)
        XCTAssertEqual(coordinator.state, .cancelled)
        XCTAssertEqual(bridge.closeCount, 1)
        await assertCloseCount(closer, 1)
    }

    func testExpiryDuringBridgeStartClosesBridge() async throws {
        let gate = TestGate()
        let source = FakeSessionSource(material: material(expiresIn: 0.2))
        let closer = FakeSessionCloser()
        let factory = FakeBridgeFactory()
        factory.startGate = gate
        let coordinator = makeCoordinator(
            source: source,
            closer: closer,
            verifier: FakeRouteVerifier(),
            factory: factory,
            playback: PlaybackRecorder()
        )
        let startTask = Task { await coordinator.start() }
        try await waitForState(coordinator, timeout: 2) {
            if case .failed(.sessionExpired) = $0 {
                return true
            }
            return false
        }
        let bridge = try XCTUnwrap(factory.bridges.first)
        XCTAssertEqual(bridge.closeCount, 1)
        await assertCloseCount(closer, 1)
        await gate.open()
        let startError = await startTask.value
        XCTAssertEqual(startError, .sessionExpired)
        XCTAssertEqual(coordinator.state, .failed(.sessionExpired))
    }

    func testSecondStartIsRejectedWhileActive() async throws {
        let source = FakeSessionSource(material: material())
        let closer = FakeSessionCloser()
        let verifier = FakeRouteVerifier()
        let factory = FakeBridgeFactory()
        let coordinator = makeCoordinator(
            source: source,
            closer: closer,
            verifier: verifier,
            factory: factory,
            playback: PlaybackRecorder()
        )
        defer { Task { await coordinator.close() } }
        let bridge = try await startToConnected(coordinator, factory: factory, verifier: verifier)
        let second = await coordinator.start()
        XCTAssertEqual(second, .alreadyRunning)
        XCTAssertEqual(coordinator.state, .phoneConnected)
        XCTAssertEqual(factory.makeCount(), 1)
        XCTAssertEqual(bridge.closeCount, 0)
    }

    func testStaleCallbacksAfterReplacementAreIgnored() async throws {
        let source = FakeSessionSource(material: material())
        let closer = FakeSessionCloser()
        let verifier = FakeRouteVerifier()
        let factory = FakeBridgeFactory()
        let playback = PlaybackRecorder()
        let coordinator = makeCoordinator(
            source: source,
            closer: closer,
            verifier: verifier,
            factory: factory,
            playback: playback
        )
        defer { Task { await coordinator.close() } }

        let first = try await startToConnected(coordinator, factory: factory, verifier: verifier)
        let staleLink = first.onPairingLink
        let staleEvidence = first.onTransportEvidence
        let staleResult = first.onResult
        let staleError = first.onError
        await coordinator.cancel()
        XCTAssertEqual(coordinator.state, .cancelled)

        let second = try await startToConnected(coordinator, factory: factory, verifier: verifier)
        staleLink?(qrURL)
        try staleEvidence?(second.evidence())
        staleResult?(result())
        staleError?(.transportLost)
        XCTAssertEqual(coordinator.state, .phoneConnected)
        XCTAssertEqual(factory.makeCount(), 2)
        XCTAssertNotEqual(first.startedConfigurations.first?.pairingId, second.startedConfigurations.first?.pairingId)

        try await phoneReady(coordinator, second)
        try await grant(coordinator)
        try await second.simulateSweep()
        try await waitForState(coordinator) { $0 == .sweeping }
        second.emitResult(result())
        try await waitForState(coordinator) {
            if case .completed = $0 {
                return true
            }
            return false
        }
        XCTAssertEqual(first.closeCount, 1)
        XCTAssertEqual(second.closeCount, 1)
        await assertCloseCount(closer, 2)
    }

    func testLateTransportWhilePermissionIsPendingIsIgnored() async throws {
        let gate = TestGate()
        let source = FakeSessionSource(material: material())
        let closer = FakeSessionCloser()
        let verifier = FakeRouteVerifier()
        let factory = FakeBridgeFactory()
        let coordinator = makeCoordinator(
            source: source,
            closer: closer,
            verifier: verifier,
            factory: factory,
            playback: PlaybackRecorder()
        )
        defer { Task { await coordinator.close() } }
        let bridge = try await startToConnected(coordinator, factory: factory, verifier: verifier)
        try await phoneReady(coordinator, bridge)
        await verifier.setVerifyGate(gate)
        let permission = Task { await coordinator.grantSweepPermission() }
        for _ in 0..<100 {
            let counts = await verifier.counts()
            if counts.verify > 0 {
                break
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(coordinator.state, .awaitingSweepPermission)
        let late = try QRTransportEvidence(
            measurementId: XCTUnwrap(bridge.startedConfigurations.first?.measurementId),
            generation: 2,
            pairId: "late-pair",
            pairState: "succeeded",
            nominated: true,
            protocolName: "udp",
            localType: "host",
            remoteType: "host",
            relayCandidates: 0,
            transportCount: 1,
            selectedTransportCount: 1,
            dtlsState: "connected"
        )
        bridge.emitTransportEvidence(late)
        XCTAssertEqual(coordinator.state, .awaitingSweepPermission)
        await gate.open()
        let permissionError = await permission.value
        XCTAssertNil(permissionError)
        try await waitForState(coordinator) { $0 == .awaitingSweepStart }
        let usedEvidence = await verifier.evidence()
        XCTAssertEqual(usedEvidence?.pairId, "pair-local")
    }

    func testLateTransportAndPermissionAfterCancelAreRejected() async throws {
        let source = FakeSessionSource(material: material())
        let closer = FakeSessionCloser()
        let verifier = FakeRouteVerifier()
        let factory = FakeBridgeFactory()
        let playback = PlaybackRecorder()
        let coordinator = makeCoordinator(
            source: source,
            closer: closer,
            verifier: verifier,
            factory: factory,
            playback: playback
        )
        let bridge = try await startToConnected(coordinator, factory: factory, verifier: verifier)
        let staleEvidence = bridge.onTransportEvidence
        await coordinator.cancel()
        try staleEvidence?(bridge.evidence())
        XCTAssertEqual(coordinator.state, .cancelled)
        let latePermission = await coordinator.grantSweepPermission()
        XCTAssertEqual(latePermission, .invalidState)
        XCTAssertTrue(bridge.transportConfirmations.isEmpty)
        XCTAssertTrue(playback.rates.isEmpty)
    }

    func testRecordingStartBeforePermissionIsIgnoredAndNeverRecorded() async throws {
        let source = FakeSessionSource(material: material())
        let closer = FakeSessionCloser()
        let verifier = FakeRouteVerifier()
        let factory = FakeBridgeFactory()
        let playback = PlaybackRecorder()
        let coordinator = makeCoordinator(
            source: source,
            closer: closer,
            verifier: verifier,
            factory: factory,
            playback: playback
        )
        let bridge = try await startToConnected(coordinator, factory: factory, verifier: verifier)
        try await phoneReady(coordinator, bridge)
        try await bridge.simulateSweep()
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(coordinator.state, .awaitingSweepPermission)
        XCTAssertTrue(playback.rates.isEmpty)
        XCTAssertEqual(bridge.recordingConfirmations, 0)
        await coordinator.cancel()
        XCTAssertEqual(bridge.closeCount, 1)
        await assertCloseCount(closer, 1)
    }

    func testSweepStartTimeoutFailsWithoutPlayback() async throws {
        let source = FakeSessionSource(material: material())
        let closer = FakeSessionCloser()
        let verifier = FakeRouteVerifier()
        let factory = FakeBridgeFactory()
        let playback = PlaybackRecorder()
        let coordinator = makeCoordinator(
            source: source,
            closer: closer,
            verifier: verifier,
            factory: factory,
            playback: playback,
            sweepTimeout: 0.2
        )
        let bridge = try await startToConnected(coordinator, factory: factory, verifier: verifier)
        try await phoneReady(coordinator, bridge)
        try await grant(coordinator)
        try await waitForState(coordinator, timeout: 2) {
            if case .failed(.sweepStartTimedOut) = $0 {
                return true
            }
            return false
        }
        XCTAssertTrue(playback.rates.isEmpty)
        XCTAssertEqual(bridge.closeCount, 1)
        await assertCloseCount(closer, 1)
    }

    func testAcquisitionTimeoutCreatesNoBridge() async throws {
        let gate = TestGate()
        let source = FakeSessionSource(material: material(), gate: gate)
        let closer = FakeSessionCloser()
        let factory = FakeBridgeFactory()
        let coordinator = makeCoordinator(
            source: source,
            closer: closer,
            verifier: FakeRouteVerifier(),
            factory: factory,
            playback: PlaybackRecorder(),
            acquisitionTimeout: 0.2
        )
        let returned = expectation(description: "start returns before the delayed source")
        let startTask = Task {
            let error = await coordinator.start()
            returned.fulfill()
            return error
        }
        try await waitForState(coordinator, timeout: 2) {
            if case .failed(.acquisitionTimedOut) = $0 {
                return true
            }
            return false
        }
        XCTAssertEqual(factory.makeCount(), 0)
        await assertCloseCount(closer, 0)
        await fulfillment(of: [returned], timeout: 0.5)
        await gate.open()
        let startError = await startTask.value
        XCTAssertEqual(startError, .acquisitionTimedOut)
        XCTAssertEqual(coordinator.state, .failed(.acquisitionTimedOut))
        await assertCloseCount(closer, 1)
    }

    func testInvalidResultSampleRateFails() async throws {
        let source = FakeSessionSource(material: material())
        let closer = FakeSessionCloser()
        let verifier = FakeRouteVerifier()
        let factory = FakeBridgeFactory()
        let coordinator = makeCoordinator(
            source: source,
            closer: closer,
            verifier: verifier,
            factory: factory,
            playback: PlaybackRecorder()
        )
        let bridge = try await startToConnected(coordinator, factory: factory, verifier: verifier)
        try await phoneReady(coordinator, bridge)
        try await grant(coordinator)
        try await bridge.simulateSweep()
        try await waitForState(coordinator) { $0 == .sweeping }
        bridge.emitResult(result(rate: 44100))
        try await waitForState(coordinator) {
            if case .failed(.invalidResult) = $0 {
                return true
            }
            return false
        }
        XCTAssertEqual(bridge.closeCount, 1)
        await assertCloseCount(closer, 1)
    }

    func testTransportLossFailsWithoutResult() async throws {
        let source = FakeSessionSource(material: material())
        let closer = FakeSessionCloser()
        let verifier = FakeRouteVerifier()
        let factory = FakeBridgeFactory()
        let playback = PlaybackRecorder()
        let coordinator = makeCoordinator(
            source: source,
            closer: closer,
            verifier: verifier,
            factory: factory,
            playback: playback
        )
        let bridge = try await startToConnected(coordinator, factory: factory, verifier: verifier)
        try await phoneReady(coordinator, bridge)
        bridge.emitError(.transportLost)
        try await waitForState(coordinator) {
            if case .failed(.bridge(.transportLost)) = $0 {
                return true
            }
            return false
        }
        XCTAssertTrue(playback.rates.isEmpty)
        XCTAssertEqual(bridge.closeCount, 1)
        await assertCloseCount(closer, 1)
    }

    func testEarlyResultFailsCurrentSession() async throws {
        let source = FakeSessionSource(material: material())
        let closer = FakeSessionCloser()
        let verifier = FakeRouteVerifier()
        let factory = FakeBridgeFactory()
        let playback = PlaybackRecorder()
        let coordinator = makeCoordinator(
            source: source,
            closer: closer,
            verifier: verifier,
            factory: factory,
            playback: playback
        )
        let bridge = try await startToConnected(coordinator, factory: factory, verifier: verifier)
        bridge.emitResult(result())
        try await waitForState(coordinator) {
            if case .failed(.unexpectedResult) = $0 {
                return true
            }
            return false
        }
        XCTAssertTrue(playback.rates.isEmpty)
        XCTAssertEqual(bridge.closeCount, 1)
        await assertCloseCount(closer, 1)
    }

    func testPreflightTimeoutReturnsBeforeVerifierCompletes() async {
        let gate = TestGate()
        let closer = FakeSessionCloser()
        let verifier = FakeRouteVerifier()
        await verifier.setPreflightGate(gate)
        let factory = FakeBridgeFactory()
        let coordinator = makeCoordinator(
            source: FakeSessionSource(material: material()),
            closer: closer,
            verifier: verifier,
            factory: factory,
            playback: PlaybackRecorder(),
            sweepTimeout: 0.1
        )
        let returned = expectation(description: "preflight times out while the verifier is still waiting")
        let start = Task {
            let error = await coordinator.start()
            returned.fulfill()
            return error
        }
        await fulfillment(of: [returned], timeout: 0.7)
        await gate.open()
        let error = await start.value
        XCTAssertEqual(error, .routeUnavailable("route-timeout"))
        XCTAssertEqual(factory.makeCount(), 0)
        await assertCloseCount(closer, 1)
    }

    func testCancelDuringPreflightClosesMaterialWithoutBridge() async throws {
        let gate = TestGate()
        let source = FakeSessionSource(material: material())
        let closer = FakeSessionCloser()
        let verifier = FakeRouteVerifier()
        await verifier.setPreflightGate(gate)
        let factory = FakeBridgeFactory()
        let coordinator = makeCoordinator(
            source: source,
            closer: closer,
            verifier: verifier,
            factory: factory,
            playback: PlaybackRecorder()
        )
        let startTask = Task { await coordinator.start() }
        for _ in 0..<100 {
            let counts = await verifier.counts()
            if counts.preflight > 0 {
                break
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        await coordinator.cancel()
        XCTAssertEqual(coordinator.state, .cancelled)
        await gate.open()
        let startError = await startTask.value
        XCTAssertEqual(startError, .cancelled)
        XCTAssertEqual(factory.makeCount(), 0)
        await assertCloseCount(closer, 1)
    }

    func testCancelDuringRouteVerificationClosesBridge() async throws {
        let gate = TestGate()
        let source = FakeSessionSource(material: material())
        let closer = FakeSessionCloser()
        let verifier = FakeRouteVerifier()
        let factory = FakeBridgeFactory()
        let playback = PlaybackRecorder()
        let coordinator = makeCoordinator(
            source: source,
            closer: closer,
            verifier: verifier,
            factory: factory,
            playback: playback
        )
        let bridge = try await startToConnected(coordinator, factory: factory, verifier: verifier)
        try await phoneReady(coordinator, bridge)
        await verifier.setVerifyGate(gate)
        let returned = expectation(description: "permission returns before the delayed verifier")
        let permission = Task {
            let error = await coordinator.grantSweepPermission()
            returned.fulfill()
            return error
        }
        for _ in 0..<100 {
            let counts = await verifier.counts()
            if counts.verify > 0 {
                break
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        await coordinator.cancel()
        XCTAssertEqual(coordinator.state, .cancelled)
        await fulfillment(of: [returned], timeout: 0.5)
        await gate.open()
        let permissionError = await permission.value
        XCTAssertEqual(permissionError, .cancelled)
        XCTAssertEqual(bridge.closeCount, 1)
        XCTAssertTrue(playback.rates.isEmpty)
        await assertCloseCount(closer, 1)
    }

    func testExpiryDuringAcquisitionClosesMaterial() async throws {
        let gate = TestGate()
        let source = FakeSessionSource(material: material(expiresIn: 0.2), gate: gate)
        let closer = FakeSessionCloser()
        let factory = FakeBridgeFactory()
        let coordinator = makeCoordinator(
            source: source,
            closer: closer,
            verifier: FakeRouteVerifier(),
            factory: factory,
            playback: PlaybackRecorder(),
            acquisitionTimeout: 2
        )
        let startTask = Task { await coordinator.start() }
        for _ in 0..<100 {
            if await source.callCount() > 0 {
                break
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        try await Task.sleep(nanoseconds: 300_000_000)
        await gate.open()
        let startError = await startTask.value
        XCTAssertEqual(startError, .sessionExpired)
        XCTAssertEqual(coordinator.state, .failed(.sessionExpired))
        XCTAssertEqual(factory.makeCount(), 0)
        await assertCloseCount(closer, 1)
    }

    func testExternalCancellationDuringRouteVerificationCloses() async throws {
        let gate = TestGate()
        let source = FakeSessionSource(material: material())
        let closer = FakeSessionCloser()
        let verifier = FakeRouteVerifier()
        let factory = FakeBridgeFactory()
        let playback = PlaybackRecorder()
        let coordinator = makeCoordinator(
            source: source,
            closer: closer,
            verifier: verifier,
            factory: factory,
            playback: playback
        )
        let bridge = try await startToConnected(coordinator, factory: factory, verifier: verifier)
        try await phoneReady(coordinator, bridge)
        await verifier.setVerifyGate(gate)
        let permission = Task { await coordinator.grantSweepPermission() }
        for _ in 0..<100 {
            let counts = await verifier.counts()
            if counts.verify > 0 {
                break
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        permission.cancel()
        await gate.open()
        let permissionError = await permission.value
        XCTAssertEqual(permissionError, .cancelled)
        XCTAssertEqual(coordinator.state, .cancelled)
        XCTAssertEqual(bridge.closeCount, 1)
        XCTAssertTrue(playback.rates.isEmpty)
        await assertCloseCount(closer, 1)
    }

    func testExpiryDuringPermissionWaitsAndCloses() async throws {
        let gate = TestGate()
        let source = FakeSessionSource(material: material(expiresIn: 1))
        let closer = FakeSessionCloser()
        let verifier = FakeRouteVerifier()
        let factory = FakeBridgeFactory()
        let coordinator = makeCoordinator(
            source: source,
            closer: closer,
            verifier: verifier,
            factory: factory,
            playback: PlaybackRecorder(),
            sweepTimeout: 2
        )
        let bridge = try await startToConnected(coordinator, factory: factory, verifier: verifier)
        try await phoneReady(coordinator, bridge)
        await verifier.setVerifyGate(gate)
        let permission = Task { await coordinator.grantSweepPermission() }
        try await waitForState(coordinator, timeout: 2) {
            if case .failed(.sessionExpired) = $0 {
                return true
            }
            return false
        }
        await gate.open()
        let permissionError = await permission.value
        XCTAssertEqual(permissionError, .sessionExpired)
        XCTAssertEqual(bridge.closeCount, 1)
        await assertCloseCount(closer, 1)
    }

    func testBridgeStartFailureReturnsBridgeError() async {
        let source = FakeSessionSource(material: material())
        let closer = FakeSessionCloser()
        let verifier = FakeRouteVerifier()
        let factory = FakeBridgeFactory()
        factory.startError = .invalidConfiguration
        let coordinator = makeCoordinator(
            source: source,
            closer: closer,
            verifier: verifier,
            factory: factory,
            playback: PlaybackRecorder()
        )
        let startError = await coordinator.start()
        XCTAssertEqual(startError, .bridge(.invalidConfiguration))
        XCTAssertEqual(coordinator.state, .failed(.bridge(.invalidConfiguration)))
        XCTAssertEqual(factory.makeCount(), 1)
        XCTAssertEqual(factory.bridges.first?.closeCount, 1)
        await assertCloseCount(closer, 1)
    }

    func testRepeatedTransportAndLinkDoNotRegressPhoneReadyState() async throws {
        let source = FakeSessionSource(material: material())
        let closer = FakeSessionCloser()
        let verifier = FakeRouteVerifier()
        let factory = FakeBridgeFactory()
        let coordinator = makeCoordinator(
            source: source,
            closer: closer,
            verifier: verifier,
            factory: factory,
            playback: PlaybackRecorder()
        )
        defer { Task { await coordinator.close() } }
        let bridge = try await startToConnected(coordinator, factory: factory, verifier: verifier)
        try await phoneReady(coordinator, bridge)
        XCTAssertEqual(coordinator.state, .awaitingSweepPermission)
        try bridge.emitTransportEvidence(bridge.evidence())
        bridge.emitPairingLink(qrURL)
        XCTAssertEqual(coordinator.state, .awaitingSweepPermission)
        let grantError = await coordinator.grantSweepPermission()
        XCTAssertNil(grantError)
        XCTAssertEqual(coordinator.state, .awaitingSweepStart)
        XCTAssertEqual(bridge.transportConfirmations, [true])
    }

    func testTransportConfirmationThroughBridgeContractStartsSweep() async throws {
        let source = FakeSessionSource(material: material())
        let closer = FakeSessionCloser()
        let verifier = FakeRouteVerifier()
        let factory = FakeBridgeFactory()
        let playback = PlaybackRecorder()
        let coordinator = makeCoordinator(
            source: source,
            closer: closer,
            verifier: verifier,
            factory: factory,
            playback: playback
        )
        defer { Task { await coordinator.close() } }
        let bridge = try await startToConnected(coordinator, factory: factory, verifier: verifier)
        bridge.autoSweepOnTransportConfirmation = true
        try await phoneReady(coordinator, bridge)
        let grantError = await coordinator.grantSweepPermission()
        XCTAssertNil(grantError)
        try await waitForState(coordinator) { $0 == .sweeping }
        XCTAssertEqual(playback.rates, [48000])
        bridge.emitResult(result())
        try await waitForState(coordinator) {
            if case .completed = $0 {
                return true
            }
            return false
        }
        XCTAssertEqual(bridge.closeCount, 1)
        await assertCloseCount(closer, 1)
    }

    func testCloseWaitsForPriorCleanup() async throws {
        let source = FakeSessionSource(material: material())
        let closer = FakeSessionCloser()
        let verifier = FakeRouteVerifier()
        let factory = FakeBridgeFactory()
        let coordinator = makeCoordinator(
            source: source,
            closer: closer,
            verifier: verifier,
            factory: factory,
            playback: PlaybackRecorder()
        )
        let bridge = try await startToConnected(coordinator, factory: factory, verifier: verifier)
        try await phoneReady(coordinator, bridge)
        try await grant(coordinator)
        try await bridge.simulateSweep()
        try await waitForState(coordinator) { $0 == .sweeping }
        let gate = TestGate()
        await closer.setCloseGate(gate)
        bridge.emitResult(result())
        try await waitForState(coordinator) {
            if case .completed = $0 {
                return true
            }
            return false
        }
        let closeTask = Task { await coordinator.close() }
        try await Task.sleep(nanoseconds: 50_000_000)
        await assertCloseCount(closer, 0)
        await gate.open()
        await closeTask.value
        await assertCloseCount(closer, 1)
    }

    func testConcurrentStartDuringCleanupIsSerialized() async throws {
        let source = FakeSessionSource(material: material())
        let closer = FakeSessionCloser()
        let verifier = FakeRouteVerifier()
        let factory = FakeBridgeFactory()
        let coordinator = makeCoordinator(
            source: source,
            closer: closer,
            verifier: verifier,
            factory: factory,
            playback: PlaybackRecorder()
        )
        let bridge = try await startToConnected(coordinator, factory: factory, verifier: verifier)
        try await phoneReady(coordinator, bridge)
        try await grant(coordinator)
        try await bridge.simulateSweep()
        try await waitForState(coordinator) { $0 == .sweeping }
        let cleanupGate = TestGate()
        await closer.setCloseGate(cleanupGate)
        bridge.emitResult(result())
        try await waitForState(coordinator) {
            if case .completed = $0 {
                return true
            }
            return false
        }
        XCTAssertEqual(coordinator.state, .completed(result()))

        let first = Task { await coordinator.start() }
        try await waitForState(coordinator) { $0 == .preparing }
        let second = await coordinator.start()
        XCTAssertEqual(second, .alreadyRunning)
        await cleanupGate.open()
        let firstError = await first.value
        XCTAssertNil(firstError)
        XCTAssertEqual(factory.makeCount(), 2)
        await assertSourceCalls(source, 2)
        await coordinator.close()
        await assertCloseCount(closer, 2)
    }

    func testConcurrentSweepPermissionsAreSerialized() async throws {
        let source = FakeSessionSource(material: material())
        let closer = FakeSessionCloser()
        let verifier = FakeRouteVerifier()
        let factory = FakeBridgeFactory()
        let coordinator = makeCoordinator(
            source: source,
            closer: closer,
            verifier: verifier,
            factory: factory,
            playback: PlaybackRecorder()
        )
        defer { Task { await coordinator.close() } }
        let bridge = try await startToConnected(coordinator, factory: factory, verifier: verifier)
        try await phoneReady(coordinator, bridge)
        async let first = coordinator.grantSweepPermission()
        async let second = coordinator.grantSweepPermission()
        let results = await [first, second]
        let failures = results.compactMap(\.self)
        XCTAssertEqual(failures, [.invalidState])
        XCTAssertEqual(bridge.transportConfirmations, [true])
        try await waitForState(coordinator) { $0 == .awaitingSweepStart }
    }

    func testRecordingStartIsRequiredBeforePlayback() async throws {
        let source = FakeSessionSource(material: material())
        let closer = FakeSessionCloser()
        let verifier = FakeRouteVerifier()
        let factory = FakeBridgeFactory()
        let playback = PlaybackRecorder()
        let coordinator = makeCoordinator(
            source: source,
            closer: closer,
            verifier: verifier,
            factory: factory,
            playback: playback
        )
        defer { Task { await coordinator.close() } }
        let bridge = try await startToConnected(coordinator, factory: factory, verifier: verifier)
        try await phoneReady(coordinator, bridge)
        try await grant(coordinator)
        let token = try await bridge.prepareSweep()
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(coordinator.state, .awaitingSweepStart)
        XCTAssertTrue(playback.rates.isEmpty)
        XCTAssertEqual(bridge.recordingConfirmations, 0)

        bridge.simulateRecordingStarted(token: token)
        try await waitForState(coordinator) { $0 == .sweeping }
        XCTAssertEqual(playback.rates, [48000])
        XCTAssertEqual(bridge.recordingConfirmations, 1)

        bridge.emitResult(result())
        try await waitForState(coordinator) {
            if case .completed = $0 {
                return true
            }
            return false
        }
        XCTAssertEqual(playback.rates, [48000])
        await assertCloseCount(closer, 1)
    }

    func testWrongRecordingStartTokenFailsWithoutPlayback() async throws {
        let source = FakeSessionSource(material: material())
        let closer = FakeSessionCloser()
        let verifier = FakeRouteVerifier()
        let factory = FakeBridgeFactory()
        let playback = PlaybackRecorder()
        let coordinator = makeCoordinator(
            source: source,
            closer: closer,
            verifier: verifier,
            factory: factory,
            playback: playback
        )
        let bridge = try await startToConnected(coordinator, factory: factory, verifier: verifier)
        try await phoneReady(coordinator, bridge)
        try await grant(coordinator)
        _ = try await bridge.prepareSweep()
        bridge.simulateRecordingStarted(token: String(repeating: "z", count: 22))
        try await waitForState(coordinator) {
            if case .failed(.invalidRecordingStart) = $0 {
                return true
            }
            return false
        }
        XCTAssertTrue(playback.rates.isEmpty)
        XCTAssertEqual(bridge.recordingConfirmations, 0)
        XCTAssertEqual(bridge.closeCount, 1)
        await assertCloseCount(closer, 1)
    }

    func testRecordingStartRouteLossDoesNotPlay() async throws {
        let source = FakeSessionSource(material: material())
        let closer = FakeSessionCloser()
        let verifier = FakeRouteVerifier()
        let factory = FakeBridgeFactory()
        let playback = PlaybackRecorder()
        let coordinator = makeCoordinator(
            source: source,
            closer: closer,
            verifier: verifier,
            factory: factory,
            playback: playback
        )
        let bridge = try await startToConnected(coordinator, factory: factory, verifier: verifier)
        try await phoneReady(coordinator, bridge)
        try await grant(coordinator)
        await verifier.setVerifyDecision(.denied("recording-route-lost"))
        let token = try await bridge.prepareSweep()
        bridge.simulateRecordingStarted(token: token)
        try await waitForState(coordinator) {
            if case .failed(.routeUnavailable("recording-route-lost")) = $0 {
                return true
            }
            return false
        }
        XCTAssertTrue(playback.rates.isEmpty)
        XCTAssertEqual(bridge.recordingConfirmations, 0)
        await assertCloseCount(closer, 1)
    }

    func testCancelDuringRecordingStartWaitDoesNotPlay() async throws {
        let source = FakeSessionSource(material: material())
        let closer = FakeSessionCloser()
        let verifier = FakeRouteVerifier()
        let factory = FakeBridgeFactory()
        let playback = PlaybackRecorder()
        let coordinator = makeCoordinator(
            source: source,
            closer: closer,
            verifier: verifier,
            factory: factory,
            playback: playback
        )
        let bridge = try await startToConnected(coordinator, factory: factory, verifier: verifier)
        try await phoneReady(coordinator, bridge)
        try await grant(coordinator)
        let token = try await bridge.prepareSweep()
        await coordinator.cancel()
        bridge.simulateRecordingStarted(token: token)
        XCTAssertEqual(coordinator.state, .cancelled)
        XCTAssertTrue(playback.rates.isEmpty)
        await assertCloseCount(closer, 1)
    }

    func testMissingRecordingStartTimesOutWithoutPlayback() async throws {
        let source = FakeSessionSource(material: material())
        let closer = FakeSessionCloser()
        let verifier = FakeRouteVerifier()
        let factory = FakeBridgeFactory()
        let playback = PlaybackRecorder()
        let coordinator = makeCoordinator(
            source: source,
            closer: closer,
            verifier: verifier,
            factory: factory,
            playback: playback,
            sweepTimeout: 0.2
        )
        let bridge = try await startToConnected(coordinator, factory: factory, verifier: verifier)
        try await phoneReady(coordinator, bridge)
        try await grant(coordinator)
        _ = try await bridge.prepareSweep()
        try await waitForState(coordinator, timeout: 2) {
            if case .failed(.sweepStartTimedOut) = $0 {
                return true
            }
            return false
        }
        XCTAssertTrue(playback.rates.isEmpty)
        await assertCloseCount(closer, 1)
    }

    func testRecordingStartExpiresWhileRouteCheckIsDelayed() async throws {
        let gate = TestGate()
        let source = FakeSessionSource(material: material())
        let closer = FakeSessionCloser()
        let verifier = FakeRouteVerifier()
        let factory = FakeBridgeFactory()
        let playback = PlaybackRecorder()
        let coordinator = makeCoordinator(
            source: source,
            closer: closer,
            verifier: verifier,
            factory: factory,
            playback: playback
        )
        let bridge = try await startToConnected(coordinator, factory: factory, verifier: verifier)
        try await phoneReady(coordinator, bridge)
        try await grant(coordinator)
        await verifier.setVerifyGate(gate)
        let token = try await bridge.prepareSweep()
        let deadline = Int64(Date().addingTimeInterval(0.15).timeIntervalSince1970 * 1000)
        bridge.simulateRecordingStarted(token: token, expiresAt: deadline)
        for _ in 0..<100 {
            let counts = await verifier.counts()
            if counts.verify >= 2 {
                break
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        try await Task.sleep(nanoseconds: 300_000_000)
        await gate.open()
        try await waitForState(coordinator, timeout: 2) {
            if case .failed(.sessionExpired) = $0 {
                return true
            }
            return false
        }
        XCTAssertTrue(playback.rates.isEmpty)
        XCTAssertEqual(bridge.recordingConfirmations, 0)
        await assertCloseCount(closer, 1)
    }

    func testQRRedactionAndStateExposure() async throws {
        let source = FakeSessionSource(material: material())
        let closer = FakeSessionCloser()
        let verifier = FakeRouteVerifier()
        let factory = FakeBridgeFactory()
        let coordinator = makeCoordinator(
            source: source,
            closer: closer,
            verifier: verifier,
            factory: factory,
            playback: PlaybackRecorder()
        )
        defer { Task { await coordinator.close() } }
        let startError = await coordinator.start()
        XCTAssertNil(startError)
        let bridge = try XCTUnwrap(factory.bridges.first)
        bridge.emitPairingLink(qrURL)
        try await waitForState(coordinator) {
            if case .waitingForPhone = $0 {
                return true
            }
            return false
        }
        XCTAssertFalse(coordinator.state.redactedDescription.contains("secret"))
        XCTAssertEqual(coordinator.state.redactedDescription, "waitingForPhone")
        XCTAssertFalse(String(describing: coordinator.state).contains("secret"))
        XCTAssertEqual(String(describing: coordinator.state), "waitingForPhone")
        XCTAssertFalse(String(reflecting: coordinator.state).contains("secret"))
        XCTAssertEqual(String(reflecting: coordinator.state), "waitingForPhone")
        if case let .waitingForPhone(url) = coordinator.state {
            XCTAssertEqual(url, qrURL)
        } else {
            XCTFail("missing QR link state")
        }
    }
}
