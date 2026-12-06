//
//  CalibrationEngine.swift
//  SystemEQ for Mac
//
//  Calibration Engine - Equal Loudness (Neutralizer-style) + Room Correction
//

import Accelerate
import AVFoundation
import Combine
import Foundation

/// Calibration profile for equal loudness calibration or room correction
public struct CalibrationProfile: Codable, Identifiable, Hashable {
    public struct NotchFilter: Codable, Hashable {
        public var frequency: Float
        public var gain: Float
        public var q: Float

        var isValid: Bool {
            frequency.isFinite && frequency > 0 && gain.isFinite && q.isFinite && q > 0
        }
    }

    public let id: UUID
    public var name: String
    public var createdAt: Date
    public var type: CalibrationType

    /// Frequency adjustments (31 bands)
    public var bands: [Float] // dB adjustments per band

    /// Metadata
    public var notes: String
    public var notchFilters: [NotchFilter]
    public var sourceBandMode: EQBandMode?
    public var overallGainDB: Float

    private enum CodingKeys: String, CodingKey {
        case id
        case name
        case createdAt
        case type
        case bands
        case notes
        case notchFilters
        case sourceBandMode
        case overallGainDB
    }

    var isValid: Bool {
        !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
            bands.count == 31 && bands.allSatisfy(\.isFinite) && notchFilters.allSatisfy(\.isValid) &&
            overallGainDB.isFinite && (-20...0).contains(overallGainDB)
    }

    public init(
        id: UUID = UUID(),
        name: String,
        type: CalibrationType,
        bands: [Float] = Array(repeating: 0.0, count: 31),
        notes: String = "",
        notchFilters: [NotchFilter] = [],
        sourceBandMode: EQBandMode? = nil,
        overallGainDB: Float = 0
    ) {
        self.id = id
        self.name = name
        self.createdAt = Date()
        self.type = type
        self.bands = bands
        self.notes = notes
        self.notchFilters = notchFilters
        self.sourceBandMode = sourceBandMode
        self.overallGainDB = overallGainDB
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        createdAt = try container.decode(Date.self, forKey: .createdAt)
        type = try container.decode(CalibrationType.self, forKey: .type)
        bands = try container.decode([Float].self, forKey: .bands)
        notes = try container.decode(String.self, forKey: .notes)
        notchFilters = try container.contains(.notchFilters)
            ? container.decode([NotchFilter].self, forKey: .notchFilters) : []
        sourceBandMode = try container.decodeIfPresent(EQBandMode.self, forKey: .sourceBandMode)
        overallGainDB = try container.contains(.overallGainDB)
            ? container.decode(Float.self, forKey: .overallGainDB) : 0
        guard notchFilters.allSatisfy(\.isValid), overallGainDB.isFinite,
              (-20...0).contains(overallGainDB) else {
            throw DecodingError.dataCorruptedError(
                forKey: .notchFilters, in: container, debugDescription: "Invalid room notch filter parameters"
            )
        }
    }
}

struct CalibrationProfileDraft {
    private let original: CalibrationProfile
    private let originalBandInputs: [String]
    private let decimalSeparator: String
    var name: String
    var notes: String
    var bandInputs: [String]
    var overallGainDB: Float

    var visibleBandIndices: [Int] {
        let frequencies = EQBandMode.thirtyOneBand.frequencies
        return (original.sourceBandMode ?? .thirtyOneBand).frequencies.compactMap { frequencies.firstIndex(of: $0) }
    }

    init(_ profile: CalibrationProfile, locale: Locale = .current) {
        original = profile
        name = profile.name
        notes = profile.notes
        overallGainDB = profile.overallGainDB
        decimalSeparator = locale.decimalSeparator ?? "."
        originalBandInputs = profile.bands.map { $0.formatted(.number.locale(locale)) }
        bandInputs = originalBandInputs
    }

    var updatedProfile: CalibrationProfile? {
        guard original.bands.count == 31, original.bands.allSatisfy(\.isFinite), bandInputs.count == 31 else {
            return nil
        }
        var profile = original
        profile.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        profile.notes = notes
        profile.overallGainDB = overallGainDB
        for index in bandInputs.indices where bandInputs[index] != originalBandInputs[index] {
            let input = bandInputs[index].trimmingCharacters(in: .whitespacesAndNewlines)
                .replacingOccurrences(of: decimalSeparator, with: ".")
            guard let gain = Float(input), gain.isFinite else { return nil }
            profile.bands[index] = gain
        }
        return profile.isValid ? profile : nil
    }
}

public enum CalibrationType: String, Codable, CaseIterable {
    case equalLoudness = "Equal Loudness"
    case roomCorrection = "Room Correction"
    case custom = "Custom"
}

/// Calibration mode - determines whether to disable EQ during calibration
public enum CalibrationMode: String, CaseIterable {
    case clean = "Clean Calibration"
    case combined = "Combined Calibration"

    var description: String {
        switch self {
        case .clean:
            "Calibrate pure speakers/headphones (EQ will be disabled)"
        case .combined:
            "Calibrate with current EQ preset active"
        }
    }

    var icon: String {
        switch self {
        case .clean:
            "waveform.path"
        case .combined:
            "waveform.path.badge.plus"
        }
    }
}

/// Calibration Engine - manages equal loudness calibration and profiles
public final class CalibrationEngine: ObservableObject {
    public static let shared = CalibrationEngine()

    // MARK: - Published Properties

    @Published public var profiles: [CalibrationProfile] = []
    @Published public var activeProfile: CalibrationProfile?
    @Published public var isTestTonePlaying: Bool = false
    @Published public var currentTestFrequency: Double = 1000.0

    // MARK: - Equal Loudness Properties

    @Published public var referenceFrequency: Double = 1000.0
    @Published public var referenceLevel: Float = -20.0 // dB
    @Published public var isReferenceSet: Bool = false
    @Published public var isPlayingReference: Bool = false
    @Published public var comparisonMode: Bool = false // Alternating reference/test
    @Published public var currentTestLevel: Float = -20.0 // Current test level for comparison

    // MARK: - Calibration Mode State

    private var savedEQEnabled: Bool = false
    private var isCalibrating: Bool = false
    private var comparisonWorkItem: DispatchWorkItem?
    private var comparisonSessionID: UInt64 = 0
    private var playbackGeneration: UInt64 = 0
    private var comparisonTestIsPlaying = false

    // MARK: - Test Tone Generator

    private var audioEngine: AVAudioEngine?
    private var playerNode: AVAudioPlayerNode?
    private var testToneBuffer: AVAudioPCMBuffer?
    private var isAudioEngineSetup: Bool = false
    private let eqEngine: AudioEngine
    private let defaults: UserDefaults?
    private let storedProfilesURL: URL?

    private static let activeProfileIDKey = "activeCalibrationProfileID"

    private let profilesQueue: DispatchQueue
    private let profilePersistenceState = ProfilePersistenceState()
    private var didFinishLoadingProfiles = false
    private var lastLoadSucceeded = false
    private var activeProfileSelectionRevision = 0
    private var profilesRevision = 0
    private var deletedProfileIDsWhileLoading: Set<UUID> = []
    private var loadCompletionContinuations: [CheckedContinuation<Void, Never>] = []

    private enum ProfileMutation {
        case upsert(CalibrationProfile)
        case delete(UUID)
    }

    private final class ProfilePersistenceState: @unchecked Sendable {
        var profiles: [CalibrationProfile] = []
        var needsWrite = false
        var loadFailed = false
    }

    // MARK: - Calibration Signal Type

    @Published public var useFilteredNoise: Bool = true // true = filtered pink noise, false = pure tone
    @Published public var isPlayingLoop: Bool = false // For continuous test tone playback

    // MARK: - Standard Frequencies (31-band)

    public let standardFrequencies: [Double] = [
        20, 25, 31.5, 40, 50, 63, 80, 100, 125, 160,
        200, 250, 315, 400, 500, 630, 800, 1000, 1250, 1600,
        2000, 2500, 3150, 4000, 5000, 6300, 8000, 10000, 12500, 16000, 20000
    ]

    // MARK: - Initialization

    init(
        eqEngine: AudioEngine = .shared,
        defaults: UserDefaults? = nil,
        profilesURL: URL? = nil,
        audioEngine: AVAudioEngine? = nil,
        playerNode: AVAudioPlayerNode? = nil,
        loadStoredProfiles: Bool = true,
        profilesQueue: DispatchQueue = DispatchQueue(label: "com.systemeq.calibration-profiles", qos: .utility)
    ) {
        self.eqEngine = eqEngine
        self.defaults = defaults ?? (profilesURL == nil && !TestHostRuntime.isActive ? .standard : nil)
        storedProfilesURL = profilesURL
        self.audioEngine = audioEngine
        self.playerNode = playerNode
        self.profilesQueue = profilesQueue
        isAudioEngineSetup = audioEngine != nil && playerNode != nil
        if loadStoredProfiles { loadProfiles() } else { didFinishLoadingProfiles = true }
        // ⚡ OPTIMIZATION: Lazy initialization - setup audio engine only when needed
        // setupAudioEngine() - moved to ensureAudioEngineSetup()
    }

    // MARK: - Audio Engine Setup

    /// ⚡ OPTIMIZATION: Lazy setup - only initialize when first needed
    private func ensureAudioEngineSetup() {
        guard !isAudioEngineSetup else { return }

        audioEngine = AVAudioEngine()
        playerNode = AVAudioPlayerNode()

        guard let engine = audioEngine, let player = playerNode else { return }

        engine.attach(player)

        guard let format = AVAudioFormat(
            standardFormatWithSampleRate: 48000,
            channels: 2
        ) else { return }

        engine.connect(player, to: engine.mainMixerNode, format: format)

        do {
            try engine.start()
            isAudioEngineSetup = true
            dlog("✅ CalibrationEngine: Audio engine started (lazy init)", category: .calibration)
        } catch {
            dlog("❌ CalibrationEngine: Failed to start audio engine: \(error)", category: .calibration)
        }
    }

    /// ⚡ OPTIMIZATION: Stop audio engine when not in use to save CPU
    private func stopAudioEngineIfNeeded() {
        guard isAudioEngineSetup else { return }
        guard !isTestTonePlaying, !isPlayingReference, !isPlayingLoop, !comparisonMode else { return }

        audioEngine?.stop()
        isAudioEngineSetup = false
        dlog("💤 CalibrationEngine: Audio engine stopped (not in use)", category: .calibration)
    }

    // MARK: - Test Tone Generation

    /// Play calibration signal (pink noise or tone) at specific frequency
    public func playCalibrationSignal(
        frequency: Double,
        duration: TimeInterval = 2.0,
        amplitude: Float = 0.3,
        isReference: Bool = false
    ) {
        if useFilteredNoise {
            playFilteredPinkNoise(
                frequency: frequency,
                duration: duration,
                amplitude: amplitude,
                isReference: isReference
            )
        } else {
            playTestTone(frequency: frequency, duration: duration, amplitude: amplitude, isReference: isReference)
        }
    }

    /// Play test tone at specific frequency
    public func playTestTone(
        frequency: Double,
        duration: TimeInterval = 2.0,
        amplitude: Float = 0.3,
        isReference: Bool = false,
        volumeControlled: Bool = false
    ) {
        ensureAudioEngineSetup()
        guard let player = playerNode else { return }

        currentTestFrequency = frequency

        let sampleRate: Double = 48000
        let frameCount = AVAudioFrameCount(sampleRate * duration)

        guard let format = AVAudioFormat(
            standardFormatWithSampleRate: sampleRate,
            channels: 2
        ) else { return }

        guard let buffer = AVAudioPCMBuffer(
            pcmFormat: format,
            frameCapacity: frameCount
        ) else { return }

        buffer.frameLength = frameCount

        // Generate sine wave
        let angularFrequency = 2.0 * .pi * frequency / sampleRate

        for frame in 0..<Int(frameCount) {
            let sample = Float(sin(angularFrequency * Double(frame))) * (volumeControlled ? 1 : amplitude)

            // Stereo
            buffer.floatChannelData?[0][frame] = sample
            buffer.floatChannelData?[1][frame] = sample
        }

        // Apply fade in/out to avoid clicks
        applyFadeInOut(buffer: buffer, fadeDuration: 0.05)

        testToneBuffer = buffer

        playbackGeneration &+= 1
        let generation = playbackGeneration
        player.stop()
        player.volume = volumeControlled ? Self.normalizedAmplitude(amplitude) : 1
        isPlayingLoop = false
        player.scheduleBuffer(buffer, at: nil, options: [], completionHandler: { [weak self] in
            DispatchQueue.main.async {
                guard let self, self.playbackGeneration == generation else { return }
                self.isTestTonePlaying = false
                if isReference {
                    self.isPlayingReference = false
                }
            }
        })

        player.play()
        isTestTonePlaying = true

        dlog("🔊 Playing test tone: \(Int(frequency)) Hz", category: .calibration)
    }

    /// Play test tone in continuous loop (for real-time adjustment)
    public func playTestToneLoop(frequency: Double, amplitude: Float = 0.3) {
        ensureAudioEngineSetup()
        guard let player = playerNode else { return }

        currentTestFrequency = frequency

        let sampleRate: Double = 48000
        let duration: TimeInterval = 2.0
        let frameCount = AVAudioFrameCount(sampleRate * duration)

        guard let format = AVAudioFormat(
            standardFormatWithSampleRate: sampleRate,
            channels: 2
        ) else { return }

        guard let buffer = AVAudioPCMBuffer(
            pcmFormat: format,
            frameCapacity: frameCount
        ) else { return }

        buffer.frameLength = frameCount

        // Generate sine wave
        let angularFrequency = 2.0 * .pi * frequency / sampleRate

        for frame in 0..<Int(frameCount) {
            let sample = Float(sin(angularFrequency * Double(frame)))

            // Stereo
            buffer.floatChannelData?[0][frame] = sample
            buffer.floatChannelData?[1][frame] = sample
        }

        // Apply fade in/out to avoid clicks
        applyFadeInOut(buffer: buffer, fadeDuration: 0.05)

        testToneBuffer = buffer

        playbackGeneration &+= 1
        comparisonTestIsPlaying = false
        player.stop()
        player.volume = Self.normalizedAmplitude(amplitude)

        // Schedule buffer with looping
        player.scheduleBuffer(buffer, at: nil, options: .loops, completionHandler: nil)

        player.play()
        isTestTonePlaying = true
        isPlayingLoop = true

        dlog("🔊 Playing test tone loop: \(Int(frequency)) Hz", category: .calibration)
    }

    /// Update amplitude of currently playing loop
    public func updateLoopAmplitude(_ newAmplitude: Float) {
        guard isPlayingLoop, let player = playerNode else { return }
        player.volume = Self.normalizedAmplitude(newAmplitude)
    }

    public func updatePinkNoiseLoopAmplitude(_ newAmplitude: Float) {
        updateLoopAmplitude(newAmplitude)
    }

    private static func normalizedAmplitude(_ amplitude: Float) -> Float {
        amplitude.isFinite ? min(max(amplitude, 0), 1) : 0
    }

    /// Play filtered pink noise at specific frequency band
    public func playFilteredPinkNoise(
        frequency: Double,
        duration: TimeInterval = 2.0,
        amplitude: Float = 0.3,
        isReference: Bool = false,
        volumeControlled: Bool = false
    ) {
        ensureAudioEngineSetup()
        guard let player = playerNode else { return }

        currentTestFrequency = frequency

        // Generate pink noise buffer
        guard let pinkBuffer = generatePinkNoiseBuffer(duration: duration) else { return }

        // Apply band-pass filter around target frequency
        guard let filtered = applyBandPassFilterToBuffer(
            buffer: pinkBuffer,
            centerFrequency: frequency,
            bandwidth: 1.0 / 3.0 // 1/3 octave
        ) else { return }

        // Scale amplitude
        scaleBufferAmplitude(filtered, amplitude: volumeControlled ? 1 : amplitude)

        testToneBuffer = filtered

        playbackGeneration &+= 1
        let generation = playbackGeneration
        player.stop()
        player.volume = volumeControlled ? Self.normalizedAmplitude(amplitude) : 1
        isPlayingLoop = false
        player.scheduleBuffer(filtered, at: nil, options: [], completionHandler: { [weak self] in
            DispatchQueue.main.async {
                guard let self, self.playbackGeneration == generation else { return }
                self.isTestTonePlaying = false
                if isReference {
                    self.isPlayingReference = false
                }
            }
        })

        player.play()
        isTestTonePlaying = true

        dlog("🔊 Playing filtered pink noise: \(Int(frequency)) Hz", category: .calibration)
    }

    /// Generate pink noise buffer using Voss-McCartney algorithm
    private func generatePinkNoiseBuffer(duration: TimeInterval) -> AVAudioPCMBuffer? {
        let sampleRate: Double = 48000
        let frameCount = AVAudioFrameCount(sampleRate * duration)

        guard let format = AVAudioFormat(
            standardFormatWithSampleRate: sampleRate,
            channels: 2
        ) else { return nil }

        guard let buffer = AVAudioPCMBuffer(
            pcmFormat: format,
            frameCapacity: frameCount
        ) else { return nil }

        buffer.frameLength = frameCount

        // Simple pink noise generation (Voss-McCartney inspired)
        var generators: [Float] = (0..<16).map { _ in Float.random(in: -1.0...1.0) }
        var counter: UInt32 = 0
        var runningSum = generators.reduce(0, +)

        for frame in 0..<Int(frameCount) {
            // White noise for top octave
            let white = Float.random(in: -1.0...1.0) * 0.5

            // Update one generator based on trailing zeros
            let index = counter.trailingZeroBitCount
            if index < 16 {
                runningSum -= generators[index]
                let newValue = Float.random(in: -1.0...1.0)
                generators[index] = newValue
                runningSum += newValue
            }

            counter = counter &+ 1

            // Combine pink and white
            let pink = (runningSum + white) * 0.1
            let sample = max(-1.0, min(1.0, pink))

            // Stereo
            buffer.floatChannelData?[0][frame] = sample
            buffer.floatChannelData?[1][frame] = sample
        }

        return buffer
    }

    /// Apply band-pass filter to isolate frequency band
    private func applyBandPassFilterToBuffer(
        buffer: AVAudioPCMBuffer,
        centerFrequency: Double,
        bandwidth: Double
    ) -> AVAudioPCMBuffer? {
        guard let inputLeft = buffer.floatChannelData?[0] else { return nil }
        let frameCount = Int(buffer.frameLength)

        // Create output buffer
        guard let outputBuffer = AVAudioPCMBuffer(
            pcmFormat: buffer.format,
            frameCapacity: buffer.frameCapacity
        ) else { return nil }

        outputBuffer.frameLength = buffer.frameLength

        guard let outLeft = outputBuffer.floatChannelData?[0],
              let outRight = outputBuffer.floatChannelData?[1] else { return nil }

        // Calculate filter frequencies
        let lowFreq = centerFrequency * pow(2.0, -bandwidth / 2.0)
        let highFreq = centerFrequency * pow(2.0, bandwidth / 2.0)

        // Simple high-pass filter
        let hpAlpha = Float(1.0 / (1.0 + 2.0 * .pi * lowFreq / 48000))
        var hpPrevIn: Float = 0.0
        var hpPrevOut: Float = 0.0

        for i in 0..<frameCount {
            let input = inputLeft[i]
            let output = hpAlpha * (hpPrevOut + input - hpPrevIn)
            outLeft[i] = output
            hpPrevIn = input
            hpPrevOut = output
        }

        // Simple low-pass filter
        let lpAlpha = Float(2.0 * .pi * highFreq / 48000 / (1.0 + 2.0 * .pi * highFreq / 48000))
        var lpPrevOut: Float = 0.0

        for i in 0..<frameCount {
            let input = outLeft[i]
            let output = lpAlpha * input + (1.0 - lpAlpha) * lpPrevOut
            outLeft[i] = output
            lpPrevOut = output
        }

        // Copy to right channel
        for i in 0..<frameCount {
            outRight[i] = outLeft[i]
        }

        // Compensate for filter attenuation
        scaleBufferAmplitude(outputBuffer, amplitude: 3.0)

        return outputBuffer
    }

    /// Scale buffer amplitude
    private func scaleBufferAmplitude(_ buffer: AVAudioPCMBuffer, amplitude: Float) {
        guard let channelData = buffer.floatChannelData else { return }
        let frameCount = Int(buffer.frameLength)

        for channel in 0..<Int(buffer.format.channelCount) {
            for i in 0..<frameCount {
                channelData[channel][i] *= amplitude
            }
        }
    }

    /// Stop test tone
    public func stopTestTone() {
        dlog(
            "🔇 stopTestTone() called - isPlayingLoop: \(isPlayingLoop), isPlayingReference: \(isPlayingReference)",
            category: .calibration
        )
        playbackGeneration &+= 1
        comparisonTestIsPlaying = false
        playerNode?.stop()
        isTestTonePlaying = false
        isPlayingReference = false
        isPlayingLoop = false
        dlog("🔇 Test tone stopped - flags reset", category: .calibration)

        // ⚡ OPTIMIZATION: Stop audio engine after delay if nothing is playing
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            self?.stopAudioEngineIfNeeded()
        }
    }

    /// Apply fade in/out to buffer to avoid clicks
    private func applyFadeInOut(buffer: AVAudioPCMBuffer, fadeDuration: TimeInterval) {
        guard let channelData = buffer.floatChannelData else { return }

        let sampleRate = buffer.format.sampleRate
        let fadeSamples = Int(fadeDuration * sampleRate)
        let frameCount = Int(buffer.frameLength)

        for channel in 0..<Int(buffer.format.channelCount) {
            // Fade in
            for i in 0..<min(fadeSamples, frameCount) {
                let gain = Float(i) / Float(fadeSamples)
                channelData[channel][i] *= gain
            }

            // Fade out
            for i in 0..<min(fadeSamples, frameCount) {
                let index = frameCount - 1 - i
                let gain = Float(i) / Float(fadeSamples)
                channelData[channel][index] *= gain
            }
        }
    }

    // MARK: - Profile Management

    /// Create new profile
    public func createProfile(name: String, type: CalibrationType) -> CalibrationProfile {
        let profile = CalibrationProfile(name: name, type: type)
        profiles.append(profile)
        profilesDidChange(.upsert(profile))
        dlog("✅ Created calibration profile: \(name)", category: .calibration)
        return profile
    }

    /// Update profile
    @discardableResult
    public func updateProfile(_ profile: CalibrationProfile) -> Bool {
        guard profile.isValid, let index = profiles.firstIndex(where: { $0.id == profile.id }) else { return false }
        if activeProfile?.id == profile.id {
            guard applyProfile(profile) else {
                DiagnosticEventStore.shared.record("calibration.updated", details: [
                    "profile": profile.name,
                    "result": "applyFailed"
                ])
                return false
            }
            activeProfile = profile
            DiagnosticEventStore.shared.record("calibration.updated", details: [
                "profile": profile.name,
                "result": "applied",
                "overallGainDB": String(format: "%.1f", profile.overallGainDB),
                "notchCount": "\(profile.notchFilters.count)",
                "activeBands": "\(profile.bands.filter { abs($0) >= 0.01 }.count)"
            ])
        }
        profiles[index] = profile
        profilesDidChange(.upsert(profile))
        dlog("✅ Updated calibration profile: \(profile.name)", category: .calibration)
        return true
    }

    @MainActor
    func saveEditedProfile(_ profile: CalibrationProfile) async -> Bool {
        guard let original = profiles.first(where: { $0.id == profile.id }),
              original.isValid,
              updateProfile(profile) else { return false }
        let state = profilePersistenceState
        return await withCheckedContinuation { continuation in
            profilesQueue.async { [weak self] in
                let saved = !state.needsWrite && !state.loadFailed
                DispatchQueue.main.async {
                    guard let self else { continuation.resume(returning: false); return }
                    if !saved, let index = self.profiles.firstIndex(where: { $0 == profile }) {
                        if self.activeProfile?.id == profile.id {
                            if self.applyProfile(original) {
                                self.activeProfile = original
                            } else {
                                dlog("Failed to restore calibration correction", category: .calibration)
                            }
                        }
                        self.profiles[index] = original
                        self.profilesDidChange(.upsert(original))
                    }
                    continuation.resume(returning: saved)
                }
            }
        }
    }

    @MainActor
    func saveAndActivateMeasuredRoomProfile(
        _ profile: CalibrationProfile,
        preparePlayback: () -> Void = {}
    ) -> Bool {
        guard didFinishLoadingProfiles, lastLoadSucceeded,
              profile.type == .roomCorrection, profile.isValid else { return false }
        let url = profilesURL
        let state = profilePersistenceState
        let saved = profilesQueue.sync {
            guard !state.loadFailed else { return false }
            var updated = state.profiles
            if let index = updated.firstIndex(where: { $0.id == profile.id }) {
                updated[index] = profile
            } else {
                updated.append(profile)
            }
            do {
                try JSONEncoder().encode(updated).write(to: url, options: .atomic)
                state.profiles = updated
                state.needsWrite = false
                return true
            } catch {
                dlog("Failed to save measured room profile: \(error)", level: .error, category: .calibration)
                return false
            }
        }
        guard saved else { return false }
        preparePlayback()
        guard activateProfile(profile) else { return false }
        if let index = profiles.firstIndex(where: { $0.id == profile.id }) {
            profiles[index] = profile
        } else {
            profiles.append(profile)
        }
        profilesRevision &+= 1
        return true
    }

    /// Delete profile
    public func deleteProfile(_ profile: CalibrationProfile) {
        profiles.removeAll { $0.id == profile.id }
        if activeProfile?.id == profile.id {
            deactivateProfile()
        } else if persistedActiveProfileID() == profile.id {
            clearPersistedActiveProfileID()
            activeProfileSelectionRevision &+= 1
        }
        profilesDidChange(.delete(profile.id))
        dlog("🗑️ Deleted calibration profile: \(profile.name)", category: .calibration)
    }

    /// Activate profile
    @discardableResult
    public func activateProfile(_ profile: CalibrationProfile) -> Bool {
        guard applyProfile(profile) else {
            DiagnosticEventStore.shared.record("calibration.activateFailed", details: [
                "profile": profile.name,
                "reason": "invalidProfile"
            ])
            dlog("Invalid calibration profile", category: .calibration)
            return false
        }
        activeProfile = profile
        persistActiveProfileID(profile.id)
        activeProfileSelectionRevision &+= 1
        if !eqEngine.coreAudioEngine.isRunning || !eqEngine.coreAudioEngine.isEnabled {
            if eqEngine.setEnabled(true) {
                NotificationCenter.default.post(
                    name: NSNotification.Name("EQStateChanged"),
                    object: nil,
                    userInfo: ["enabled": true]
                )
            }
        }
        DiagnosticEventStore.shared.record("calibration.activated", details: [
            "profile": profile.name,
            "overallGainDB": String(format: "%.1f", profile.overallGainDB),
            "notchCount": "\(profile.notchFilters.count)",
            "activeBands": "\(profile.bands.filter { abs($0) >= 0.01 }.count)",
            "maxGainDB": String(format: "%.1f", profile.bands.max() ?? 0),
            "minGainDB": String(format: "%.1f", profile.bands.min() ?? 0),
            "eqEnabled": eqEngine.coreAudioEngine.isEnabled ? "true" : "false"
        ])
        dlog("✅ Activated calibration profile: \(profile.name)", category: .calibration)
        return true
    }

    public func deactivateProfile() {
        let previousProfile = activeProfile?.name ?? "none"
        activeProfile = nil
        clearPersistedActiveProfileID()
        activeProfileSelectionRevision &+= 1
        eqEngine.setCalibrationAdjustments(nil)
        eqEngine.coreAudioEngine.clearRoomNotchFilters()
        DiagnosticEventStore.shared.record("calibration.deactivated", details: [
            "profile": previousProfile,
            "eqEnabled": eqEngine.coreAudioEngine.isEnabled ? "true" : "false"
        ])
        dlog("🔄 Deactivated calibration profile", category: .calibration)
    }

    @MainActor
    @discardableResult
    func restoreActiveProfile(for startupMode: EQStartupMode = .restoreLastState) async -> Bool {
        guard startupMode != .startClean,
              activeProfileSelectionRevision == 0,
              activeProfile == nil,
              let savedID = persistedActiveProfileID()
        else { return false }

        await waitForProfileLoad()

        guard lastLoadSucceeded,
              activeProfileSelectionRevision == 0,
              activeProfile == nil,
              persistedActiveProfileID() == savedID,
              let profile = profiles.first(where: { $0.id == savedID }),
              applyProfile(profile)
        else { return false }
        activeProfile = profile
        dlog("✅ Restored active calibration profile: \(profile.name)", category: .calibration)
        return true
    }

    private func persistedActiveProfileID() -> UUID? {
        guard let raw = defaults?.string(forKey: Self.activeProfileIDKey) else { return nil }
        return UUID(uuidString: raw)
    }

    private func persistActiveProfileID(_ id: UUID) {
        defaults?.set(id.uuidString, forKey: Self.activeProfileIDKey)
    }

    private func clearPersistedActiveProfileID() {
        defaults?.removeObject(forKey: Self.activeProfileIDKey)
    }

    private func applyProfile(_ profile: CalibrationProfile) -> Bool {
        guard profile.isValid,
              eqEngine.setCalibrationAdjustments(profile.bands, overallGainDB: profile.overallGainDB)
        else { return false }
        eqEngine.coreAudioEngine.applyRoomNotchFilters(profile.notchFilters.map {
            (frequency: $0.frequency, gain: $0.gain, q: $0.q)
        })
        return true
    }

    // MARK: - Persistence

    private var profilesURL: URL {
        if let storedProfilesURL { return storedProfilesURL }
        let documentsPath = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return documentsPath.appendingPathComponent("CalibrationProfiles.json")
    }

    private func profilesDidChange(_ mutation: ProfileMutation) {
        profilesRevision &+= 1
        if !didFinishLoadingProfiles, case let .delete(id) = mutation {
            deletedProfileIDsWhileLoading.insert(id)
        }
        persist(mutation)
    }

    private func persist(_ mutation: ProfileMutation) {
        let url = profilesURL
        let state = profilePersistenceState
        profilesQueue.async {
            guard !state.loadFailed else {
                state.needsWrite = true
                dlog("Refusing to overwrite unreadable calibration profiles", level: .error, category: .calibration)
                return
            }
            var profiles = state.profiles

            switch mutation {
            case let .upsert(profile):
                if let index = profiles.firstIndex(where: { $0.id == profile.id }) {
                    profiles[index] = profile
                } else {
                    profiles.append(profile)
                }
            case let .delete(id):
                profiles.removeAll { $0.id == id }
            }
            state.profiles = profiles
            state.needsWrite = true

            do {
                let data = try JSONEncoder().encode(profiles)
                try data.write(to: url, options: .atomic)
                state.needsWrite = false
                dlog("💾 Saved \(profiles.count) calibration profiles", category: .calibration)
            } catch {
                dlog("❌ Failed to save profiles: \(error)", level: .error, category: .calibration)
            }
        }
    }

    private func loadProfiles() {
        let url = profilesURL
        let revision = profilesRevision
        let state = profilePersistenceState
        profilesQueue.async { [weak self] in
            let result: Result<[CalibrationProfile]?, Error>
            do {
                let data = try Data(contentsOf: url)
                let profiles = try JSONDecoder().decode([CalibrationProfile].self, from: data)
                state.profiles = profiles
                state.loadFailed = false
                result = .success(profiles)
            } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
                state.profiles = []
                state.loadFailed = false
                result = .success(nil)
            } catch {
                state.profiles = []
                state.loadFailed = true
                result = .failure(error)
            }
            DispatchQueue.main.async { self?.finishLoadingProfiles(result, revision: revision) }
        }
    }

    private func finishLoadingProfiles(_ result: Result<[CalibrationProfile]?, Error>, revision: Int) {
        let loadSucceeded: Bool
        switch result {
        case let .success(loadedProfiles?):
            if profilesRevision != revision {
                let currentProfiles = profiles
                var currentProfilesByID: [UUID: CalibrationProfile] = [:]
                for profile in currentProfiles {
                    currentProfilesByID[profile.id] = profile
                }
                let loadedIDs = Set(loadedProfiles.map(\.id))
                profiles = loadedProfiles
                    .filter { !deletedProfileIDsWhileLoading.contains($0.id) }
                    .map { currentProfilesByID[$0.id] ?? $0 }
                profiles.append(contentsOf: currentProfiles.filter { !loadedIDs.contains($0.id) })
            } else {
                profiles = loadedProfiles
            }
            loadSucceeded = true
            dlog("✅ Loaded \(loadedProfiles.count) calibration profiles", category: .calibration)
        case .success(nil):
            loadSucceeded = true
            dlog("ℹ️ No saved calibration profiles found", category: .calibration)
        case let .failure(error):
            loadSucceeded = false
            dlog("❌ Failed to load profiles: \(error)", category: .calibration)
        }

        lastLoadSucceeded = loadSucceeded
        didFinishLoadingProfiles = true
        deletedProfileIDsWhileLoading.removeAll()
        let continuations = loadCompletionContinuations
        loadCompletionContinuations.removeAll()
        continuations.forEach { $0.resume() }
    }

    @MainActor
    func waitForProfileLoad() async {
        guard !didFinishLoadingProfiles else { return }
        await withCheckedContinuation { continuation in
            loadCompletionContinuations.append(continuation)
        }
    }

    var isProfileLoadFinished: Bool {
        didFinishLoadingProfiles
    }

    public func flushProfileWrites() {
        let state = profilePersistenceState
        let url = profilesURL
        profilesQueue.sync {
            guard state.needsWrite else { return }
            guard !state.loadFailed else {
                dlog("Refusing to flush unreadable calibration profiles", level: .error, category: .calibration)
                return
            }
            let profiles = state.profiles
            do {
                let data = try JSONEncoder().encode(profiles)
                try data.write(to: url, options: .atomic)
                state.needsWrite = false
                dlog("💾 Flushed \(profiles.count) calibration profiles", category: .calibration)
            } catch {
                dlog("❌ Failed to flush profiles: \(error)", level: .error, category: .calibration)
            }
        }
    }

    // MARK: - Equal Loudness Helpers

    /// Play reference tone for comparison
    /// - Parameter duration: If nil, plays in loop. If specified, plays for that duration.
    public func playReferenceTone(duration: TimeInterval? = nil) {
        let amplitude = dbToLinear(referenceLevel)

        if let duration {
            // Play for specific duration
            if useFilteredNoise {
                playFilteredPinkNoise(
                    frequency: referenceFrequency,
                    duration: duration,
                    amplitude: amplitude,
                    isReference: true
                )
            } else {
                playTestTone(frequency: referenceFrequency, duration: duration, amplitude: amplitude, isReference: true)
            }
            isPlayingReference = true
        } else {
            // Play in loop
            if useFilteredNoise {
                playFilteredPinkNoiseLoop(frequency: referenceFrequency, amplitude: amplitude)
            } else {
                playReferenceToneLoop(amplitude: amplitude)
            }
            isPlayingReference = true
        }

        // Mark reference as set when user plays the tone
        isReferenceSet = true

        dlog(
            "🔊 Playing reference: \(useFilteredNoise ? "filtered pink noise" : "sine tone") at \(Int(referenceFrequency)) Hz at \(referenceLevel) dB",
            category: .calibration
        )
    }

    /// Play filtered pink noise in continuous loop
    public func playFilteredPinkNoiseLoop(frequency: Double, amplitude: Float) {
        ensureAudioEngineSetup()
        guard let player = playerNode else { return }

        let duration: TimeInterval = 2.0

        // Generate pink noise buffer
        guard let pinkBuffer = generatePinkNoiseBuffer(duration: duration) else { return }

        // Apply band-pass filter around target frequency
        guard let filtered = applyBandPassFilterToBuffer(
            buffer: pinkBuffer,
            centerFrequency: frequency,
            bandwidth: 1.0 / 3.0
        ) else { return }

        currentTestFrequency = frequency
        testToneBuffer = filtered
        playbackGeneration &+= 1
        comparisonTestIsPlaying = false
        player.stop()
        player.volume = Self.normalizedAmplitude(amplitude)

        // Schedule buffer with looping
        player.scheduleBuffer(filtered, at: nil, options: .loops, completionHandler: nil)

        player.play()
        isTestTonePlaying = true
        isPlayingLoop = true

        dlog("🔊 Playing filtered pink noise loop: \(Int(frequency)) Hz", category: .calibration)
    }

    /// Play reference tone in a loop
    private func playReferenceToneLoop(amplitude: Float) {
        ensureAudioEngineSetup()
        guard let player = playerNode else { return }

        let sampleRate: Double = 48000
        let duration: TimeInterval = 2.0
        let frameCount = AVAudioFrameCount(sampleRate * duration)

        guard let format = AVAudioFormat(
            standardFormatWithSampleRate: sampleRate,
            channels: 2
        ) else { return }

        guard let buffer = AVAudioPCMBuffer(
            pcmFormat: format,
            frameCapacity: frameCount
        ) else { return }

        buffer.frameLength = frameCount

        // Generate sine wave
        let angularFrequency = 2.0 * .pi * referenceFrequency / sampleRate

        for frame in 0..<Int(frameCount) {
            let sample = Float(sin(angularFrequency * Double(frame)))

            // Stereo
            buffer.floatChannelData?[0][frame] = sample
            buffer.floatChannelData?[1][frame] = sample
        }

        // Apply fade in/out to avoid clicks
        applyFadeInOut(buffer: buffer, fadeDuration: 0.05)

        playbackGeneration &+= 1
        comparisonTestIsPlaying = false
        player.stop()
        player.volume = Self.normalizedAmplitude(amplitude)

        // Schedule buffer with looping
        player.scheduleBuffer(buffer, at: nil, options: .loops, completionHandler: nil)

        player.play()
        isTestTonePlaying = true
        isPlayingLoop = true
        currentTestFrequency = referenceFrequency
    }

    /// Play test tone at specific level
    public func playTestToneAtLevel(frequency: Double, level: Float, duration: TimeInterval = 2.0) {
        let amplitude = dbToLinear(level)
        playTestTone(frequency: frequency, duration: duration, amplitude: amplitude)
        isPlayingReference = false
    }

    /// Start comparison mode (alternating reference and test)
    public func startComparisonMode(testFrequency: Double, testLevel: Float) {
        stopComparisonMode()
        dlog(
            "🔄 Starting comparison mode: reference=\(referenceFrequency)Hz, test=\(testFrequency)Hz",
            category: .calibration
        )
        currentTestLevel = testLevel
        comparisonMode = true
        playComparisonSequence(testFrequency: testFrequency)
    }

    /// Stop comparison mode
    public func stopComparisonMode() {
        dlog("🔇 stopComparisonMode() called - comparisonMode: \(comparisonMode)", category: .calibration)
        comparisonMode = false
        comparisonSessionID &+= 1
        playbackGeneration &+= 1
        comparisonTestIsPlaying = false
        comparisonWorkItem?.cancel()
        comparisonWorkItem = nil

        // Force stop and clear all scheduled buffers
        if let player = playerNode {
            player.stop()
            player.reset() // Clear all scheduled buffers
        }

        isTestTonePlaying = false
        isPlayingReference = false
        isPlayingLoop = false
        dlog("🔇 Comparison mode stopped - all audio cleared", category: .calibration)

        // ⚡ OPTIMIZATION: Stop audio engine after delay if nothing is playing
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            self?.stopAudioEngineIfNeeded()
        }
    }

    /// Play alternating reference and test tones
    private func playComparisonSequence(testFrequency: Double) {
        guard comparisonMode else { return }
        let sessionID = comparisonSessionID

        dlog("🔄 Playing comparison sequence: reference → test (level: \(currentTestLevel) dB)", category: .calibration)

        // Play reference for 2s
        playComparisonSignal(frequency: referenceFrequency, level: referenceLevel, isReference: true)

        // Create work item for next signal
        let workItem = DispatchWorkItem { [weak self] in
            guard let self, self.comparisonMode, self.comparisonSessionID == sessionID else { return }

            dlog("🔄 Playing test signal...", category: .calibration)
            // Play test for 2s using currentTestLevel
            self.playComparisonSignal(frequency: testFrequency, level: self.currentTestLevel, isReference: false)

            // ⚡ FIX: Check comparisonMode before scheduling next iteration to prevent infinite loop
            if self.comparisonMode {
                self.comparisonWorkItem = DispatchWorkItem { [weak self] in
                    guard let self, self.comparisonMode, self.comparisonSessionID == sessionID else {
                        dlog("🔇 Comparison sequence cancelled - mode disabled", category: .calibration)
                        return
                    }
                    self.playComparisonSequence(testFrequency: testFrequency)
                }
                if let workItem = self.comparisonWorkItem {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2.2, execute: workItem)
                }
            } else {
                dlog("🔇 Comparison sequence ended - mode disabled", category: .calibration)
            }
        }

        comparisonWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.2, execute: workItem)
    }

    /// Update test level in real-time during comparison
    public func updateComparisonTestLevel(_ newLevel: Float) {
        guard comparisonMode else { return }

        currentTestLevel = newLevel
        if comparisonTestIsPlaying {
            playerNode?.volume = Self.normalizedAmplitude(dbToLinear(newLevel))
        }
    }

    func playComparisonSignal(frequency: Double, level: Float, isReference: Bool) {
        comparisonTestIsPlaying = false
        let amplitude = Self.normalizedAmplitude(dbToLinear(level))
        if useFilteredNoise {
            playFilteredPinkNoise(
                frequency: frequency,
                amplitude: amplitude,
                isReference: isReference,
                volumeControlled: true
            )
        } else {
            playTestTone(frequency: frequency, amplitude: amplitude, isReference: isReference, volumeControlled: true)
        }
        isPlayingReference = isReference && isTestTonePlaying
        comparisonTestIsPlaying = !isReference && isTestTonePlaying
    }

    /// Convert dB to linear amplitude
    private func dbToLinear(_ db: Float) -> Float {
        pow(10.0, db / 20.0) * 0.3 // Scale to safe range
    }

    /// Get 10-band frequencies (subset of 31-band)
    public func get10BandFrequencies() -> [Double] {
        [31.5, 63, 125, 250, 500, 1000, 2000, 4000, 8000, 16000]
    }

    /// Get frequency indices for 10-band mode
    public func get10BandIndices() -> [Int] {
        let freq10 = get10BandFrequencies()
        return freq10.compactMap { standardFrequencies.firstIndex(of: $0) }
    }

    func calibrationBandIndices(mode: EQBandMode) -> [Int] {
        let indices = mode == .tenBand ? get10BandIndices() : Array(standardFrequencies.indices)
        return indices.filter { standardFrequencies[$0] != 1000 }
    }

    func equalLoudnessProfile(
        name: String, bands: [Float], notes: String, sourceBandMode: EQBandMode? = nil,
        replacing original: CalibrationProfile? = nil
    ) -> CalibrationProfile? {
        if let original, !original.isValid { return nil }
        var profile = original ?? CalibrationProfile(name: name, type: .equalLoudness)
        guard profile.type == .equalLoudness else { return nil }
        profile.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        profile.bands = bands
        profile.notes = notes
        profile.sourceBandMode = sourceBandMode
        guard profile.isValid, let referenceIndex = standardFrequencies.firstIndex(of: 1000) else { return nil }
        profile.bands[referenceIndex] = original?.bands[referenceIndex] ?? 0
        return profile
    }

    // MARK: - Frequency Helpers

    /// Get frequency label for display
    public func frequencyLabel(_ frequency: Double) -> String {
        if frequency >= 1000 {
            String(format: "%.1fk", frequency / 1000)
        } else {
            String(format: "%.0f", frequency)
        }
    }

    /// Get frequency index in standard 31-band array
    public func frequencyIndex(_ frequency: Double) -> Int? {
        standardFrequencies.firstIndex(of: frequency)
    }

    // MARK: - Calibration Mode Management

    /// Start calibration with specified mode
    public func startCalibration(mode: CalibrationMode) {
        guard !isCalibrating else { return }
        isCalibrating = true

        if mode == .clean {
            // Save current EQ state and disable EQ
            savedEQEnabled = eqEngine.coreAudioEngine.isEnabled
            eqEngine.coreAudioEngine.setEnabled(false)

            dlog("🎚️ Calibration started in CLEAN mode (EQ disabled)", category: .calibration)
        } else {
            dlog("🎚️ Calibration started in COMBINED mode (EQ active)", category: .calibration)
        }
    }

    /// End calibration and restore EQ state
    public func endCalibration(mode: CalibrationMode) {
        guard isCalibrating else { return }
        isCalibrating = false

        if mode == .clean {
            // Restore EQ state
            eqEngine.coreAudioEngine.setEnabled(savedEQEnabled)

            dlog(
                "🎚️ Calibration ended - EQ state restored (\(savedEQEnabled ? "enabled" : "disabled"))",
                category: .calibration
            )
        } else {
            dlog("🎚️ Calibration ended", category: .calibration)
        }
    }
}
