import Combine
import Foundation

@MainActor
final class AutoEQState: ObservableObject {
    enum BandMode: String, CaseIterable, Identifiable {
        case ten = "10"
        case thirtyOne = "31"

        var id: String {
            rawValue
        }

        init(audioEngineMode: EQBandMode) {
            self = audioEngineMode == .tenBand ? .ten : .thirtyOne
        }

        var audioEngineMode: EQBandMode {
            self == .ten ? .tenBand : .thirtyOneBand
        }
    }

    struct Identity: Codable, Equatable {
        let name: String?
        let source: String?
        let path: String?
        let rawText: String?
        var target: String?
    }

    struct Engine {
        let mode: () -> EQBandMode
        let setMode: (EQBandMode) -> Void
        let gains: () -> [Float]
        let preamp: () -> Float
        let setPreamp: (Float) -> Void
        let headroom: (EQBandMode, [Float]) -> Float?
        let apply: ([Float]) -> Void
        let enabled: () -> Bool
        let enable: () -> Void
        var directFilters: () -> [AutoEQSourceFilter]? = { nil }
        var applyDirect: ([AutoEQSourceFilter], Float) -> Bool = { _, _ in false }
    }

    struct Request: Equatable {
        let generation: UUID
        let session: UUID
        let outputUID: String?
        let revision: UInt64
        let sampleRate: Double
        fileprivate let previousPlayback: Playback
    }

    fileprivate struct Playback: Equatable {
        let mode: EQBandMode
        let gains: [Float]
        let preamp: Float
        let directFilters: [AutoEQSourceFilter]?
    }

    static let shared: AutoEQState = {
        let engine = AudioEngine.shared
        let owner = AutoEQState(
            engine: Engine(
                mode: { engine.bandMode },
                setMode: { engine.bandMode = $0 },
                gains: { engine.getCurrentEQValues() },
                preamp: { engine.preampGain },
                setPreamp: { engine.setPreampGain($0) },
                headroom: { engine.importPreampLimit(mode: $0, gains: $1) },
                apply: { engine.applyEQValues($0) },
                enabled: { engine.isEnabled },
                enable: { engine.setEnabled(true) },
                directFilters: { engine.directEQFilters },
                applyDirect: { engine.applyDirectEQ($0, preamp: $1) }
            ),
            defaults: .standard,
            outputUID: { AudioRouter.shared.selectedOutputDevice?.uid },
            sampleRate: { CoreAudioEngine.shared.processingSampleRate },
            initialBassBoost: Double(PresetPersistence.load()?.bassBoost ?? 0),
            persist: { PresetPersistence.save(mode: $0, gains: $1, preamp: $2, bassBoost: $3) },
            recordApply: { DevicePresetManager.shared.recordApply($0, outputUID: $1) },
            persistDirect: { mode, gains, preamp, filters in
                PresetPersistence.save(mode: mode, gains: gains, preamp: preamp, directFilters: filters)
            }
        )
        owner.bind(to: DevicePresetManager.shared)
        Publishers.Merge4(
            engine.$bandMode.map { _ in () },
            engine.$bands.map { _ in () },
            engine.$preampGain.map { _ in () },
            engine.$directEQFilters.map { _ in () }
        )
        .sink { [weak owner] in
            DispatchQueue.main.async { owner?.synchronizePlayback() }
        }
        .store(in: &owner.cancellables)
        CoreAudioEngine.shared.$isRunning.sink { [weak owner] _ in
            DispatchQueue.main.async { owner?.environmentChanged() }
        }
        .store(in: &owner.cancellables)
        return owner
    }()

    @Published private(set) var appliedIdentity: Identity?
    @Published private(set) var previewIdentity: Identity?
    @Published private(set) var preparedImport: AutoEQPreparedPreset?
    @Published private(set) var parsed: [ParsedBand] = []
    @Published private(set) var bandMode: BandMode
    @Published private(set) var mapped: [MappedBand] = []
    @Published private(set) var bassBoost: Double
    @Published private(set) var preampDB: Double?
    @Published private(set) var importNeedsApply = false
    @Published private(set) var importCurveEdited = false
    @Published private(set) var fixedApplySelected = false
    @Published private(set) var isImporting = false
    @Published private(set) var importError: AutoEQImportError?
    @Published private(set) var playbackRestoreToken = UUID()
    @Published private var directPreview: (AutoEQImportedPreset, Identity)?
    private var retainedDirectPreview: (AutoEQImportedPreset, Identity)?

    var appliedPresetFingerprint: String? {
        guard !importCurveEdited, let appliedIdentity else { return nil }
        if let preview = directPreview, preview.1 == appliedIdentity {
            return AutoEQDatabaseService.signature(for: preview.0)
        }
        if let retained = retainedDirectPreview, retained.1 == appliedIdentity {
            return AutoEQDatabaseService.signature(for: retained.0)
        }
        if previewIdentity == appliedIdentity, let prepared = preparedImport {
            return AutoEQDatabaseService.signature(for: prepared.input)
        }
        return nil
    }

    private let engine: Engine
    private let defaults: UserDefaults
    private let outputUID: () -> String?
    private let sampleRate: () -> Double
    private let persist: (EQBandMode, [Float], Float, Float) -> Void
    private let recordApply: (DevicePresetRecord, String?) -> Void
    private let persistDirect: (EQBandMode, [Float], Float, [AutoEQSourceFilter]) -> Void
    private let prepare: @Sendable (AutoEQImportedPreset, Double) async throws -> AutoEQPreparedPreset
    private var generation = UUID()
    private var session = UUID()
    private var isActive = true
    private var context: DevicePresetManager.OutputContext?
    private var fetchTask: Task<Void, Never>?
    private var prepareTask: Task<Void, Never>?
    private var debounceTask: Task<Void, Never>?
    private var currentRequest: Request?
    private var lastPlayback: Playback
    private var appliedBassBoost: Double
    private var playbackUID: String?
    private var pendingApplyReason = "apply"
    private var pendingBandEdit: (index: Int, gain: Double)?
    private var cancellables = Set<AnyCancellable>()

    init(
        engine: Engine,
        defaults: UserDefaults,
        outputUID: @escaping () -> String?,
        sampleRate: @escaping () -> Double,
        initialBassBoost: Double = 0,
        persist: @escaping (EQBandMode, [Float], Float, Float) -> Void,
        recordApply: @escaping (DevicePresetRecord, String?) -> Void,
        persistDirect: @escaping (EQBandMode, [Float], Float, [AutoEQSourceFilter]) -> Void = { _, _, _, _ in },
        prepare: @escaping @Sendable (AutoEQImportedPreset, Double) async throws
            -> AutoEQPreparedPreset = { input, rate in
                let worker = Task
                    .detached(priority: .userInitiated) { try EQConverter(sampleRate: rate).prepare(input) }
                return try await withTaskCancellationHandler {
                    try await worker.value
                } onCancel: { worker.cancel() }
            }
    ) {
        self.engine = engine
        self.defaults = defaults
        self.outputUID = outputUID
        self.sampleRate = sampleRate
        self.persist = persist
        self.recordApply = recordApply
        self.persistDirect = persistDirect
        self.prepare = prepare
        bandMode = BandMode(audioEngineMode: engine.mode())
        bassBoost = initialBassBoost.isFinite ? initialBassBoost : 0
        appliedBassBoost = initialBassBoost.isFinite ? initialBassBoost : 0
        playbackUID = outputUID()
        lastPlayback = Playback(
            mode: engine.mode(), gains: engine.gains(), preamp: engine.preamp(), directFilters: engine.directFilters()
        )
        restorePlayback()
    }

    func bind(to manager: DevicePresetManager) {
        manager.$outputContext.compactMap(\.self).sink { [weak self] in self?.outputChanged($0) }
            .store(in: &cancellables)
        manager.$appliedPreset.compactMap(\.self).sink { [weak self] in self?.devicePresetApplied($0) }
            .store(in: &cancellables)
    }

    var activePresetName: String? {
        appliedIdentity?.name
    }
    var activePresetSource: String? {
        appliedIdentity?.source
    }
    var activePresetTarget: String? {
        appliedIdentity?.target
    }
    var activePresetPath: String? {
        appliedIdentity?.path
    }
    var appliedText: String {
        appliedIdentity?.rawText ?? ""
    }

    private func playback() -> Playback {
        Playback(
            mode: engine.mode(), gains: engine.gains(), preamp: engine.preamp(), directFilters: engine.directFilters()
        )
    }

    private var hasCurrentOutputContext: Bool {
        playbackUID == outputUID() && (context == nil || context?.outputUID == outputUID())
    }

    @discardableResult
    func beginRequest(preservePlayback: Bool = false) -> Request {
        let previousDirect = directPreview ?? retainedDirectPreview
        cancelPending()
        if preservePlayback { retainedDirectPreview = previousDirect }
        let request = Request(
            generation: generation,
            session: session,
            outputUID: outputUID(),
            revision: context?.revision ?? 0,
            sampleRate: sampleRate(),
            previousPlayback: playback()
        )
        currentRequest = request
        isImporting = isActive && hasCurrentOutputContext
        importError = nil
        return request
    }

    func isCurrent(_ request: Request) -> Bool {
        isActive && hasCurrentOutputContext && request.session == session && request.generation == generation &&
            request.outputUID == outputUID() &&
            request.revision == (context?.revision ?? 0) && sampleRate().isFinite &&
            abs(request.sampleRate - sampleRate()) < 1
    }

    func fetch(_ request: Request, _ operation: @escaping (Request) async -> Void) async {
        guard isCurrent(request) else { finishInvalidRequest(request); return }
        let task = Task { await operation(request) }
        fetchTask = task
        await task.value
        finishFetch(request)
    }

    func finishFetch(_ request: Request) {
        guard request.generation == generation else { return }
        if !isCurrent(request) {
            cancelPending()
        } else if prepareTask == nil {
            recoverDirectPreview()
            isImporting = false
        }
    }

    private func recoverDirectPreview() {
        defer { retainedDirectPreview = nil }
        guard let preview = retainedDirectPreview, let filters = preview.0.directFilters,
              filters == engine.directFilters(), preview.1 == appliedIdentity else { return }
        directPreview = preview
    }

    func report(_ error: Error, request: Request? = nil) {
        if let request, !isCurrent(request) { return }
        importError = error as? AutoEQImportError ?? .invalidSource
    }

    func startImport(
        _ input: AutoEQImportedPreset,
        identity: Identity,
        autoApply: Bool,
        preservePlayback: Bool,
        request existingRequest: Request? = nil
    ) {
        let request = existingRequest ?? beginRequest(preservePlayback: preservePlayback)
        guard isCurrent(request) else { finishInvalidRequest(request); return }
        prepareTask?.cancel()
        debounceTask?.cancel()
        isImporting = true
        importError = nil
        let newDirectPreview = !preservePlayback && input.directFilters != nil &&
            (preparedImport?.input != input || previewIdentity != identity)
        if newDirectPreview { fixedApplySelected = false }
        if !preservePlayback { directPreview = input.directFilters.map { _ in (input, identity) } }
        let prepare = prepare
        prepareTask = Task { [weak self] in
            do {
                let prepared = try await prepare(input, request.sampleRate)
                try Task.checkCancellation()
                guard let self, isCurrent(request) else { self?.finishInvalidRequest(request); return }
                let result = prepared.result(for: bandMode.audioEngineMode)
                let preservingDirect = preservePlayback &&
                    engine.directFilters() != nil &&
                    engine.directFilters() == input.directFilters
                let safePreamp: Double
                if preservingDirect {
                    appliedBassBoost = 0
                    bassBoost = 0
                    fixedApplySelected = false
                    safePreamp = Double(engine.preamp())
                } else if preservePlayback {
                    safePreamp = Double(engine.preamp())
                    bassBoost = appliedBassBoost
                } else {
                    let boost = newDirectPreview ? 0 : bassBoost
                    guard let safe = preparedPreamp(result, bassBoost: boost) else {
                        throw AutoEQImportError.insufficientHeadroom
                    }
                    safePreamp = safe
                    bassBoost = boost
                }
                directPreview = input.directFilters.map { _ in (input, identity) }
                retainedDirectPreview = nil
                preparedImport = prepared
                previewIdentity = identity
                importCurveEdited = preservePlayback && !preservingDirect
                parsed = input.displayBands.isEmpty ? [ParsedBand(freq: 1000, gain: 0)] : input.displayBands
                preampDB = safePreamp
                mapped = (preservePlayback && !preservingDirect) ? playbackMapping() : fittedMapping()
                importNeedsApply = !preservePlayback && playback() != request.previousPlayback
                isImporting = false
                prepareTask = nil
                if autoApply, !importNeedsApply { apply(reason: "import") }
            } catch is CancellationError {
                self?.finishInvalidRequest(request)
            } catch {
                guard let self else { return }
                if isCurrent(request) {
                    if preservePlayback {
                        recoverDirectPreview()
                    } else if input.directFilters != nil {
                        importCurveEdited = false
                        if newDirectPreview {
                            preparedImport = nil
                            mapped = []
                            bassBoost = 0
                            previewIdentity = identity
                            parsed = input.displayBands
                            preampDB = input.preamp
                            importNeedsApply = false
                        }
                    }
                    report(error, request: request)
                    isImporting = false
                    prepareTask = nil
                } else {
                    finishInvalidRequest(request)
                }
            }
        }
    }

    private func finishInvalidRequest(_ request: Request) {
        guard request.generation == generation else { return }
        cancelPending()
    }

    func cancelPending() {
        generation = UUID()
        fetchTask?.cancel()
        prepareTask?.cancel()
        debounceTask?.cancel()
        fetchTask = nil
        prepareTask = nil
        debounceTask = nil
        currentRequest = nil
        directPreview = nil
        retainedDirectPreview = nil
        isImporting = false
    }

    func close() {
        recordAutoEQ("autoeq.close")
        isActive = false
        session = UUID()
        cancelPending()
        restorePlayback()
    }

    @discardableResult
    func open() -> UUID {
        isActive = true
        session = UUID()
        recordAutoEQ("autoeq.open")
        return session
    }

    // MARK: - Diagnostics

    /// Persistent action log for release builds. DEBUG `dlog` lines disappear in
    /// Release; these events survive in the bounded diagnostics history so an
    /// audible change can be matched to an AutoEQ action.
    private func recordAutoEQ(
        _ name: String,
        gains: [Float]? = nil,
        preamp: Float? = nil,
        mode: EQBandMode? = nil,
        bassBoostDB: Double? = nil,
        extra: [String: String] = [:]
    ) {
        let currentGains = gains ?? engine.gains()
        let currentPreamp = preamp ?? engine.preamp()
        let currentMode = mode ?? engine.mode()
        let activeBands = currentGains.filter { abs($0) >= 0.01 }.count
        let maximum = currentGains.max() ?? 0
        let minimum = currentGains.min() ?? 0
        var details: [String: String] = [
            "mode": currentMode.rawValue,
            "preampDB": String(format: "%.1f", currentPreamp),
            "bassBoostDB": String(format: "%.1f", bassBoostDB ?? bassBoost),
            "activeBands": "\(activeBands)",
            "maxGainDB": String(format: "%.1f", maximum),
            "minGainDB": String(format: "%.1f", minimum),
            "engineEnabled": engine.enabled() ? "true" : "false",
            "outputUID": outputUID() ?? "none",
            "preset": presetLabel(appliedIdentity)
        ]
        // The store keeps at most 16 fields; callers stay within that budget.
        for (key, value) in extra where details.count < 16 {
            details[key] = value
        }
        DiagnosticEventStore.shared.record(name, details: details)
    }

    private func presetLabel(_ identity: Identity?) -> String {
        guard let identity else { return "none" }
        let name = identity.name ?? "unnamed"
        let source = identity.source ?? "unknown"
        return "\(name) [\(source)]"
    }

    var sessionToken: UUID {
        session
    }

    func isOpen(_ expectedSession: UUID) -> Bool {
        isActive && expectedSession == session
    }

    func environmentChanged() {
        if let currentRequest, !isCurrent(currentRequest) { cancelPending() }
    }

    func outputChanged(_ newContext: DevicePresetManager.OutputContext) {
        guard newContext.outputUID == outputUID(), context != newContext else { return }
        context = newContext
        playbackUID = newContext.outputUID
        cancelPending()
        restorePlayback()
    }

    func devicePresetApplied(_ event: DevicePresetManager.AppliedPreset) {
        guard event.context == context, event.context.outputUID == outputUID() else { return }
        cancelPending()
        appliedBassBoost = Double(event.record?.bassBoost ?? 0)
        restorePlayback(descriptorJSON: event.record?.descriptorJSON ?? "")
    }

    func restoreFlatPlayback() {
        cancelPending()
        appliedBassBoost = 0
        restorePlayback(descriptorJSON: "")
    }

    func restorePlayback(descriptorJSON: String? = nil) {
        let json = descriptorJSON ?? defaults.string(forKey: "lastAppliedPresetJSON") ?? ""
        appliedIdentity = json.data(using: .utf8).flatMap { try? JSONDecoder().decode(Identity.self, from: $0) }
        previewIdentity = appliedIdentity
        preparedImport = nil
        importNeedsApply = false
        fixedApplySelected = false
        bandMode = BandMode(audioEngineMode: engine.mode())
        preampDB = Double(engine.preamp())
        if let directFilters = engine.directFilters(),
           AutoEQSourceFilter.validDirect(directFilters),
           let identity = appliedIdentity {
            let directInput = AutoEQImportedPreset(
                response: .parametric(directFilters),
                preamp: Double(engine.preamp())
            )
            directPreview = (directInput, identity)
            importCurveEdited = false
            appliedBassBoost = 0
            bassBoost = 0
            mapped = playbackMapping()
            parsed = directInput.displayBands
        } else {
            directPreview = nil
            importCurveEdited = true
            bassBoost = appliedBassBoost
            mapped = playbackMapping()
            parsed = appliedIdentity == nil ? [] : [ParsedBand(freq: 1000, gain: 0)]
        }
        lastPlayback = playback()
        playbackRestoreToken = UUID()
    }

    func synchronizePlayback() {
        environmentChanged()
        let current = playback()
        let previous = lastPlayback
        guard current != previous else { return }
        lastPlayback = current
        guard !isImporting, !importNeedsApply else { return }
        debounceTask?.cancel()
        if current.directFilters != nil,
           current.directFilters == previous.directFilters,
           current.gains == previous.gains,
           current.mode == previous.mode {
            preampDB = Double(current.preamp)
            return
        }
        bassBoost = appliedBassBoost
        bandMode = BandMode(audioEngineMode: current.mode)
        preampDB = Double(current.preamp)
        mapped = playbackMapping()
        importCurveEdited = true
    }

    private func playbackMapping() -> [MappedBand] {
        let mode = engine.mode()
        let values = engine.gains()
        guard values.count == mode.bandCount else { return [] }
        return zip(mode.frequencies, values).map { frequency, gain in
            let center = Double(frequency)
            return MappedBand(
                center: center,
                gain: Double(gain) - BassBoostCurve.gain(at: center, amount: appliedBassBoost)
            )
        }
    }

    private func fittedMapping() -> [MappedBand] {
        guard let preparedImport else { return [] }
        return zip(bandMode.audioEngineMode.frequencies, preparedImport.result(for: bandMode.audioEngineMode).gains)
            .map { MappedBand(center: Double($0.0), gain: Double($0.1)) }
    }

    private func preparedPreamp(_ result: AutoEQFitResult, bassBoost: Double) -> Double? {
        let mode = bandMode.audioEngineMode
        let gains = zip(mode.frequencies, result.gains).map {
            $0.1 + Float(BassBoostCurve.gain(at: Double($0.0), amount: bassBoost))
        }
        guard let limit = engine.headroom(mode, gains) else { return nil }
        let value = min(Double(result.preamp), Double(limit))
        return value.isFinite && value >= Double(AppConstants.EQ.minimumAutomaticPreampDB) ? value : nil
    }

    func selectBandMode(_ mode: BandMode) {
        guard isActive, bandMode != mode else { return }
        let previousMode = bandMode
        let preampBefore = engine.preamp()
        if isImporting { cancelPending() }
        debounceTask?.cancel()
        let needsReview = importNeedsApply
        fixedApplySelected = true
        bandMode = mode
        if preparedImport == nil {
            // No pending AutoEQ import: a manual 10/31 switch is a real mode change.
            engine.setMode(mode.audioEngineMode)
        }
        var applied = false
        var recomputedPreamp = false
        if let preparedImport {
            let result = preparedImport.result(for: mode.audioEngineMode)
            mapped = fittedMapping()
            preampDB = Double(result.preamp)
            importCurveEdited = false
            guard let safe = preparedPreamp(result, bassBoost: bassBoost) else {
                importNeedsApply = true
                report(AutoEQImportError.insufficientHeadroom)
                recordAutoEQ("autoeq.mode", extra: [
                    "from": previousMode.audioEngineMode.rawValue,
                    "to": mode.audioEngineMode.rawValue,
                    "preparedImport": "true",
                    "applied": "false",
                    "recomputedPreamp": "false",
                    "preampBeforeDB": String(format: "%.1f", preampBefore),
                    "importNeedsApply": "true"
                ])
                return
            }
            preampDB = safe
            recomputedPreamp = true
            importNeedsApply = needsReview || !engine.enabled()
            if !importNeedsApply { applied = apply(reason: "bandMode") }
        }
        recordAutoEQ("autoeq.mode", extra: [
            "from": previousMode.audioEngineMode.rawValue,
            "to": mode.audioEngineMode.rawValue,
            "preparedImport": preparedImport != nil ? "true" : "false",
            "applied": applied ? "true" : "false",
            "recomputedPreamp": recomputedPreamp ? "true" : "false",
            "preampBeforeDB": String(format: "%.1f", preampBefore),
            "importNeedsApply": importNeedsApply ? "true" : "false"
        ])
    }

    func setBassBoost(_ value: Double) {
        guard isActive, value.isFinite, value != bassBoost else { return }
        if isImporting { cancelPending() }
        bassBoost = min(6, max(0, value))
        pendingApplyReason = "bassBoost"
        scheduleApply(delay: 50_000_000)
    }

    func editBand(at index: Int, gain: Double) {
        guard isActive, mapped.indices.contains(index), gain.isFinite, mapped[index].gain != gain else { return }
        if isImporting { cancelPending() }
        importCurveEdited = true
        mapped[index].gain = gain
        pendingApplyReason = "bandEdit"
        pendingBandEdit = (index, gain)
        scheduleApply()
    }

    func scheduleApply(delay: UInt64 = 30_000_000) {
        guard isActive, !importNeedsApply, !isImporting else { return }
        debounceTask?.cancel()
        let reason = pendingApplyReason
        pendingApplyReason = "apply"
        let request = Request(
            generation: generation,
            session: session,
            outputUID: outputUID(),
            revision: context?.revision ?? 0,
            sampleRate: sampleRate(),
            previousPlayback: playback()
        )
        debounceTask = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: delay) } catch { return }
            guard let self, isCurrent(request), !Task.isCancelled else { return }
            apply(reason: reason)
        }
    }

    var canApplyDirect: Bool {
        isActive && !isImporting && hasCurrentOutputContext && directPreview != nil
    }

    var directPreviewName: String? {
        directPreview?.1.name
    }

    var fixedDraftGains: [Float] {
        mapped.map { Float($0.gain + BassBoostCurve.gain(at: $0.center, amount: bassBoost)) }
    }

    @discardableResult
    func applyDirect() -> Bool {
        guard canApplyDirect, let (input, identity) = directPreview, let filters = input.directFilters,
              let data = try? JSONEncoder().encode(identity), let descriptor = String(data: data, encoding: .utf8)
        else {
            recordAutoEQ("autoeq.applyFailed", extra: [
                "reason": "directUnavailable",
                "path": "direct"
            ])
            return false
        }
        debounceTask?.cancel()
        let requested = Float(input.preamp ?? 0)
        let rate = sampleRate()
        guard rate.isFinite, rate > 0, filters.allSatisfy({ $0.frequency < rate / 2 }) else {
            recordAutoEQ("autoeq.applyFailed", extra: [
                "reason": "invalidSampleRate",
                "path": "direct",
                "requestedPreampDB": String(format: "%.1f", requested)
            ])
            report(AutoEQImportError.invalidSampleRate)
            return false
        }
        guard requested.isFinite, requested >= AppConstants.EQ.minimumAutomaticPreampDB,
              engine.applyDirect(filters, min(0, requested))
        else {
            recordAutoEQ("autoeq.applyFailed", extra: [
                "reason": "directApplyFailed",
                "path": "direct",
                "requestedPreampDB": String(format: "%.1f", requested)
            ])
            report(AutoEQImportError.directUnavailable)
            return false
        }
        let mode = engine.mode()
        let gains = engine.gains()
        let preamp = engine.preamp()
        let hasMatchingFit = preparedImport?.input == input
        importError = nil
        importNeedsApply = false
        importCurveEdited = false
        fixedApplySelected = false
        previewIdentity = identity
        appliedIdentity = identity
        appliedBassBoost = 0
        bassBoost = 0
        preampDB = Double(preamp)
        bandMode = BandMode(audioEngineMode: mode)
        if hasMatchingFit {
            mapped = fittedMapping()
        } else {
            preparedImport = nil
            mapped = playbackMapping()
        }
        parsed = input.displayBands
        defaults.set(descriptor, forKey: "lastAppliedPresetJSON")
        if identity.source == "Custom" {
            defaults.set(identity.rawText ?? "", forKey: "lastCustomPresetText")
            defaults.set(identity.name ?? "", forKey: "lastCustomPresetName")
        }
        recordApply(DevicePresetRecord(
            mode: mode.rawValue, appliedGains: gains, cleanGains: gains, preamp: preamp,
            bassBoost: 0, descriptorJSON: descriptor, directFilters: filters
        ), outputUID())
        persistDirect(mode, gains, preamp, filters)
        lastPlayback = playback()
        if !engine.enabled() { engine.enable() }
        let limit = CoreAudioEngine.shared.appliedDirectPreampLimit
        recordAutoEQ("autoeq.apply", gains: gains, preamp: preamp, mode: mode, bassBoostDB: 0, extra: [
            "reason": "applyDirect",
            "path": "direct",
            "requestedPreampDB": String(format: "%.1f", requested),
            "limitDB": limit.map { String(format: "%.1f", $0) } ?? "none",
            "clamped": abs(requested - preamp) > 0.05 ? "true" : "false",
            "filterCount": "\(filters.count)"
        ])
        return true
    }

    @discardableResult
    func applyFixed() -> Bool {
        fixedApplySelected = true
        return apply()
    }

    @discardableResult
    func apply(reason: String = "apply") -> Bool {
        guard isActive, !isImporting, !mapped.isEmpty else {
            recordAutoEQ("autoeq.applyFailed", extra: [
                "reason": mapped.isEmpty ? "emptyMapping" : "inactive",
                "path": "fixed"
            ])
            return false
        }
        guard hasCurrentOutputContext else {
            recordAutoEQ("autoeq.applyFailed", extra: [
                "reason": "outputChanged",
                "path": "fixed"
            ])
            cancelPending()
            return false
        }
        if !importCurveEdited, let preparedImport,
           abs(preparedImport.ten.sampleRate - sampleRate()) >= 1 {
            guard let previewIdentity else {
                recordAutoEQ("autoeq.applyFailed", extra: [
                    "reason": "missingIdentity",
                    "path": "fixed"
                ])
                return false
            }
            recordAutoEQ("autoeq.applyFailed", extra: [
                "reason": "sampleRateChanged",
                "path": "fixed"
            ])
            startImport(preparedImport.input, identity: previewIdentity, autoApply: true, preservePlayback: false)
            return false
        }
        let mode = bandMode.audioEngineMode
        let clean = mapped.map { Float($0.gain) }
        let values = fixedDraftGains
        guard values.count == mode.bandCount, clean.allSatisfy(\.isFinite), bassBoost.isFinite else {
            recordAutoEQ("autoeq.applyFailed", gains: values, extra: [
                "reason": "invalidCurve",
                "path": "fixed"
            ])
            report(AutoEQImportError.insufficientHeadroom)
            return false
        }
        guard let limit = engine.headroom(mode, values) else {
            recordAutoEQ("autoeq.applyFailed", gains: values, extra: [
                "reason": "headroomUnavailable",
                "path": "fixed"
            ])
            report(AutoEQImportError.insufficientHeadroom)
            return false
        }
        let requestedPreamp = Float(preampDB ?? 0)
        let attenuation = min(requestedPreamp, limit)
        guard attenuation.isFinite, attenuation >= AppConstants.EQ.minimumAutomaticPreampDB else {
            recordAutoEQ("autoeq.applyFailed", gains: values, extra: [
                "reason": "preampOutOfRange",
                "path": "fixed",
                "requestedPreampDB": String(format: "%.1f", requestedPreamp),
                "limitDB": String(format: "%.1f", limit)
            ])
            report(AutoEQImportError.insufficientHeadroom)
            return false
        }
        let bandEdit = pendingBandEdit
        pendingBandEdit = nil
        let identity = previewIdentity
        let descriptorJSON = identity.flatMap { try? JSONEncoder().encode($0) }.flatMap { String(
            data: $0,
            encoding: .utf8
        ) }
        engine.setMode(mode)
        engine.setPreamp(attenuation)
        engine.apply(values)
        preampDB = Double(attenuation)
        importNeedsApply = false
        appliedBassBoost = bassBoost
        appliedIdentity = identity
        if let descriptorJSON {
            defaults.set(descriptorJSON, forKey: "lastAppliedPresetJSON")
            recordApply(DevicePresetRecord(
                mode: mode.rawValue,
                appliedGains: values,
                cleanGains: clean,
                preamp: attenuation,
                bassBoost: Float(bassBoost),
                descriptorJSON: descriptorJSON
            ), outputUID())
        }
        if identity?.source == "Custom" {
            defaults.set(identity?.rawText ?? "", forKey: "lastCustomPresetText")
            defaults.set(identity?.name ?? "", forKey: "lastCustomPresetName")
        }
        persist(mode, clean, attenuation, Float(bassBoost))
        lastPlayback = playback()
        if !engine.enabled() { engine.enable() }
        var extras: [String: String] = [
            "reason": reason,
            "path": "fixed",
            "requestedPreampDB": String(format: "%.1f", requestedPreamp),
            "limitDB": String(format: "%.1f", limit),
            "clamped": abs(requestedPreamp - attenuation) > 0.05 ? "true" : "false"
        ]
        if let bandEdit, reason == "bandEdit" {
            extras["bandIndex"] = "\(bandEdit.index)"
            extras["bandGainDB"] = String(format: "%.1f", bandEdit.gain)
        }
        recordAutoEQ(
            "autoeq.apply",
            gains: values,
            preamp: attenuation,
            mode: mode,
            bassBoostDB: bassBoost,
            extra: extras
        )
        return true
    }
}
