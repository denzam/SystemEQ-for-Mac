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

enum QRCalibrationApplyTarget: Equatable {
    case overCurrentPreset
    case onFlatEQ
}

struct QRCalibrationBandDeviation: Equatable, Identifiable {
    var id: Double {
        frequencyHz
    }

    let frequencyHz: Double
    let relativeDb: Double
    let isPeak: Bool
}

enum QRCalibrationResultMapper {
    static func deviations(from result: PhoneMicAnalysisResult) -> [QRCalibrationBandDeviation] {
        zip(result.bandsHz, result.relativeDb).compactMap { frequency, gain in
            guard frequency.isFinite, frequency > 0, gain.isFinite else { return nil }
            return QRCalibrationBandDeviation(
                frequencyHz: frequency,
                relativeDb: gain,
                isPeak: gain >= PhoneMicRoomAnalyzer.peakThresholdDb
            )
        }
    }

    static func resonances(
        from suggestions: [PhoneMicSuggestion],
        label: String
    ) -> [ResonancePoint] {
        validSuggestions(from: suggestions).map { item in
            let severity: ResonancePoint.Severity = if item.excessDb >= 10 {
                .extreme
            } else if item.excessDb >= 7 {
                .severe
            } else if item.excessDb >= 5 {
                .moderate
            } else {
                .mild
            }
            return ResonancePoint(
                frequency: item.frequencyHz,
                severity: severity,
                description: String(format: "+%.1f dB (%@)", item.excessDb, label)
            )
        }
    }

    static func validSuggestions(from suggestions: [PhoneMicSuggestion]) -> [PhoneMicSuggestion] {
        suggestions.filter { item in
            guard item.frequencyHz.isFinite, item.frequencyHz > 0,
                  item.excessDb.isFinite,
                  item.recommendedGainDb.isFinite,
                  item.qFactor.isFinite, item.qFactor > 0 else {
                return false
            }
            return CalibrationProfile.NotchFilter(
                frequency: Float(item.frequencyHz),
                gain: Float(item.recommendedGainDb),
                q: Float(item.qFactor)
            ).isValid
        }
    }

    static func canApplyCorrections(from result: PhoneMicAnalysisResult) -> Bool {
        guard PhoneMicRoomAnalyzer.isTrustedForCorrection(result) else {
            return false
        }
        return !notchFilters(from: result.suggestions, label: "QR").isEmpty
    }

    static func notchFilters(
        from suggestions: [PhoneMicSuggestion],
        label: String
    ) -> [NotchFilterConfig] {
        validSuggestions(from: suggestions).map { item in
            NotchFilterConfig(
                frequency: item.frequencyHz,
                gain: Float(item.recommendedGainDb),
                q: Float(item.qFactor),
                description: String(format: "%@ %d Hz", label, Int(item.frequencyHz))
            )
        }
    }

    static func roomProfile(
        name: String,
        notes: String,
        filters: [NotchFilterConfig],
        existing: CalibrationProfile?
    ) -> CalibrationProfile? {
        let notchItems = filters.map {
            CalibrationProfile.NotchFilter(frequency: Float($0.frequency), gain: $0.gain, q: $0.q)
        }
        guard !notchItems.isEmpty, notchItems.allSatisfy(\.isValid) else { return nil }
        if var updated = existing {
            updated.notchFilters = notchItems
            updated.notes = notes
            return updated.isValid ? updated : nil
        }
        let created = CalibrationProfile(
            name: name,
            type: .roomCorrection,
            bands: Array(repeating: 0.0, count: 31),
            notes: notes,
            notchFilters: notchItems
        )
        return created.isValid ? created : nil
    }
}
