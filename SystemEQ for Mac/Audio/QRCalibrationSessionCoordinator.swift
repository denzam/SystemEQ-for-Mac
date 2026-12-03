import Foundation

// MARK: - Dependencies

nonisolated struct QRCalibrationSessionMaterial: Equatable, Sendable {
    let relayOrigin: URL
    let relaySessionId: String
    let macBearer: String
    let phoneBearer: String
    let phonePageURL: URL
    let sampleRate: Int
    let expiresAt: Date
    let networkScope: String
    let relayCertificateSHA256: String?
}

nonisolated protocol QRCalibrationSessionSourcing: Sendable {
    func acquireSession() async throws -> QRCalibrationSessionMaterial
}

nonisolated protocol QRCalibrationSessionClosing: Sendable {
    func closeSession(_ material: QRCalibrationSessionMaterial) async
}

nonisolated enum QRCalibrationRouteDecision: Equatable, Sendable {
    case allowed
    case denied(String)
}

nonisolated protocol QRCalibrationRouteVerifying: Sendable {
    func preflight(_ material: QRCalibrationSessionMaterial) async -> QRCalibrationRouteDecision
    func verify(
        _ material: QRCalibrationSessionMaterial,
        evidence: QRTransportEvidence
    ) async -> QRCalibrationRouteDecision
}

nonisolated enum QRCalibrationSessionError: Error, Equatable, Sendable {
    case notConfigured
    case invalidSessionMaterial
    case invalidCredentials
    case acquisitionTimedOut
    case sessionExpired
    case routeUnavailable(String)
    case alreadyRunning
    case invalidState
    case phoneNotReady
    case sweepStartTimedOut
    case unexpectedSweep
    case invalidResult
    case invalidRecordingStart
    case unexpectedResult
    case measurementMismatch
    case bridge(QRWebKitBridgeError)
    case cancelled
}

// MARK: - Bridge contract

@MainActor
protocol QRCalibrationBridge: AnyObject {
    typealias ResultHandler = @MainActor (PhoneMicAnalysisResult) -> Void
    typealias ErrorHandler = @MainActor (QRWebKitBridgeError) -> Void

    var onResult: ResultHandler? { get set }
    var onError: ErrorHandler? { get set }
    var onPairingLink: (@MainActor (URL) -> Void)? { get set }
    var onTransportEvidence: (@MainActor (QRTransportEvidence) -> Void)? { get set }
    var onRecordingStarted: (@MainActor (String, Int64) -> Void)? { get set }

    func start(_ configuration: QRWebKitBridgeConfiguration) async throws
    func close()
    func setTransportConfirmed(_ confirmed: Bool)
    func recordingStartConfirmed()
}

extension QRWebKitBridgeController: QRCalibrationBridge {}

// MARK: - State

enum QRCalibrationSessionState: Equatable {
    case idle
    case preparing
    case waitingForPhone(qrLink: URL)
    case phoneConnected
    case awaitingSweepPermission
    case awaitingSweepStart
    case sweeping
    case completed(PhoneMicAnalysisResult)
    case failed(QRCalibrationSessionError)
    case cancelled

    var redactedDescription: String {
        switch self {
        case .idle: "idle"
        case .preparing: "preparing"
        case .waitingForPhone: "waitingForPhone"
        case .phoneConnected: "phoneConnected"
        case .awaitingSweepPermission: "awaitingSweepPermission"
        case .awaitingSweepStart: "awaitingSweepStart"
        case .sweeping: "sweeping"
        case .completed: "completed"
        case .failed: "failed"
        case .cancelled: "cancelled"
        }
    }
}

extension QRCalibrationSessionState: CustomDebugStringConvertible {
    nonisolated var debugDescription: String {
        description
    }
}

extension QRCalibrationSessionState: CustomStringConvertible {
    nonisolated var description: String {
        switch self {
        case .idle: "idle"
        case .preparing: "preparing"
        case .waitingForPhone: "waitingForPhone"
        case .phoneConnected: "phoneConnected"
        case .awaitingSweepPermission: "awaitingSweepPermission"
        case .awaitingSweepStart: "awaitingSweepStart"
        case .sweeping: "sweeping"
        case .completed: "completed"
        case .failed: "failed"
        case .cancelled: "cancelled"
        }
    }
}

// MARK: - Coordinator

@MainActor
final class QRCalibrationSessionCoordinator {
    typealias StateHandler = @MainActor (QRCalibrationSessionState) -> Void
    typealias BridgeFactory = @MainActor (QRMeasurementReceiver) -> any QRCalibrationBridge
    typealias Analyzer = QRMeasurementReceiver.Analyzer
    typealias Playback = @MainActor (Int) -> Void

    private static let localPageURL = URL(string: "https://systemeq-qr.invalid/mac")!
    private static let maximumLifetime: TimeInterval = 600

    private let source: (any QRCalibrationSessionSourcing)?
    private let closer: (any QRCalibrationSessionClosing)?
    private let routeVerifier: (any QRCalibrationRouteVerifying)?
    private let bridgeFactory: BridgeFactory
    private let analyzer: Analyzer
    private let playback: Playback
    private let acquisitionTimeout: TimeInterval
    private let sweepAuthorizationTimeout: TimeInterval

    private(set) var state: QRCalibrationSessionState = .idle
    var onStateChange: StateHandler?

    private var generation: UInt64 = 0
    private var material: QRCalibrationSessionMaterial?
    private var bridge: (any QRCalibrationBridge)?
    private var receiver: QRMeasurementReceiver?
    private var pairingId: String?
    private var measurementId: String?
    private var transportEvidence: QRTransportEvidence?
    private var qrLink: URL?
    private var phoneReadyTask: Task<Void, Never>?
    private var cleanupTask: Task<Void, Never>?
    private var sweepPermissionRequested = false
    private var sweepPermissionGranted = false
    private var recordingStartRequested = false
    private var sweepStarted = false
    private var materialClosed = false
    private var acquireTask: Task<Void, Never>?
    private var acquisitionSignal: AsyncStream<Result<Void, QRCalibrationSessionError>>.Continuation?
    private var routeSignal: AsyncStream<QRCalibrationRouteDecision>.Continuation?
    private var acquisitionTimeoutTask: Task<Void, Never>?
    private var bridgeStartTask: Task<Void, Error>?
    private var expiryTask: Task<Void, Never>?
    private var sweepStartTask: Task<Void, Never>?
    private var recordingStartTask: Task<Void, Never>?

    init(
        source: (any QRCalibrationSessionSourcing)? = nil,
        closer: (any QRCalibrationSessionClosing)? = nil,
        routeVerifier: (any QRCalibrationRouteVerifying)? = nil,
        bridgeFactory: @escaping BridgeFactory = { QRWebKitBridgeController(receiver: $0) },
        analyzer: @escaping Analyzer = { try PhoneMicRoomAnalyzer.analyzeRecording($0) },
        playback: @escaping Playback = { _ in },
        acquisitionTimeout: TimeInterval = 10,
        sweepAuthorizationTimeout: TimeInterval = 5
    ) {
        self.source = source
        self.closer = closer
        self.routeVerifier = routeVerifier
        self.bridgeFactory = bridgeFactory
        self.analyzer = analyzer
        self.playback = playback
        self.acquisitionTimeout = acquisitionTimeout.isFinite ? min(
            max(0.001, acquisitionTimeout),
            Self.maximumLifetime
        ) : 10
        self.sweepAuthorizationTimeout = sweepAuthorizationTimeout.isFinite ? min(
            max(0.001, sweepAuthorizationTimeout),
            Self.maximumLifetime
        ) : 5
    }

    // MARK: Start

    @discardableResult
    func start() async -> QRCalibrationSessionError? {
        guard !isActive else {
            return .alreadyRunning
        }
        let priorCleanup = cleanupTask
        generation &+= 1
        let current = generation
        resetSessionFields()
        setState(.preparing)
        await priorCleanup?.value
        guard current == generation, isActive else {
            return terminalError()
        }
        cleanupTask = nil
        if Task.isCancelled {
            finish(.cancelled, closeMaterial: false)
            return .cancelled
        }
        guard let source, let closer, let routeVerifier else {
            finish(.failed(.notConfigured), closeMaterial: false)
            return .notConfigured
        }

        let (events, signal) = AsyncStream<Result<Void, QRCalibrationSessionError>>
            .makeStream(bufferingPolicy: .bufferingOldest(1))
        acquisitionSignal = signal
        acquireTask = Task { [weak self] in
            defer { signal.finish() }
            do {
                let acquired = try await source.acquireSession()
                guard let self else {
                    await closer.closeSession(acquired)
                    return
                }
                guard current == self.generation, self.isActive else {
                    await self.closeOrphanMaterial(acquired)
                    return
                }
                self.material = acquired
                signal.yield(.success(()))
            } catch is CancellationError {
                signal.yield(.failure(.cancelled))
            } catch {
                signal.yield(.failure(.invalidSessionMaterial))
            }
        }
        scheduleAcquisitionTimeout(generation: current)
        var acquisitionEvents = events.makeAsyncIterator()
        let outcome = await acquisitionEvents.next()
        guard current == generation, isActive else {
            return terminalError()
        }
        if Task.isCancelled || outcome == nil {
            finish(.cancelled, closeMaterial: true)
            return .cancelled
        }
        if case .failure(.cancelled)? = outcome {
            finish(.cancelled, closeMaterial: true)
            return .cancelled
        }
        acquisitionSignal = nil
        acquireTask = nil
        acquisitionTimeoutTask?.cancel()
        acquisitionTimeoutTask = nil
        guard let acquired = material else {
            finish(.failed(.invalidSessionMaterial), closeMaterial: false)
            return .invalidSessionMaterial
        }
        if let error = validate(acquired) {
            finish(.failed(error), closeMaterial: true)
            await cleanupTask?.value
            return error
        }

        scheduleExpiry(generation: current, expiresAt: acquired.expiresAt)
        guard current == generation, isActive else {
            return terminalError()
        }

        let decision: QRCalibrationRouteDecision
        do {
            decision = try await routeDecision {
                await routeVerifier.preflight(acquired)
            }
        } catch is CancellationError {
            guard current == generation else { return terminalError() }
            finish(.cancelled, closeMaterial: true)
            return .cancelled
        } catch {
            guard current == generation else { return terminalError() }
            finish(.failed(.routeUnavailable("route-error")), closeMaterial: true)
            return .routeUnavailable("route-error")
        }
        guard current == generation, isActive else {
            return terminalError()
        }
        if Task.isCancelled {
            finish(.cancelled, closeMaterial: true)
            return .cancelled
        }
        if case let .denied(reason) = decision {
            finish(.failed(.routeUnavailable(reason)), closeMaterial: true)
            return .routeUnavailable(reason)
        }

        let newPairingId = Self.makeToken()
        var newMeasurementId = Self.makeToken()
        while newMeasurementId == newPairingId {
            newMeasurementId = Self.makeToken()
        }
        pairingId = newPairingId
        measurementId = newMeasurementId

        let sessionReceiver = QRMeasurementReceiver(
            analyzer: analyzer,
            playback: { [weak self] rate in
                Task { @MainActor [weak self] in
                    self?.handlePlayback(rate: rate, generation: current)
                }
            }
        )
        receiver = sessionReceiver
        let sessionBridge = bridgeFactory(sessionReceiver)
        bridge = sessionBridge
        sessionBridge.onResult = { [weak self] result in
            self?.handleResult(result, generation: current)
        }
        sessionBridge.onError = { [weak self] error in
            self?.handleBridgeError(error, generation: current)
        }
        sessionBridge.onPairingLink = { [weak self] url in
            self?.handlePairingLink(url, generation: current)
        }
        sessionBridge.onTransportEvidence = { [weak self] evidence in
            self?.handleTransportEvidence(evidence, generation: current)
        }
        sessionBridge.onRecordingStarted = { [weak self] token, expiresAt in
            self?.handleRecordingStarted(token: token, expiresAt: expiresAt, generation: current)
        }

        let page = QRPageConfiguration(
            relayOrigin: acquired.relayOrigin,
            relaySessionId: acquired.relaySessionId,
            macBearer: acquired.macBearer,
            phonePageURL: acquired.phonePageURL,
            phoneBearer: acquired.phoneBearer,
            sampleRate: acquired.sampleRate,
            relayCertificateSHA256: acquired.relayCertificateSHA256
        )
        let configuration = QRWebKitBridgeConfiguration(
            trustedURL: Self.localPageURL,
            html: "",
            pairingId: newPairingId,
            measurementId: newMeasurementId,
            expiresAt: acquired.expiresAt,
            userApproved: true,
            transportConfirmed: false,
            page: page
        )

        let startTask = Task { try await sessionBridge.start(configuration) }
        bridgeStartTask = startTask
        do {
            try await withTaskCancellationHandler {
                try await startTask.value
            } onCancel: {
                startTask.cancel()
            }
        } catch is CancellationError {
            guard current == generation else { return terminalError() }
            bridgeStartTask = nil
            finish(.cancelled, closeMaterial: true)
            return .cancelled
        } catch {
            guard current == generation else { return terminalError() }
            bridgeStartTask = nil
            let mapped: QRCalibrationSessionError = if let bridgeError = error as? QRWebKitBridgeError {
                .bridge(bridgeError)
            } else {
                .bridge(.invalidConfiguration)
            }
            finish(.failed(mapped), closeMaterial: true)
            return mapped
        }
        guard current == generation else {
            return terminalError()
        }
        bridgeStartTask = nil
        if Task.isCancelled {
            finish(.cancelled, closeMaterial: true)
            return .cancelled
        }
        guard isActive else {
            return terminalError()
        }
        return nil
    }

    // MARK: Sweep permission

    @discardableResult
    func grantSweepPermission() async -> QRCalibrationSessionError? {
        guard isActive,
              let material,
              let evidence = transportEvidence,
              let routeVerifier,
              qrLink != nil else {
            return .invalidState
        }
        guard !sweepPermissionRequested else {
            return .invalidState
        }
        guard state == .awaitingSweepPermission else {
            return .invalidState
        }
        guard let receiver else {
            return .invalidState
        }

        let current = generation
        sweepPermissionRequested = true
        let phase = await receiver.currentPhase
        guard current == generation else {
            return terminalError()
        }
        guard isActive, state == .awaitingSweepPermission, sweepPermissionRequested else {
            return terminalError()
        }
        guard phase == .ready else {
            if Task.isCancelled {
                finish(.cancelled, closeMaterial: true)
                return .cancelled
            }
            sweepPermissionRequested = false
            return .phoneNotReady
        }

        let decision: QRCalibrationRouteDecision
        do {
            decision = try await routeDecision {
                await routeVerifier.verify(material, evidence: evidence)
            }
        } catch is CancellationError {
            guard current == generation else { return terminalError() }
            finish(.cancelled, closeMaterial: true)
            return .cancelled
        } catch {
            guard current == generation else { return terminalError() }
            finish(.failed(.routeUnavailable("route-error")), closeMaterial: true)
            return .routeUnavailable("route-error")
        }
        guard current == generation, isActive else {
            return terminalError()
        }
        if Task.isCancelled {
            finish(.cancelled, closeMaterial: true)
            return .cancelled
        }
        guard decision == .allowed else {
            let reason: String = if case let .denied(value) = decision {
                value
            } else {
                "route-unavailable"
            }
            finish(.failed(.routeUnavailable(reason)), closeMaterial: true)
            return .routeUnavailable(reason)
        }
        guard material.expiresAt > Date() else {
            finish(.failed(.sessionExpired), closeMaterial: true)
            return .sessionExpired
        }

        sweepPermissionGranted = true
        setState(.awaitingSweepStart)
        scheduleSweepTimeout(generation: current)
        bridge?.setTransportConfirmed(true)
        return nil
    }

    // MARK: Cancel / close

    func cancel() async {
        guard isActive else {
            await close()
            return
        }
        generation &+= 1
        state = .cancelled
        let priorCleanup = cleanupTask
        let closeTask = teardown(closeMaterial: true)
        cleanupTask = combineCleanup(priorCleanup, closeTask)
        onStateChange?(.cancelled)
        await cleanupTask?.value
    }

    func close() async {
        if isActive {
            await cancel()
            return
        }
        let priorCleanup = cleanupTask
        let closeTask = teardown(closeMaterial: true)
        cleanupTask = combineCleanup(priorCleanup, closeTask)
        await cleanupTask?.value
    }

    // MARK: Callbacks

    private func handlePairingLink(_ url: URL, generation expected: UInt64) {
        guard expected == generation, isActive, qrLink == nil else {
            return
        }
        qrLink = url
        switch state {
        case .preparing,
             .waitingForPhone:
            if transportEvidence != nil {
                setState(.phoneConnected)
                startPhoneReadyWatch(generation: expected)
            } else {
                setState(.waitingForPhone(qrLink: url))
            }
        case .phoneConnected:
            if transportEvidence != nil {
                startPhoneReadyWatch(generation: expected)
            }
        case .awaitingSweepPermission,
             .awaitingSweepStart,
             .cancelled,
             .completed,
             .failed,
             .idle,
             .sweeping:
            break
        }
    }

    private func handleTransportEvidence(_ evidence: QRTransportEvidence, generation expected: UInt64) {
        guard expected == generation, isActive, !sweepPermissionRequested, !sweepPermissionGranted else {
            return
        }
        guard let activeMeasurementId = measurementId,
              evidence.measurementId == activeMeasurementId else {
            finish(.failed(.measurementMismatch), closeMaterial: true)
            return
        }
        transportEvidence = evidence
        if qrLink != nil {
            switch state {
            case .preparing,
                 .waitingForPhone:
                setState(.phoneConnected)
                startPhoneReadyWatch(generation: expected)
            case .phoneConnected:
                if phoneReadyTask == nil {
                    startPhoneReadyWatch(generation: expected)
                }
            case .awaitingSweepPermission,
                 .awaitingSweepStart,
                 .cancelled,
                 .completed,
                 .failed,
                 .idle,
                 .sweeping:
                break
            }
        }
    }

    private func handleRecordingStarted(
        token: String,
        expiresAt: Int64,
        generation expected: UInt64
    ) {
        guard expected == generation,
              isActive,
              state == .awaitingSweepStart,
              sweepPermissionGranted,
              !recordingStartRequested,
              !sweepStarted,
              let material,
              let evidence = transportEvidence,
              let receiver,
              let routeVerifier,
              let pairingId,
              let measurementId else {
            return
        }
        let deadline = Date(timeIntervalSince1970: Double(expiresAt) / 1000)
        guard expiresAt > 0, deadline > Date(), deadline <= material.expiresAt else {
            finish(.failed(.sessionExpired), closeMaterial: true)
            return
        }
        recordingStartRequested = true
        let current = generation
        recordingStartTask?.cancel()
        recordingStartTask = Task { @MainActor [weak self] in
            guard let self else {
                return
            }
            do {
                let decision = try await self.routeDecision {
                    await routeVerifier.verify(material, evidence: evidence)
                }
                guard current == self.generation,
                      self.isActive,
                      self.state == .awaitingSweepStart,
                      self.transportEvidence == evidence else {
                    return
                }
                guard decision == .allowed else {
                    let reason: String = if case let .denied(value) = decision {
                        value
                    } else {
                        "route-unavailable"
                    }
                    self.finish(.failed(.routeUnavailable(reason)), closeMaterial: true)
                    return
                }
                guard material.expiresAt > Date(), deadline > Date() else {
                    self.finish(.failed(.sessionExpired), closeMaterial: true)
                    return
                }
                let phase = await receiver.currentPhase
                guard current == self.generation,
                      self.isActive,
                      self.state == .awaitingSweepStart,
                      self.transportEvidence == evidence,
                      phase == .awaitingRecordingStart else {
                    return
                }
                try await receiver.confirmRecordingStarted(
                    pairingId: pairingId,
                    measurementId: measurementId,
                    token: token,
                    deadline: deadline,
                    transportConfirmed: true
                )
                for _ in 0..<100 {
                    guard current == self.generation, self.isActive else {
                        return
                    }
                    if self.sweepStarted, self.state == .sweeping {
                        break
                    }
                    try? await Task.sleep(nanoseconds: 10_000_000)
                }
                guard current == self.generation,
                      self.isActive,
                      self.sweepStarted,
                      self.state == .sweeping else {
                    return
                }
                self.bridge?.recordingStartConfirmed()
            } catch is CancellationError {
                guard current == self.generation, self.isActive else {
                    return
                }
                self.finish(.cancelled, closeMaterial: true)
            } catch let error as QRMeasurementReceiverError {
                guard current == self.generation, self.isActive else {
                    return
                }
                let mapped: QRCalibrationSessionError = switch error {
                case .duplicateRecordingStart,
                     .invalidRecordingStart,
                     .unexpectedPhase:
                    .invalidRecordingStart
                case .sessionExpired:
                    .sessionExpired
                case .transportUnavailable:
                    .routeUnavailable("transport-unavailable")
                default:
                    .invalidRecordingStart
                }
                self.finish(.failed(mapped), closeMaterial: true)
            } catch {
                guard current == self.generation, self.isActive else {
                    return
                }
                self.finish(.failed(.routeUnavailable("route-error")), closeMaterial: true)
            }
        }
    }

    private func handlePlayback(rate: Int, generation expected: UInt64) {
        guard expected == generation, isActive else {
            return
        }
        guard sweepPermissionGranted, !sweepStarted, state == .awaitingSweepStart else {
            finish(.failed(.unexpectedSweep), closeMaterial: true)
            return
        }
        guard let material, material.expiresAt > Date() else {
            finish(.failed(.sessionExpired), closeMaterial: true)
            return
        }
        sweepStarted = true
        sweepStartTask?.cancel()
        sweepStartTask = nil
        playback(rate)
        setState(.sweeping)
    }

    private func handleResult(_ result: PhoneMicAnalysisResult, generation expected: UInt64) {
        guard expected == generation, isActive else {
            return
        }
        guard let material,
              sweepPermissionGranted,
              sweepStarted,
              state == .sweeping else {
            finish(.failed(.unexpectedResult), closeMaterial: true)
            return
        }
        guard material.expiresAt > Date() else {
            finish(.failed(.sessionExpired), closeMaterial: true)
            return
        }
        guard result.sampleRate == material.sampleRate else {
            finish(.failed(.invalidResult), closeMaterial: true)
            return
        }
        finish(.completed(result), closeMaterial: true)
    }

    private func handleBridgeError(_ error: QRWebKitBridgeError, generation expected: UInt64) {
        guard expected == generation, isActive else {
            return
        }
        finish(.failed(.bridge(error)), closeMaterial: true)
    }

    private func startPhoneReadyWatch(generation expected: UInt64) {
        phoneReadyTask?.cancel()
        phoneReadyTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self, self.generation == expected, self.isActive else {
                    return
                }
                guard let receiver = self.receiver else {
                    return
                }
                let phase = await receiver.currentPhase
                guard self.generation == expected, self.isActive else {
                    return
                }
                if phase == .ready {
                    if self.qrLink != nil, self.state == .phoneConnected {
                        self.setState(.awaitingSweepPermission)
                        return
                    }
                }
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
        }
    }

    // MARK: Timers

    private func scheduleAcquisitionTimeout(generation expected: UInt64) {
        acquisitionTimeoutTask?.cancel()
        let seconds = acquisitionTimeout
        acquisitionTimeoutTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            guard let self,
                  self.generation == expected,
                  self.isActive,
                  self.acquireTask != nil else {
                return
            }
            self.finish(.failed(.acquisitionTimedOut), closeMaterial: true)
        }
    }

    private func scheduleExpiry(generation expected: UInt64, expiresAt: Date) {
        expiryTask?.cancel()
        let interval = expiresAt.timeIntervalSinceNow
        guard interval > 0 else {
            finish(.failed(.sessionExpired), closeMaterial: true)
            return
        }
        expiryTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
            guard let self, self.generation == expected, self.isActive else {
                return
            }
            self.finish(.failed(.sessionExpired), closeMaterial: true)
        }
    }

    private func scheduleSweepTimeout(generation expected: UInt64) {
        sweepStartTask?.cancel()
        let seconds = sweepAuthorizationTimeout
        sweepStartTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            guard let self,
                  self.generation == expected,
                  self.isActive,
                  self.state == .awaitingSweepStart,
                  !self.sweepStarted else {
                return
            }
            self.finish(.failed(.sweepStartTimedOut), closeMaterial: true)
        }
    }

    // MARK: Helpers

    private var isActive: Bool {
        switch state {
        case .awaitingSweepPermission,
             .awaitingSweepStart,
             .phoneConnected,
             .preparing,
             .sweeping,
             .waitingForPhone:
            true
        case .cancelled,
             .completed,
             .failed,
             .idle:
            false
        }
    }

    private func terminalError() -> QRCalibrationSessionError {
        if case let .failed(error) = state {
            return error
        }
        return .cancelled
    }

    private func combineCleanup(
        _ first: Task<Void, Never>?,
        _ second: Task<Void, Never>?
    ) -> Task<Void, Never>? {
        switch (first, second) {
        case (nil, nil):
            nil
        case let (task?, nil):
            task
        case let (nil, task?):
            task
        case let (first?, second?):
            Task {
                await first.value
                await second.value
            }
        }
    }

    private func setState(_ newState: QRCalibrationSessionState) {
        state = newState
        onStateChange?(newState)
    }

    private func finish(_ newState: QRCalibrationSessionState, closeMaterial: Bool) {
        generation &+= 1
        state = newState
        let priorCleanup = cleanupTask
        let closeTask = teardown(closeMaterial: closeMaterial)
        cleanupTask = combineCleanup(priorCleanup, closeTask)
        onStateChange?(newState)
    }

    @discardableResult
    private func teardown(closeMaterial: Bool) -> Task<Void, Never>? {
        acquireTask?.cancel()
        acquireTask = nil
        acquisitionSignal?.finish()
        acquisitionSignal = nil
        routeSignal?.finish()
        routeSignal = nil
        acquisitionTimeoutTask?.cancel()
        acquisitionTimeoutTask = nil
        bridgeStartTask?.cancel()
        bridgeStartTask = nil
        phoneReadyTask?.cancel()
        phoneReadyTask = nil
        expiryTask?.cancel()
        expiryTask = nil
        sweepStartTask?.cancel()
        sweepStartTask = nil
        recordingStartTask?.cancel()
        recordingStartTask = nil

        bridge?.onResult = nil
        bridge?.onError = nil
        bridge?.onPairingLink = nil
        bridge?.onTransportEvidence = nil
        bridge?.onRecordingStarted = nil
        bridge?.close()
        bridge = nil
        let receiverToClose = receiver
        receiver = nil
        var materialToClose: QRCalibrationSessionMaterial?
        if closeMaterial, let material, !materialClosed, self.closer != nil {
            materialClosed = true
            materialToClose = material
        }
        let closer = self.closer

        pairingId = nil
        measurementId = nil
        transportEvidence = nil
        qrLink = nil
        sweepPermissionRequested = false
        sweepPermissionGranted = false
        recordingStartRequested = false
        sweepStarted = false

        material = nil
        guard receiverToClose != nil || materialToClose != nil else {
            return nil
        }
        return Task {
            if let receiverToClose {
                await receiverToClose.close()
            }
            if let materialToClose, let closer {
                await closer.closeSession(materialToClose)
            }
        }
    }

    private func resetSessionFields() {
        material = nil
        bridge = nil
        receiver = nil
        pairingId = nil
        measurementId = nil
        transportEvidence = nil
        qrLink = nil
        sweepPermissionRequested = false
        sweepPermissionGranted = false
        recordingStartRequested = false
        sweepStarted = false
        materialClosed = false
        phoneReadyTask?.cancel()
        phoneReadyTask = nil
    }

    private func closeOrphanMaterial(_ material: QRCalibrationSessionMaterial) async {
        guard let closer else {
            return
        }
        let task = Task { await closer.closeSession(material) }
        if !isActive {
            cleanupTask = combineCleanup(cleanupTask, task)
        }
        await task.value
    }

    private func validate(_ material: QRCalibrationSessionMaterial) -> QRCalibrationSessionError? {
        let now = Date()
        guard material.expiresAt > now else {
            return .sessionExpired
        }
        guard material.expiresAt.timeIntervalSince(now) <= Self.maximumLifetime else {
            return .invalidSessionMaterial
        }
        guard material.macBearer != material.phoneBearer else {
            return .invalidCredentials
        }
        guard Self.isToken(material.relaySessionId, length: 22),
              Self.isToken(material.macBearer, length: 43),
              Self.isToken(material.phoneBearer, length: 43),
              QRWebKitPage.canonicalOrigin(material.relayOrigin) != nil,
              material.phonePageURL.scheme?.lowercased() == "https",
              material.phonePageURL.host != nil,
              material.phonePageURL.user == nil,
              material.phonePageURL.password == nil,
              material.phonePageURL.query == nil,
              material.phonePageURL.fragment == nil,
              !material.phonePageURL.path.isEmpty,
              material.phonePageURL.path != "/",
              material.phonePageURL.absoluteString.utf8.count <= 512,
              material.sampleRate == 44100 || material.sampleRate == 48000,
              !material.networkScope.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              material.relayCertificateSHA256.map({ pin in
                  pin.count == 64 && pin.allSatisfy(\.isHexDigit)
              }) ?? true else {
            return .invalidSessionMaterial
        }
        return nil
    }

    private static func isToken(_ value: String, length: Int) -> Bool {
        value.count == length && value.allSatisfy { character in
            character.isASCII && (character.isLetter || character.isNumber || character == "-" || character == "_")
        }
    }

    private static func makeToken() -> String {
        var generator = SystemRandomNumberGenerator()
        var bytes = (0..<16).map { _ in UInt8.random(in: 0...255, using: &generator) }
        bytes[15] &= 0xF0
        return Data(bytes).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private func routeDecision(
        _ operation: @escaping @Sendable () async -> QRCalibrationRouteDecision
    ) async throws -> QRCalibrationRouteDecision {
        let current = generation
        let (events, signal) = AsyncStream<QRCalibrationRouteDecision>.makeStream(bufferingPolicy: .bufferingOldest(1))
        routeSignal = signal
        let verification = Task {
            let decision = await operation()
            signal.yield(decision)
            signal.finish()
        }
        let seconds = sweepAuthorizationTimeout
        let timeout = Task {
            do {
                try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            } catch {
                return
            }
            signal.yield(.denied("route-timeout"))
            signal.finish()
        }
        defer {
            verification.cancel()
            timeout.cancel()
            signal.finish()
            if generation == current {
                routeSignal = nil
            }
        }
        var decisions = events.makeAsyncIterator()
        guard let decision = await decisions.next(), !Task.isCancelled else {
            throw CancellationError()
        }
        return decision
    }
}
