//
//  QRCalibrationSessionController.swift
//  SystemEQ for Mac
//
//  Presentation state for the experimental QR calibration session.
//

import AppKit
import Combine
import CoreImage
import Foundation

@MainActor
struct QRCalibrationSessionDependencies {
    let source: any QRCalibrationSessionSourcing
    let closer: any QRCalibrationSessionClosing
    let routeVerifier: any QRCalibrationRouteVerifying
    let bridgeFactory: @MainActor (QRMeasurementReceiver) -> any QRCalibrationBridge
    let playback: @MainActor (Int) -> Void

    init(
        source: any QRCalibrationSessionSourcing,
        closer: any QRCalibrationSessionClosing,
        routeVerifier: any QRCalibrationRouteVerifying,
        bridgeFactory: @escaping @MainActor (QRMeasurementReceiver) -> any QRCalibrationBridge = {
            QRWebKitBridgeController(receiver: $0)
        },
        playback: @escaping @MainActor (Int) -> Void = { _ in }
    ) {
        self.source = source
        self.closer = closer
        self.routeVerifier = routeVerifier
        self.bridgeFactory = bridgeFactory
        self.playback = playback
    }
}

@MainActor
final class QRCalibrationSessionController: ObservableObject {
    @Published private(set) var state: QRCalibrationSessionState = .idle
    @Published private(set) var qrImage: NSImage?
    @Published private(set) var result: PhoneMicAnalysisResult?
    @Published private(set) var isCoordinatorCreated = false

    private let dependencies: QRCalibrationSessionDependencies?
    private let featureEnabled: @MainActor () -> Bool
    private var coordinator: QRCalibrationSessionCoordinator?
    private var resetGeneration: UInt64 = 0
    private var cleanupTask: Task<Void, Never>?

    init(
        dependencies: QRCalibrationSessionDependencies? = nil,
        featureEnabled: @escaping @MainActor () -> Bool = {
            FeatureRegistry.shared.isEnabled(.qrCalibrationSession)
        }
    ) {
        self.dependencies = dependencies
        self.featureEnabled = featureEnabled
    }

    var isActive: Bool {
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

    var canAllowTestSignal: Bool {
        state == .awaitingSweepPermission
    }

    func start() async {
        let generation = resetGeneration
        await cleanupTask?.value
        guard generation == resetGeneration, !Task.isCancelled else {
            return
        }
        cleanupTask = nil
        guard featureEnabled(), let dependencies else {
            apply(.failed(.notConfigured))
            return
        }
        if let coordinator {
            _ = await coordinator.start()
            return
        }
        let coordinator = QRCalibrationSessionCoordinator(
            source: dependencies.source,
            closer: dependencies.closer,
            routeVerifier: dependencies.routeVerifier,
            bridgeFactory: dependencies.bridgeFactory,
            playback: { [weak self] rate in
                guard let self, self.resetGeneration == generation, self.featureEnabled() else {
                    return
                }
                dependencies.playback(rate)
            }
        )
        coordinator.onStateChange = { [weak self] state in
            guard let self, self.resetGeneration == generation, self.featureEnabled() else {
                return
            }
            self.apply(state)
        }
        self.coordinator = coordinator
        isCoordinatorCreated = true
        _ = await coordinator.start()
    }

    func allowTestSignal() async {
        guard featureEnabled(), canAllowTestSignal, let coordinator else {
            return
        }
        _ = await coordinator.grantSweepPermission()
    }

    func stop() async {
        await coordinator?.cancel()
    }

    func resetForFeatureOff() async {
        resetGeneration &+= 1
        let previousCleanup = cleanupTask
        let active = coordinator
        active?.onStateChange = nil
        coordinator = nil
        apply(.idle)
        isCoordinatorCreated = false
        if let active {
            cleanupTask = Task {
                await previousCleanup?.value
                await active.cancel()
            }
        }
        await cleanupTask?.value
    }

    private func apply(_ state: QRCalibrationSessionState) {
        self.state = state
        switch state {
        case let .waitingForPhone(url):
            qrImage = Self.makeQRImage(url.absoluteString)
        case let .completed(value):
            qrImage = nil
            result = value
        case .cancelled,
             .failed,
             .idle,
             .preparing:
            qrImage = nil
            result = nil
        case .awaitingSweepPermission,
             .awaitingSweepStart,
             .phoneConnected,
             .sweeping:
            qrImage = nil
        }
    }

    private static func makeQRImage(_ text: String) -> NSImage? {
        guard let data = text.data(using: .utf8),
              let filter = CIFilter(name: "CIQRCodeGenerator") else {
            return nil
        }
        filter.setValue(data, forKey: "inputMessage")
        filter.setValue("M", forKey: "inputCorrectionLevel")
        guard let output = filter.outputImage?.transformed(by: CGAffineTransform(scaleX: 8, y: 8)) else {
            return nil
        }
        let representation = NSCIImageRep(ciImage: output)
        let image = NSImage(size: representation.size)
        image.addRepresentation(representation)
        return image
    }
}
