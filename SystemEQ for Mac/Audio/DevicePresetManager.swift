//
//  DevicePresetManager.swift
//  SystemEQ for Mac
//
//  Issue #31: авто-перемикання пресета за обраним пристроєм виводу.
//  Мапа «UID виводу → останній застосований на ньому пресет» поповнюється при
//  кожному застосуванні; перемикання виводу відтворює збережений стан з готових
//  gain-значень — без повторного парсингу тексту пресета.
//

import Combine
import Foundation

struct DevicePresetRecord: Codable, Equatable {
    let mode: String // EQBandMode.rawValue
    let appliedGains: [Float] // з урахуванням bass boost — те, що реально грає
    let cleanGains: [Float] // без boost — для PresetPersistence
    let preamp: Float
    let bassBoost: Float
    let descriptorJSON: String // дескриптор пресета для UI AutoEQ
    var directFilters: [AutoEQSourceFilter]?
}

@MainActor
final class DevicePresetManager: ObservableObject {
    static let shared = DevicePresetManager()

    struct OutputContext: Equatable {
        let outputUID: String
        let revision: UInt64
    }

    struct AppliedPreset: Equatable {
        let context: OutputContext
        let record: DevicePresetRecord?
    }

    @Published private(set) var outputContext: OutputContext?
    @Published private(set) var appliedPreset: AppliedPreset?

    private var outputRevision: UInt64 = 0

    static let autoSwitchKey = "autoSwitchPresetPerDevice"
    private static let mapKey = "devicePresets.v1"

    // 🔧 Тести підміняють на ізольований suite — як у PresetPersistence
    nonisolated(unsafe) static var defaults: UserDefaults = .standard

    private var cancellable: AnyCancellable?

    init() {}

    /// Стежити за зміною пристрою виводу. Викликається один раз з AppStartup.
    func bind() {
        bind(
            outputUIDs: AudioRouter.shared.$selectedOutputDevice.map(\.?.uid).eraseToAnyPublisher(),
            engine: .shared
        )
    }

    func bind(outputUIDs: AnyPublisher<String?, Never>, engine: AudioEngine) {
        cancellable?.cancel()
        var hasSeeded = false
        cancellable = outputUIDs
            .compactMap(\.self)
            .removeDuplicates()
            .receive(on: RunLoop.main)
            .sink { [weak self] uid in
                guard let self else { return }
                if !hasSeeded {
                    hasSeeded = true
                    seedOutputContext(for: uid)
                } else {
                    outputChanged(to: uid, engine: engine)
                }
            }
    }

    private func seedOutputContext(for uid: String) {
        outputRevision += 1
        outputContext = OutputContext(outputUID: uid, revision: outputRevision)
    }

    // MARK: - Recording

    /// Запам'ятати щойно застосований пресет за пристроєм виводу.
    /// `outputUID: nil` — взяти поточний вибраний вивід.
    func recordApply(_ record: DevicePresetRecord, outputUID: String? = nil) {
        guard let uid = outputUID ?? AudioRouter.shared.selectedOutputDevice?.uid else {
            DiagnosticEventStore.shared.record("devicePreset.invalid", details: [
                "reason": "missingOutputUID"
            ])
            return
        }
        guard var map = loadMap() else {
            DiagnosticEventStore.shared.record("devicePreset.invalid", details: [
                "reason": "recordMapUnreadable",
                "outputUID": uid
            ])
            return
        }
        map[uid] = record
        saveMap(map)
    }

    func record(for uid: String) -> DevicePresetRecord? {
        loadMap()?[uid]
    }

    // MARK: - Switching

    private func outputChanged(to uid: String) {
        outputChanged(to: uid, engine: .shared)
    }

    func outputChanged(to uid: String, engine: AudioEngine) {
        outputRevision += 1
        let context = OutputContext(outputUID: uid, revision: outputRevision)
        outputContext = context
        let autoSwitch = Self.defaults.bool(forKey: Self.autoSwitchKey)
        guard autoSwitch else {
            DiagnosticEventStore.shared.record("devicePreset.switch", details: [
                "outputUID": uid,
                "autoSwitch": "false",
                "hasRecord": "unknown"
            ])
            return
        }
        guard let map = loadMap() else {
            DiagnosticEventStore.shared.record("devicePreset.invalid", details: [
                "outputUID": uid,
                "reason": "mapUnreadable"
            ])
            return
        }
        guard let record = map[uid] else {
            DiagnosticEventStore.shared.record("devicePreset.switch", details: [
                "outputUID": uid,
                "autoSwitch": "true",
                "hasRecord": "false"
            ])
            applyFlat(to: engine, outputUID: uid)
            appliedPreset = AppliedPreset(context: context, record: nil)
            return
        }
        DiagnosticEventStore.shared.record("devicePreset.switch", details: [
            "outputUID": uid,
            "autoSwitch": "true",
            "hasRecord": "true"
        ])
        guard let mode = EQBandMode(rawValue: record.mode),
              record.appliedGains.count == mode.bandCount,
              record.cleanGains.count == mode.bandCount,
              record.appliedGains.allSatisfy(\.isFinite),
              record.cleanGains.allSatisfy(\.isFinite),
              record.preamp.isFinite,
              record.bassBoost.isFinite,
              record.directFilters.map(AutoEQSourceFilter.validDirect) ?? true else {
            DiagnosticEventStore.shared.record("devicePreset.invalid", details: [
                "outputUID": uid,
                "reason": "invalidRecord",
                "mode": record.mode,
                "appliedGains": "\(record.appliedGains.count)",
                "preampDB": String(format: "%.1f", record.preamp)
            ])
            applyFlat(to: engine, outputUID: uid)
            appliedPreset = AppliedPreset(context: context, record: nil)
            return
        }

        engine.restorePlayback(.init(
            mode: mode, gains: record.appliedGains, preamp: record.preamp, directFilters: record.directFilters
        ))

        // Глобальний стан: наступний запуск відновить пресет саме цього виводу
        PresetPersistence.save(
            mode: mode,
            gains: record.cleanGains,
            preamp: record.preamp,
            bassBoost: record.bassBoost,
            directFilters: record.directFilters
        )
        Self.defaults.set(record.descriptorJSON, forKey: "lastAppliedPresetJSON")
        appliedPreset = AppliedPreset(context: context, record: record)

        var details: [String: String] = [
            "outputUID": uid,
            "preset": presetName(from: record.descriptorJSON),
            "mode": mode.rawValue,
            "preampDB": String(format: "%.1f", record.preamp),
            "bassBoostDB": String(format: "%.1f", record.bassBoost),
            "activeBands": "\(record.appliedGains.filter { abs($0) >= 0.01 }.count)",
            "maxGainDB": String(format: "%.1f", record.appliedGains.max() ?? 0),
            "minGainDB": String(format: "%.1f", record.appliedGains.min() ?? 0),
            "direct": record.directFilters != nil ? "true" : "false",
            "eqEnabled": engine.isEnabled ? "true" : "false"
        ]
        DiagnosticEventStore.shared.record("devicePreset.applied", details: details)

        // The exact fixed-band headroom needs a dense response sweep. Keep it
        // off the main thread; the applied state is already logged above.
        let headroomGains = record.appliedGains
        let headroomPreamp = record.preamp
        let headroomModeRaw = mode.rawValue
        let headroomUID = uid
        let headroomRate = engine.coreAudioEngine.processingSampleRate
        Task.detached(priority: .utility) {
            guard headroomRate.isFinite, headroomRate > 0,
                  let headroomMode = EQBandMode(rawValue: headroomModeRaw),
                  let limit = try? EQConverter.preampLimit(
                      mode: headroomMode, gains: headroomGains, sampleRate: headroomRate
                  ) else { return }
            DiagnosticEventStore.shared.record("devicePreset.headroom", details: [
                "outputUID": headroomUID,
                "mode": headroomModeRaw,
                "preampDB": String(format: "%.1f", headroomPreamp),
                "limitDB": String(format: "%.1f", limit),
                "unsafe": headroomPreamp > limit + 0.05 ? "true" : "false"
            ], kind: .telemetry)
        }

        dlog("Device preset applied for output \(uid)", level: .info, category: .preset)
    }

    private func applyFlat(to engine: AudioEngine, outputUID: String) {
        let mode = engine.bandMode
        let gains = [Float](repeating: 0, count: mode.bandCount)
        engine.restorePlayback(.init(mode: mode, gains: gains, preamp: 0))
        PresetPersistence.save(mode: mode, gains: gains, preamp: 0, bassBoost: 0)
        Self.defaults.removeObject(forKey: "lastAppliedPresetJSON")
        DiagnosticEventStore.shared.record("devicePreset.flat", details: [
            "outputUID": outputUID,
            "mode": mode.rawValue,
            "preampDB": "0.0",
            "eqEnabled": engine.isEnabled ? "true" : "false"
        ])
        dlog("Flat EQ applied for unmapped output \(outputUID)", level: .info, category: .preset)
    }

    private func presetName(from descriptorJSON: String) -> String {
        guard let data = descriptorJSON.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data),
              let dictionary = object as? [String: Any],
              let name = dictionary["name"] as? String else { return "unknown" }
        return name
    }

    // MARK: - Storage

    private func loadMap() -> [String: DevicePresetRecord]? {
        guard let stored = Self.defaults.object(forKey: Self.mapKey) else { return [:] }
        do {
            guard let data = stored as? Data else { throw CocoaError(.coderReadCorrupt) }
            return try JSONDecoder().decode([String: DevicePresetRecord].self, from: data)
        } catch {
            dlog("Could not load device presets; preserving stored data: \(error)", level: .error, category: .preset)
            return nil
        }
    }

    private func saveMap(_ map: [String: DevicePresetRecord]) {
        do {
            let data = try JSONEncoder().encode(map)
            Self.defaults.set(data, forKey: Self.mapKey)
        } catch {
            DiagnosticEventStore.shared.record("devicePreset.saveFailed", details: [
                "error": String(describing: error)
            ])
            dlog("Could not save device presets: \(error)", level: .error, category: .preset)
        }
    }
}
