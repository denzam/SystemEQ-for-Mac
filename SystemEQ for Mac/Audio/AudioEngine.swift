//
//  AudioEngine.swift
//  SystemEQ for Mac
//
//  Facade for CoreAudioEngine
//  Provides ObservableObject state for SwiftUI views
//
//

import Combine
import CoreAudio
import Foundation
import SwiftUI

// MARK: - EQ Band Mode

nonisolated public enum EQBandMode: String, CaseIterable, Codable {
    case tenBand = "10-band"
    case thirtyOneBand = "31-band"

    var bandCount: Int {
        switch self {
        case .tenBand: 10
        case .thirtyOneBand: 31
        }
    }

    var frequencies: [Float] {
        switch self {
        case .tenBand:
            [31.5, 63, 125, 250, 500, 1000, 2000, 4000, 8000, 16000]
        case .thirtyOneBand:
            [
                20,
                25,
                31.5,
                40,
                50,
                63,
                80,
                100,
                125,
                160,
                200,
                250,
                315,
                400,
                500,
                630,
                800,
                1000,
                1250,
                1600,
                2000,
                2500,
                3150,
                4000,
                5000,
                6300,
                8000,
                10000,
                12500,
                16000,
                20000
            ]
        }
    }
}

// MARK: - EQ Band

struct EQBand: Identifiable, Codable {
    let id: Int
    let frequency: Float // Hz
    var gain: Float // dB (-20 to +20)

    init(id: Int, frequency: Float, gain: Float = 0.0) {
        self.id = id
        self.frequency = frequency
        self.gain = max(-20.0, min(20.0, gain))
    }
}

nonisolated enum FixedBandEQDefinition {
    static func bands(mode: EQBandMode, gains: [Float]) -> [ParametricBand] {
        switch mode {
        case .tenBand:
            zip(gains, AutoEQConstants.tenBandFrequencies).map { gain, frequency in
                let type: FilterType
                let q: Float
                if frequency <= 63 {
                    type = .lowShelf
                    q = 0.9
                } else if frequency >= 8000 {
                    type = .highShelf
                    q = 0.9
                } else {
                    type = .peak
                    q = 1.4
                }
                return ParametricBand(
                    frequency: Float(frequency),
                    gain: gain,
                    q: q,
                    filterType: type
                )
            }
        case .thirtyOneBand:
            zip(gains, AutoEQConstants.thirtyOneCenters).map { gain, frequency in
                ParametricBand(
                    frequency: frequency,
                    gain: gain,
                    q: 2.0,
                    filterType: .peak
                )
            }
        }
    }
}

enum FixedBandAutoPreamp {
    static func recommendedGain(
        mode: EQBandMode,
        gains: [Float],
        sampleRate: Float = Float(AppConstants.EQ.calculationSampleRate)
    ) -> Float {
        let bands = FixedBandEQDefinition.bands(mode: mode, gains: gains)
        return -BiquadResponseCalculator.maximumCombinedGainDB(
            bands: bands,
            sampleRate: sampleRate
        )
    }
}

enum BassBoostCurve {
    static func gain(at frequency: Double, amount: Double) -> Double {
        guard frequency.isFinite, frequency > 0, amount.isFinite, amount > 0 else { return 0 }
        let cutoffFrequency = 200.0
        guard frequency > cutoffFrequency else { return amount }
        return max(0, amount - log2(frequency / cutoffFrequency) * 12)
    }
}

// MARK: - Audio Engine Facade

public final class AudioEngine: ObservableObject {
    // MARK: - Published Properties

    @Published var isRunning: Bool = false
    @Published var isEnabled: Bool = true
    @Published var bandMode: EQBandMode = .tenBand {
        didSet {
            if bandMode != oldValue, !restoringPlayback {
                leaveDirectEQ()
                DispatchQueue.main.async { [weak self] in
                    self?.syncBandsToMode()
                    self?.syncToCoreAudioEngineImmediate()
                    self?.persistCurrentPlaybackState()
                }
            }
        }
    }

    @Published var bands: [EQBand] = []
    @Published var preampGain: Float = 0.0
    @Published private(set) var directEQFilters: [AutoEQSourceFilter]?
    @Published private(set) var isDirectEQAvailable = false
    @Published var autoNormalizeCalibrationProfiles: Bool {
        didSet {
            guard autoNormalizeCalibrationProfiles != oldValue else { return }
            defaults.set(autoNormalizeCalibrationProfiles, forKey: "autoNormalizeCalibrationProfiles")
            if autoNormalizeCalibrationProfiles { applyAutoPreamp() }
        }
    }
    @Published var outputBoostGain: Float

    private var cancellables = Set<AnyCancellable>()

    // Debounces rapid slider drags so we rebuild the filter chain at most
    // ~every 20 ms instead of once per UI event (60+ Hz). Final gesture
    // value is always applied via the trailing edge of the work item.
    private var syncDebounceWorkItem: DispatchWorkItem?
    private let syncDebounceInterval: DispatchTimeInterval = .milliseconds(20)
    private var persistenceDebounceWorkItem: DispatchWorkItem?
    private let persistenceDebounceInterval: DispatchTimeInterval = .milliseconds(250)
    private var autoeqBandEditDiagnostic: DispatchWorkItem?
    private var autoeqOutputBoostDiagnostic: DispatchWorkItem?
    private var autoeqOutputBoostStartValue: Float?
    private let defaults: UserDefaults
    let coreAudioEngine: CoreAudioEngine
    private var calibrationAdjustments: [Float]?
    private var calibrationOverallGainDB: Float = 0
    private var restoringPlayback = false
    private let enableRouting: (Bool) -> Bool
    private let disableRouting: (Bool) -> Void
    private let isRoutingRetryPending: () -> Bool
    private var pendingDeferredEnablePersistState: Bool?
    private var lastSyncedSampleRate: Double?
    private(set) var enabledIntentRevision: UInt64 = 0
    private static let outputBoostGainKey = "outputBoostGain"

    // MARK: - Singleton

    public static let shared = AudioEngine()

    // MARK: - Initialization

    init(
        defaults: UserDefaults = .standard,
        coreAudioEngine: CoreAudioEngine = .shared,
        enableRouting: @escaping (Bool) -> Bool = { persistEnabledStateOnFailure in
            AudioRouter.shared.enableEQRouting(
                persistEnabledStateOnFailure: persistEnabledStateOnFailure
            )
        },
        disableRouting: @escaping (Bool) -> Void = { persistEnabledState in
            AudioRouter.shared.disableEQRouting(persistEnabledState: persistEnabledState)
        },
        isRoutingRetryPending: @escaping () -> Bool = {
            AudioRouter.shared.isMetadataRetryPending
        }
    ) {
        self.defaults = defaults
        self.coreAudioEngine = coreAudioEngine
        self.enableRouting = enableRouting
        self.disableRouting = disableRouting
        self.isRoutingRetryPending = isRoutingRetryPending
        autoNormalizeCalibrationProfiles = defaults.bool(forKey: "autoNormalizeCalibrationProfiles")
        outputBoostGain = Self.sanitizedOutputBoost(defaults.float(forKey: Self.outputBoostGainKey))
        setupEQBands()
        setupBindings()
        engineLog("AudioEngine Facade initialized with \(bandMode.rawValue)", level: .info)
    }

    private func setupBindings() {
        // Bind CoreAudioEngine states to this facade
        coreAudioEngine.$isRunning
            .receive(on: RunLoop.main)
            .sink { [weak self] value in
                DispatchQueue.main.async { self?.isRunning = value }
            }
            .store(in: &cancellables)

        coreAudioEngine.$isEnabled
            .receive(on: RunLoop.main)
            .sink { [weak self] value in
                DispatchQueue.main.async { self?.isEnabled = value }
            }
            .store(in: &cancellables)

        coreAudioEngine.$isDirectEQAvailable
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.refreshDirectEQAvailability() }
            .store(in: &cancellables)

        // ⚡ Peak levels are deliberately NOT republished here. The App root
        // holds this object as @StateObject, so any @Published change re-evaluates
        // every window's body 10-20×/s — that was the main-thread CPU storm.
        // Meter UIs poll CoreAudioEngine.shared.peakMeter directly (RoutingView).
    }

    // MARK: - Setup

    private func setupEQBands() {
        let frequencies = bandMode.frequencies
        let previous = bands
        bands = frequencies.enumerated().map { index, freq in
            let gain = Self.interpolatedGain(at: freq, from: previous)
            return EQBand(id: index, frequency: freq, gain: gain)
        }
    }

    /// 🔧 `bandMode`'s didSet rebuilds `bands` only on the next main-loop turn; callers
    /// that touch `bands` in the same turn must force the rebuild first. No-op when in sync.
    func syncBandsToMode() {
        guard bands.count != bandMode.bandCount else { return }
        setupEQBands()
    }

    private static func interpolatedGain(at freq: Float, from previous: [EQBand]) -> Float {
        guard !previous.isEmpty else { return 0.0 }
        if let exact = previous.first(where: { abs($0.frequency - freq) < 0.5 }) {
            return exact.gain
        }
        let sorted = previous.sorted { $0.frequency < $1.frequency }
        if let first = sorted.first, freq <= first.frequency { return first.gain }
        if let last = sorted.last, freq >= last.frequency { return last.gain }
        for i in 0..<(sorted.count - 1) {
            let lo = sorted[i], hi = sorted[i + 1]
            if freq >= lo.frequency, freq <= hi.frequency {
                let logLo = log10(lo.frequency)
                let logHi = log10(hi.frequency)
                let logF = log10(freq)
                let t = Float((logF - logLo) / (logHi - logLo))
                return lo.gain + (hi.gain - lo.gain) * t
            }
        }
        return 0.0
    }

    private func syncToCoreAudioEngine() {
        syncDebounceWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.syncToCoreAudioEngineImmediate()
        }
        syncDebounceWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + syncDebounceInterval, execute: work)
    }

    /// Immediate sync (for preset loads, band mode switches — cases where a
    /// caller needs the change applied synchronously).
    private func syncToCoreAudioEngineImmediate() {
        syncDebounceWorkItem?.cancel()
        syncDebounceWorkItem = nil
        syncBandsToMode()
        lastSyncedSampleRate = coreAudioEngine.processingSampleRate
        if let directEQFilters {
            coreAudioEngine.applyDirectEQ(
                directEQFilters, preamp: preampGain, outputBoost: outputBoostGain,
                calibrationBands: directCalibrationBands(), calibrationPreamp: calibrationOverallGainDB,
                retainingRequest: true
            )
            refreshDirectEQAvailability()
            return
        }
        let gains = effectiveGains(mode: bandMode, gains: bands.map(\.gain))
        switch bandMode {
        case .tenBand:
            coreAudioEngine.applyFixedBandEQ(
                gains,
                preamp: preampGain,
                outputBoost: outputBoostGain,
                calibrationPreamp: calibrationOverallGainDB
            )
        case .thirtyOneBand:
            coreAudioEngine.applyGraphicEQ31(
                gains,
                preamp: preampGain,
                outputBoost: outputBoostGain,
                calibrationPreamp: calibrationOverallGainDB
            )
        }
    }

    @discardableResult
    func applyDirectEQ(_ filters: [AutoEQSourceFilter], preamp: Float) -> Bool {
        guard let attenuation = coreAudioEngine.applyDirectEQ(
            filters, preamp: preamp, outputBoost: outputBoostGain,
            calibrationBands: directCalibrationBands(), calibrationPreamp: calibrationOverallGainDB
        ) else { return false }
        syncDebounceWorkItem?.cancel()
        syncDebounceWorkItem = nil
        directEQFilters = filters
        preampGain = attenuation
        lastSyncedSampleRate = coreAudioEngine.processingSampleRate
        refreshDirectEQAvailability()
        persistCurrentPlaybackState()
        return true
    }

    func restorePlayback(_ state: PresetPersistence.PlaybackState, sync: Bool = true) {
        guard state.gains.count == state.mode.bandCount, state.gains.allSatisfy(\.isFinite),
              state.preamp.isFinite, state.directFilters.map(AutoEQSourceFilter.validDirect) ?? true
        else { return }
        restoringPlayback = true
        bandMode = state.mode
        restoringPlayback = false
        syncBandsToMode()
        for (index, gain) in state.gains.enumerated() {
            bands[index].gain = gain
        }
        directEQFilters = state.directFilters
        preampGain = Self.sanitizedPreamp(state.preamp)
        if sync {
            syncToCoreAudioEngineImmediate()
            persistCurrentPlaybackState()
        } else {
            isDirectEQAvailable = false
        }
    }

    private func directCalibrationBands() -> [ParametricBand] {
        guard let calibrationAdjustments else { return [] }
        let gains = calibrationAdjustments.map { min(20, max(-20, $0)) }
        return FixedBandEQDefinition.bands(mode: .thirtyOneBand, gains: gains)
    }

    private func refreshDirectEQAvailability() {
        let available = directEQFilters != nil && coreAudioEngine.isDirectEQAvailable
        if isDirectEQAvailable != available { isDirectEQAvailable = available }
    }

    private func leaveDirectEQ() {
        if directEQFilters != nil { directEQFilters = nil }
        if isDirectEQAvailable { isDirectEQAvailable = false }
    }

    @discardableResult
    func setCalibrationAdjustments(_ adjustments: [Float]?, overallGainDB: Float = 0) -> Bool {
        guard overallGainDB.isFinite, (-20...0).contains(overallGainDB) else { return false }
        if let adjustments {
            guard adjustments.count == EQBandMode.thirtyOneBand.bandCount,
                  adjustments.allSatisfy(\.isFinite) else { return false }
        }
        objectWillChange.send()
        calibrationAdjustments = adjustments
        calibrationOverallGainDB = adjustments == nil ? 0 : overallGainDB
        if autoNormalizeCalibrationProfiles {
            preampGain = Self.sanitizedPreamp(recommendedPreampGain())
        }
        syncToCoreAudioEngineImmediate()
        if autoNormalizeCalibrationProfiles { persistCurrentPlaybackState() }
        return true
    }

    func reapplyCurrentFilters() {
        // A sample-rate change can invalidate the cached auto preamp.
        // Preserve manual/existing attenuation on route or buffer restarts at the
        // same rate, and only deepen attenuation when a new rate requires it.
        let currentRate = coreAudioEngine.processingSampleRate
        if autoNormalizeCalibrationProfiles,
           let previousRate = lastSyncedSampleRate,
           abs(previousRate - currentRate) > 0.5 {
            let needed = Self.sanitizedPreamp(recommendedPreampGain())
            if needed < preampGain {
                preampGain = needed
            }
        }
        syncToCoreAudioEngineImmediate()
    }

    // MARK: - Control Methods

    /// `persistState: false` — для стартового відновлення: провал автостарту
    /// (пристрій ще не enumerated, дозвіл не надано) не має стирати збережений
    /// намір користувача, інакше наступні запуски перестають відновлювати EQ.
    @discardableResult
    func setEnabled(_ enabled: Bool, persistState: Bool = true) -> Bool {
        if persistState { enabledIntentRevision &+= 1 }
        coreAudioEngine.setEnabled(enabled)

        // Enable/disable routing based on EQ state
        if enabled {
            pendingDeferredEnablePersistState = nil
            // First sync EQ bands to create filters (must be synchronous
            // so filters exist before routing starts pulling audio).
            syncToCoreAudioEngineImmediate()
            // Then enable routing
            guard enableRouting(false) else {
                if isRoutingRetryPending() {
                    pendingDeferredEnablePersistState = persistState
                    if persistState {
                        persistCurrentPlaybackState()
                        defaults.set(true, forKey: "eqWasEnabled")
                    }
                    return false
                }
                coreAudioEngine.setEnabled(false)
                if persistState {
                    defaults.set(false, forKey: "eqWasEnabled")
                }
                return false
            }
            syncToCoreAudioEngineImmediate()
            if persistState {
                persistCurrentPlaybackState()
            }
            DiagnosticEventStore.shared.record("eq.enabled", details: diagnosticStateDetails())
        } else {
            pendingDeferredEnablePersistState = nil
            if persistState {
                persistCurrentPlaybackState()
            }
            disableRouting(false)
            DiagnosticEventStore.shared.record("eq.disabled", details: diagnosticStateDetails())
        }

        // Save EQ enabled state for startup behavior
        if persistState {
            defaults.set(enabled, forKey: "eqWasEnabled")
        }
        return true
    }

    @MainActor
    func resolveDeferredEnable(succeeded: Bool) {
        let deferredPersistState = pendingDeferredEnablePersistState
        pendingDeferredEnablePersistState = nil
        if succeeded {
            syncToCoreAudioEngineImmediate()
            if let deferredPersistState {
                if deferredPersistState {
                    persistCurrentPlaybackState()
                    defaults.set(true, forKey: "eqWasEnabled")
                }
                DiagnosticEventStore.shared.record("eq.enabled", details: diagnosticStateDetails())
                NotificationCenter.default.post(
                    name: NSNotification.Name("EQStateChanged"),
                    object: nil,
                    userInfo: ["enabled": true]
                )
            }
        } else {
            coreAudioEngine.setEnabled(false)
            if deferredPersistState == true {
                defaults.set(false, forKey: "eqWasEnabled")
            }
        }
    }

    @MainActor
    func cancelDeferredEnableWithoutClearingIntent() {
        pendingDeferredEnablePersistState = nil
        coreAudioEngine.setEnabled(false)
    }

    func setPreampGain(_ gain: Float) {
        preampGain = Self.sanitizedPreamp(gain)
        syncToCoreAudioEngineImmediate()
        persistCurrentPlaybackState()
    }

    func setOutputBoostGain(_ gain: Float) {
        let previous = outputBoostGain
        let sanitized = Self.sanitizedOutputBoost(gain)
        outputBoostGain = sanitized
        defaults.set(sanitized, forKey: Self.outputBoostGainKey)
        syncToCoreAudioEngineImmediate()
        if abs(sanitized - previous) >= 0.01 {
            let startValue = autoeqOutputBoostStartValue ?? previous
            autoeqOutputBoostStartValue = startValue
            scheduleAutoeqOutputBoostDiagnostic(from: startValue, to: sanitized)
        }
    }

    func updateBandGain(bandId: Int, gain: Float) {
        guard bands.indices.contains(bandId), gain.isFinite else { return }
        let clampedGain = max(-20.0, min(20.0, gain))
        if Thread.isMainThread {
            leaveDirectEQ()
            bands[bandId].gain = clampedGain
            syncToCoreAudioEngine()
            schedulePlaybackStatePersistence()
            scheduleAutoeqBandEditDiagnostic(bandId: bandId, gain: clampedGain)
        } else {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.bands.indices.contains(bandId) else { return }
                self.leaveDirectEQ()
                self.bands[bandId].gain = clampedGain
                self.syncToCoreAudioEngine()
                self.schedulePlaybackStatePersistence()
                self.scheduleAutoeqBandEditDiagnostic(bandId: bandId, gain: clampedGain)
            }
        }
    }

    func resetAllBands() {
        leaveDirectEQ()
        for index in bands.indices {
            bands[index].gain = 0.0
        }
        syncToCoreAudioEngineImmediate()
        persistCurrentPlaybackState()
    }

    @discardableResult
    func restorePresetDefaults() -> Bool {
        guard let preset = PresetPersistence.load(),
              preset.gains.count == preset.mode.bandCount,
              preset.gains.allSatisfy(\.isFinite),
              preset.preamp.isFinite,
              preset.bassBoost.isFinite,
              preset.directFilters.map(AutoEQSourceFilter.validDirect) ?? true else {
            DiagnosticEventStore.shared.record("autoeq.reset", details: ["result": "unavailable"])
            return false
        }

        let restoredGains = zip(preset.gains, preset.mode.frequencies).map { gain, frequency in
            gain + Float(BassBoostCurve.gain(
                at: Double(frequency),
                amount: Double(preset.bassBoost)
            ))
        }
        restorePlayback(.init(
            mode: preset.mode, gains: restoredGains, preamp: preset.preamp, directFilters: preset.directFilters
        ))
        var details = diagnosticStateDetails()
        details["result"] = "applied"
        details["bassBoostDB"] = String(format: "%.1f", preset.bassBoost)
        DiagnosticEventStore.shared.record("autoeq.reset", details: details)
        eqLog("Preset defaults restored")
        return true
    }

    var hasPresetDefaults: Bool {
        PresetPersistence.hasSavedPreset
    }

    func applyEQValues(_ values: [Float]) {
        syncBandsToMode()
        guard values.count == bands.count else {
            eqLog("EQ values count mismatch: got \(values.count), expected \(bands.count)", level: .error)
            return
        }

        leaveDirectEQ()
        for (index, gain) in values.enumerated() {
            bands[index].gain = gain
        }
        syncToCoreAudioEngineImmediate()
        persistCurrentPlaybackState()
    }

    // MARK: - Legacy / Helpers

    func getCurrentEQValues() -> [Float] {
        bands.map(\.gain)
    }

    /// Auto Preamp Logic
    func applyAutoPreamp() {
        let previous = preampGain
        let recommended = recommendedPreampGain()
        setPreampGain(recommended)
        var details = diagnosticStateDetails()
        details["reason"] = "autoPreamp"
        details["fromPreampDB"] = String(format: "%.1f", previous)
        details["recommendedPreampDB"] = String(format: "%.1f", recommended)
        DiagnosticEventStore.shared.record("eq.autoPreamp", details: details)
        eqLog("Auto preamp applied: \(formatGain(preampGain))")
    }

    func recommendedPreampGain() -> Float {
        if let directEQFilters {
            if let limit = coreAudioEngine.directEQPreampLimit(
                directEQFilters, calibrationBands: directCalibrationBands(),
                calibrationPreamp: calibrationOverallGainDB
            ) {
                return limit
            }
            // Direct analysis can fail on a Nyquist-incompatible rate or filter set.
            // Calibration is added separately by CoreAudioEngine; keep only the base
            // preamp here so the calibration term is not applied twice.
            return min(0, preampGain)
        }
        let gains = bandMode.frequencies.map { Self.interpolatedGain(at: $0, from: bands) }
        let gain = FixedBandAutoPreamp.recommendedGain(
            mode: bandMode, gains: effectiveGains(mode: bandMode, gains: gains),
            sampleRate: Float(coreAudioEngine.processingSampleRate)
        )
        return min(0, gain - calibrationOverallGainDB)
    }

    private func effectiveGains(mode: EQBandMode, gains: [Float]) -> [Float] {
        let frequencies = EQBandMode.thirtyOneBand.frequencies
        return zip(mode.frequencies, gains).map { frequency, gain in
            let correction = calibrationAdjustments.flatMap { adjustments in
                frequencies.firstIndex(of: frequency).map { adjustments[$0] }
            } ?? 0
            let effective = gain + correction
            return effective.isFinite ? min(20, max(-20, effective)) : 0
        }
    }

    func importPreampLimit(mode: EQBandMode, gains: [Float]) -> Float? {
        guard gains.count == mode.bandCount, gains.allSatisfy(\.isFinite) else { return nil }
        let effective = effectiveGains(mode: mode, gains: gains)
        do {
            let limit = try EQConverter.preampLimit(
                mode: mode,
                gains: effective,
                sampleRate: coreAudioEngine.processingSampleRate
            )
            return min(0, limit - calibrationOverallGainDB)
        } catch {
            eqLog("Cannot compute imported EQ headroom", level: .error)
            return nil
        }
    }

    func previewFixedResponse(mode: EQBandMode, gains: [Float], preamp: Float) -> EQLinearResponse {
        let room = coreAudioEngine.roomLinearResponse
        let effective = effectiveGains(mode: mode, gains: gains)
        let bands = FixedBandEQDefinition.bands(mode: mode, gains: effective)
        return EQLinearResponse(
            sampleRate: room.sampleRate,
            coefficients: BiquadResponseCalculator.preparedCoefficients(bands: bands, sampleRate: room.sampleRate) +
                room.coefficients,
            preampDB: Self.sanitizedPreamp(preamp) + calibrationOverallGainDB + outputBoostGain + room.preampDB,
            criticalFrequencies: bands.map { Double($0.frequency) } + room.criticalFrequencies
        )
    }

    private static func sanitizedPreamp(_ gain: Float) -> Float {
        gain.isFinite
            ? max(AppConstants.EQ.minimumAutomaticPreampDB, min(20.0, gain))
            : 0.0
    }

    private static func sanitizedOutputBoost(_ gain: Float) -> Float {
        gain.isFinite ? min(max(gain, 0.0), OutputSafetyProcessor.maximumBoostDB) : 0.0
    }

    func persistCurrentPlaybackState() {
        PresetPersistence.savePlaybackState(
            mode: bandMode,
            gains: bands.map(\.gain),
            preamp: preampGain,
            directFilters: directEQFilters,
            in: defaults
        )
    }

    private func schedulePlaybackStatePersistence() {
        persistenceDebounceWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.persistCurrentPlaybackState()
        }
        persistenceDebounceWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + persistenceDebounceInterval, execute: work)
    }

    private func diagnosticStateDetails() -> [String: String] {
        let gains = bands.map(\.gain)
        return [
            "activeBands": "\(gains.filter { abs($0) >= 0.01 }.count)",
            "bandMode": bandMode.rawValue,
            "boostDB": String(format: "%.1f", outputBoostGain),
            "maxGainDB": String(format: "%.1f", gains.max() ?? 0),
            "minGainDB": String(format: "%.1f", gains.min() ?? 0),
            "preampDB": String(format: "%.1f", preampGain),
            "outputUID": AudioRouter.shared.selectedOutputDevice?.uid ?? "none",
            "sampleRateHz": String(format: "%.0f", coreAudioEngine.processingSampleRate),
            "direct": directEQFilters != nil ? "true" : "false",
            "eqEnabled": isEnabled ? "true" : "false"
        ]
    }

    private func scheduleAutoeqBandEditDiagnostic(bandId: Int, gain: Float) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.autoeqBandEditDiagnostic?.cancel()
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                var details = self.diagnosticStateDetails()
                details["reason"] = "manualBand"
                details["bandIndex"] = "\(bandId)"
                details["bandGainDB"] = String(format: "%.1f", gain)
                DiagnosticEventStore.shared.record("autoeq.bandEdit", details: details)
            }
            self.autoeqBandEditDiagnostic = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: work)
        }
    }

    private func scheduleAutoeqOutputBoostDiagnostic(from oldValue: Float, to newValue: Float) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.autoeqOutputBoostDiagnostic?.cancel()
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                var details = self.diagnosticStateDetails()
                details["reason"] = "outputBoost"
                details["fromBoostDB"] = String(format: "%.1f", oldValue)
                details["toBoostDB"] = String(format: "%.1f", newValue)
                DiagnosticEventStore.shared.record("autoeq.outputBoost", details: details)
                self.autoeqOutputBoostStartValue = nil
            }
            self.autoeqOutputBoostDiagnostic = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: work)
        }
    }

    func formatFrequency(_ freq: Float) -> String {
        let translations = LocalizationManager.shared.translations
        let key: LocalizedString = .frequencyHz
        let hz = translations[key]?[LocalizationManager.shared.currentLanguage] ?? "Hz"
        if freq >= 1000 {
            return String(format: "%.1fk %@", freq / 1000, hz)
        } else {
            return String(format: "%.0f %@", freq, hz)
        }
    }

    func formatGain(_ gain: Float) -> String {
        let translations = LocalizationManager.shared.translations
        let key: LocalizedString = .dB
        let db = translations[key]?[LocalizationManager.shared.currentLanguage] ?? "dB"
        return String(format: "%+.1f %@", gain, db)
    }
}
