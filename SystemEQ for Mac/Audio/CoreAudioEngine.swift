//
//  CoreAudioEngine.swift
//  SystemEQ for Mac
//
//  Core Audio (AudioUnit/AUHAL) based audio processing
//  Direct buffer access for lower latency and better control
//  Updated: CoreAudioEngine + AVAudioUnitEQ hybrid approach
//

import Accelerate
import AudioToolbox
import AVFoundation
import Combine
import CoreAudio
import Foundation

enum AudioSampleRateNegotiation {
    struct Rates {
        let input: Double
        let output: Double

        var isValid: Bool {
            input.isFinite && output.isFinite && input > 0 && output > 0
        }

        func matches(_ rate: Double) -> Bool {
            isValid && rate.isFinite && rate > 0 && abs(input - rate) < 1 && abs(output - rate) < 1
        }

        func recoveryRate(current: Double, changed: Double?) -> Double? {
            guard isValid, !matches(current) else { return nil }
            if let changed, changed.isFinite, changed > 0, abs(changed - current) >= 1 { return changed }
            return abs(input - current) >= 1 ? input : output
        }
    }

    enum Failure: Error, Equatable {
        case invalidMetadata
        case setterRejected
        case didNotSettle
        case deviceUnavailable
    }

    struct RestoreResult {
        let pending: [String: Double]
        let failures: [String: Failure]
        let retryableMetadataFailures: Set<String>
    }

    static func originalRate(
        uid: String?,
        saved: [String: Double],
        read: () -> Double?
    ) -> (uid: String, rate: Double)? {
        guard let uid, !uid.isEmpty, let rate = saved[uid] ?? read(), rate.isFinite, rate > 0 else { return nil }
        return (uid, rate)
    }

    static func waitForRate(
        _ rate: Double,
        maximumReads: Int = 50,
        read: () -> Rates?,
        pause: () -> Void
    ) -> Result<Double, Failure> {
        var stableReads = 0
        for index in 0..<max(0, maximumReads) {
            guard let rates = read(), rates.isValid else { return .failure(.invalidMetadata) }
            stableReads = rates.matches(rate) ? stableReads + 1 : 0
            if stableReads == 3 { return .success(rate) }
            if index + 1 < maximumReads { pause() }
        }
        return .failure(.didNotSettle)
    }

    static func resolve(
        preferredRate: Double? = nil,
        maximumReads: Int = 50,
        read: () -> Rates?,
        setInput: (Double) -> Bool,
        setOutput: (Double) -> Bool,
        pause: () -> Void
    ) -> Result<Double, Failure> {
        guard let initial = read(), initial.isValid else { return .failure(.invalidMetadata) }
        let candidates = [preferredRate, initial.output, initial.input, 48000, 44100].compactMap(\.self)
        var tried: Set<Double> = []
        var failure = Failure.setterRejected
        for rate in candidates where rate.isFinite && rate > 0 && tried.insert(rate).inserted {
            guard let current = read(), current.isValid else { return .failure(.invalidMetadata) }
            let outputAccepted = abs(current.output - rate) < 1 || setOutput(rate)
            let inputAccepted = abs(current.input - rate) < 1 || setInput(rate)
            guard outputAccepted, inputAccepted else { continue }
            switch waitForRate(rate, maximumReads: maximumReads, read: read, pause: pause) {
            case let .success(confirmed):
                return .success(confirmed)
            case .failure(.invalidMetadata):
                return .failure(.invalidMetadata)
            case let .failure(reason):
                failure = reason
            }
        }
        return .failure(failure)
    }

    static func restore(
        saved: [String: Double],
        resolveDevice: (String) throws -> AudioDeviceID?,
        read: (AudioDeviceID) -> Double?,
        set: (AudioDeviceID, Double) -> Bool,
        pause: () -> Void
    ) -> (pending: [String: Double], failures: [String: Failure]) {
        let result = restoreDetailed(
            saved: saved,
            resolveDevice: resolveDevice,
            read: read,
            set: set,
            pause: pause
        )
        return (result.pending, result.failures)
    }

    static func restoreDetailed(
        saved: [String: Double],
        resolveDevice: (String) throws -> AudioDeviceID?,
        read: (AudioDeviceID) -> Double?,
        set: (AudioDeviceID, Double) -> Bool,
        pause: () -> Void
    ) -> RestoreResult {
        var pending = saved
        var failures: [String: Failure] = [:]
        var retryableMetadataFailures: Set<String> = []
        for uid in saved.keys.sorted() {
            guard let rate = saved[uid], rate.isFinite, rate > 0 else {
                failures[uid] = .invalidMetadata
                continue
            }
            let device: AudioDeviceID
            do {
                guard let resolved = try resolveDevice(uid) else {
                    failures[uid] = .deviceUnavailable
                    continue
                }
                device = resolved
            } catch {
                failures[uid] = .invalidMetadata
                retryableMetadataFailures.insert(uid)
                continue
            }
            guard let observed = read(device), observed.isFinite, observed > 0 else {
                failures[uid] = .invalidMetadata
                retryableMetadataFailures.insert(uid)
                continue
            }
            guard abs(observed - rate) < 1 || set(device, rate) else {
                failures[uid] = .setterRejected
                continue
            }
            switch waitForRate(rate, read: {
                read(device).map { Rates(input: $0, output: $0) }
            }, pause: pause) {
            case .success:
                pending.removeValue(forKey: uid)
            case let .failure(reason):
                failures[uid] = reason
                if reason == .invalidMetadata {
                    retryableMetadataFailures.insert(uid)
                }
            }
        }
        return RestoreResult(
            pending: pending,
            failures: failures,
            retryableMetadataFailures: retryableMetadataFailures
        )
    }
}

nonisolated enum SampleRateRestorationOutcome: Equatable {
    case succeeded
    case retryableMetadataFailure
    case failed

    static func evaluate(
        failures: [String: AudioSampleRateNegotiation.Failure],
        retryableMetadataFailures: Set<String>,
        requiredDeviceUID: String?
    ) -> Self {
        let succeeded = failures.allSatisfy { uid, reason in
            reason == .deviceUnavailable && uid != requiredDeviceUID
        }
        if succeeded {
            return .succeeded
        }
        let canRetry = !retryableMetadataFailures.isEmpty && failures.allSatisfy { uid, reason in
            (reason == .deviceUnavailable && uid != requiredDeviceUID) ||
                (reason == .invalidMetadata && retryableMetadataFailures.contains(uid))
        }
        return canRetry ? .retryableMetadataFailure : .failed
    }
}

enum AudioBufferSizeNegotiation {
    struct Configuration: Equatable {
        let inputFrames: UInt32
        let outputFrames: UInt32
        let inputRequestConfirmed: Bool
        let outputRequestConfirmed: Bool
    }

    static func resolve(
        inputDevice: AudioDeviceID,
        outputDevice: AudioDeviceID,
        read: (AudioDeviceID) -> UInt32?,
        set: (AudioDeviceID, UInt32) -> Bool
    ) -> Configuration? {
        var inputRequest: UInt32 = 256
        var outputRequest: UInt32 = 256
        var inputAccepted = set(inputDevice, inputRequest)
        var outputAccepted = set(outputDevice, outputRequest)
        let preferredInputFrames = read(inputDevice)
        let preferredOutputFrames = read(outputDevice)

        if !inputAccepted || preferredInputFrames != inputRequest {
            inputRequest = 512
            inputAccepted = set(inputDevice, inputRequest)
        }
        if !outputAccepted || preferredOutputFrames != outputRequest {
            outputRequest = 512
            outputAccepted = set(outputDevice, outputRequest)
        }

        guard let inputFrames = read(inputDevice), inputFrames > 0,
              let outputFrames = read(outputDevice), outputFrames > 0 else { return nil }
        return Configuration(
            inputFrames: inputFrames,
            outputFrames: outputFrames,
            inputRequestConfirmed: inputAccepted && inputFrames == inputRequest,
            outputRequestConfirmed: outputAccepted && outputFrames == outputRequest
        )
    }
}

enum AudioClientFormatValidation {
    static func isValidHardwareFormat(_ format: AudioStreamBasicDescription, size: UInt32) -> Bool {
        size == MemoryLayout<AudioStreamBasicDescription>.size &&
            format.mChannelsPerFrame > 0 && format.mSampleRate.isFinite && format.mSampleRate > 0
    }

    static func matches(_ observed: AudioStreamBasicDescription, expected: AudioStreamBasicDescription) -> Bool {
        observed.mSampleRate.isFinite && abs(observed.mSampleRate - expected.mSampleRate) < 1 &&
            observed.mFormatID == expected.mFormatID && observed.mFormatFlags == expected.mFormatFlags &&
            observed.mBytesPerPacket == expected.mBytesPerPacket && observed.mFramesPerPacket == expected
            .mFramesPerPacket &&
            observed.mBytesPerFrame == expected.mBytesPerFrame && observed.mChannelsPerFrame == expected
            .mChannelsPerFrame &&
            observed.mBitsPerChannel == expected.mBitsPerChannel
    }
}

/// Core Audio based audio processing engine
/// Uses AudioUnit (AUHAL) for direct hardware access
public final class CoreAudioEngine: ObservableObject {
    // MARK: - Published Properties

    @Published public var isRunning: Bool = false
    @Published private(set) var eqResponseRevision: UInt64 = 0
    @Published public var isEnabled: Bool = true {
        didSet {
            seq_atomic_int32_store_release(isEnabledAtomic, isEnabled ? 1 : 0)
            updateActiveCeiling()
            if isEnabled != oldValue { eqResponseRevision &+= 1 }
        }
    }

    /// Peak meter (extracted for modularity)
    let peakMeter = PeakMeter()

    /// Convenience accessors for SwiftUI bindings (delegates to peakMeter)
    public var inputPeakLevel: Float {
        get { peakMeter.inputPeakLevel }
        set { peakMeter.inputPeakLevel = newValue }
    }

    public var outputPeakLevel: Float {
        get { peakMeter.outputPeakLevel }
        set { peakMeter.outputPeakLevel = newValue }
    }

    // MARK: - Private Properties

    // Two-device I/O
    fileprivate var inputUnit: AudioUnit?
    fileprivate var outputUnit: AudioUnit?
    private var isSetupComplete = false
    private var inputDeviceID: AudioDeviceID = 0
    private var outputDeviceID: AudioDeviceID = 0

    private var originalDeviceSampleRates: [String: Double] = [:]
    private let originalDeviceSampleRatesKey = "originalDeviceSampleRates"
    private let isEnabledAtomic: UnsafeMutablePointer<SEQAtomicInt32> = {
        let pointer = UnsafeMutablePointer<SEQAtomicInt32>.allocate(capacity: 1)
        seq_atomic_int32_init(pointer, 1)
        return pointer
    }()

    private var appliedCeilingBoost: Float = 0
    let activeCeilingAtomic: UnsafeMutablePointer<SEQAtomicInt32> = {
        let pointer = UnsafeMutablePointer<SEQAtomicInt32>.allocate(capacity: 1)
        seq_atomic_int32_init(pointer, Int32(bitPattern: (1.0 as Float).bitPattern))
        return pointer
    }()

    public var activeCeiling: Float {
        Float(bitPattern: UInt32(bitPattern: seq_atomic_int32_load(activeCeilingAtomic)))
    }

    func updateActiveCeiling(outputBoost: Float? = nil) {
        if let outputBoost {
            appliedCeilingBoost = Self.sanitizedOutputBoost(outputBoost)
        }
        let ceil: Float = isEnabled && appliedCeilingBoost > 0 ? 0.891_250_9 : 1.0
        seq_atomic_int32_store_release(activeCeilingAtomic, Int32(bitPattern: ceil.bitPattern))
    }

    /// Public read-only accessors for device IDs (used by AudioRouter to skip redundant restarts)
    public var currentInputDeviceID: AudioDeviceID {
        inputDeviceID
    }

    public var currentOutputDeviceID: AudioDeviceID {
        outputDeviceID
    }

    var processingSampleRate: Double {
        currentSampleRate
    }

    var activeLinearResponse: EQLinearResponse {
        let rate = Float(currentSampleRate)
        guard isEnabled else { return EQLinearResponse(sampleRate: rate, coefficients: [], preampDB: 0) }
        return EQLinearResponse(
            sampleRate: rate,
            coefficients: (vdspFilter?.linearCoefficients ?? []) + (roomFilter?.linearCoefficients ?? []),
            preampDB: (vdspFilter?.linearGainDB ?? 0) + (roomFilter?.linearGainDB ?? 0),
            criticalFrequencies: (vdspFilter?.linearCriticalFrequencies ?? []) +
                (roomFilter?.linearCriticalFrequencies ?? [])
        )
    }

    var roomLinearResponse: EQLinearResponse {
        EQLinearResponse(
            sampleRate: Float(currentSampleRate), coefficients: roomFilter?.linearCoefficients ?? [],
            preampDB: roomFilter?.linearGainDB ?? 0,
            criticalFrequencies: roomFilter?.linearCriticalFrequencies ?? []
        )
    }

    // EQ processing — lock-free filter swap via C11 atomic pointer.
    // Audio thread: acquire-load published pointer, use it for one callback.
    // UI thread: release-store new pointer; retire old filter on the next
    // main-queue tick so ARC never frees a reference the audio thread holds.
    private var _vdspFilterStrong: BiquadFilterVDSP?
    private var retiredVDSPFilters: [BiquadFilterVDSP] = []

    private let _vdspFilterAtomic: UnsafeMutablePointer<SEQAtomicPtr> = {
        let p = UnsafeMutablePointer<SEQAtomicPtr>.allocate(capacity: 1)
        seq_atomic_ptr_init(p, nil)
        return p
    }()
    private let _vdspFilterReaders: UnsafeMutablePointer<SEQAtomicInt32> = {
        let p = UnsafeMutablePointer<SEQAtomicInt32>.allocate(capacity: 1)
        seq_atomic_int32_init(p, 0)
        return p
    }()

    @inline(__always)
    fileprivate func currentVDSPFilter() -> BiquadFilterVDSP? {
        guard let p = seq_atomic_ptr_load_seq_cst(_vdspFilterAtomic) else { return nil }
        return Unmanaged<BiquadFilterVDSP>.fromOpaque(p).takeUnretainedValue()
    }

    @inline(__always)
    fileprivate func beginVDSPFilterRead() {
        _ = seq_atomic_int32_fetch_add_seq_cst(_vdspFilterReaders, 1)
    }

    @inline(__always)
    fileprivate func endVDSPFilterRead() {
        _ = seq_atomic_int32_fetch_add_seq_cst(_vdspFilterReaders, -1)
    }

    var vdspFilter: BiquadFilterVDSP? {
        get { _vdspFilterStrong }
        set { setVDSPFilter(newValue) }
    }

    private func setVDSPFilter(_ filter: BiquadFilterVDSP?) {
        let previous = _vdspFilterStrong
        _vdspFilterStrong = filter
        let newPtr: UnsafeMutableRawPointer? = filter.map {
            Unmanaged.passUnretained($0).toOpaque()
        }
        seq_atomic_ptr_store_seq_cst(_vdspFilterAtomic, newPtr)
        if let previous {
            retiredVDSPFilters.append(previous)
            scheduleRetiredObjectReclamation()
        }
        eqResponseRevision &+= 1
    }

    private var _roomFilterStrong: BiquadFilterVDSP?
    private var retiredRoomFilters: [BiquadFilterVDSP] = []

    private let _roomFilterAtomic: UnsafeMutablePointer<SEQAtomicPtr> = {
        let p = UnsafeMutablePointer<SEQAtomicPtr>.allocate(capacity: 1)
        seq_atomic_ptr_init(p, nil)
        return p
    }()
    private let _roomFilterReaders: UnsafeMutablePointer<SEQAtomicInt32> = {
        let p = UnsafeMutablePointer<SEQAtomicInt32>.allocate(capacity: 1)
        seq_atomic_int32_init(p, 0)
        return p
    }()

    @inline(__always)
    fileprivate func currentRoomFilter() -> BiquadFilterVDSP? {
        guard let p = seq_atomic_ptr_load_seq_cst(_roomFilterAtomic) else { return nil }
        return Unmanaged<BiquadFilterVDSP>.fromOpaque(p).takeUnretainedValue()
    }

    @inline(__always)
    fileprivate func beginRoomFilterRead() {
        _ = seq_atomic_int32_fetch_add_seq_cst(_roomFilterReaders, 1)
    }

    @inline(__always)
    fileprivate func endRoomFilterRead() {
        _ = seq_atomic_int32_fetch_add_seq_cst(_roomFilterReaders, -1)
    }

    var roomFilter: BiquadFilterVDSP? {
        get { _roomFilterStrong }
        set { setRoomFilter(newValue) }
    }

    private func setRoomFilter(_ filter: BiquadFilterVDSP?) {
        let previous = _roomFilterStrong
        _roomFilterStrong = filter
        let newPtr: UnsafeMutableRawPointer? = filter.map {
            Unmanaged.passUnretained($0).toOpaque()
        }
        seq_atomic_ptr_store_seq_cst(_roomFilterAtomic, newPtr)
        if let previous {
            retiredRoomFilters.append(previous)
            scheduleRetiredObjectReclamation()
        }
        eqResponseRevision &+= 1
    }

    fileprivate var currentSampleRate: Double = 48000.0
    fileprivate var channelCount: UInt32 = 2

    // EQ parameters (10-band)
    fileprivate var eqGains: [Float] = Array(repeating: 0.0, count: 10)
    private var activeEQMode: EQBandMode = .tenBand
    @Published private(set) var isDirectEQAvailable = false
    private(set) var appliedDirectPreamp: Float?
    private(set) var appliedDirectPreampLimit: Float?
    private var activeDirectEQ: DirectEQConfiguration?

    private struct DirectEQConfiguration {
        let filters: [AutoEQSourceFilter]
        let calibrationBands: [ParametricBand]
        var preamp: Float
        let outputBoost: Float
        let calibrationPreamp: Float
    }
    private let eqFrequencies: [Float] = [31.5, 63, 125, 250, 500, 1000, 2000, 4000, 8000, 16000]

    fileprivate var preampGain: Float = 0.0
    fileprivate var outputBoostGain: Float = 0.0
    private var calibrationPreampGain: Float = 0

    // Reusable buffer to avoid allocation in render callback
    fileprivate var inputBufferList: UnsafeMutablePointer<AudioBufferList>?
    fileprivate var inputABL: UnsafeMutableAudioBufferListPointer?
    fileprivate var bufferCapacity: UInt32 = 0 // bytes per buffer
    var allocatedFrameCapacity: UInt32 = 0 // frames; input/output ABL завжди алокуються з одним maxFrames
    fileprivate var outputBufferList: UnsafeMutablePointer<AudioBufferList>?
    fileprivate var outputABL: UnsafeMutableAudioBufferListPointer?
    fileprivate var outputScratchLeft: UnsafeMutablePointer<Float>?
    fileprivate var outputScratchRight: UnsafeMutablePointer<Float>?

    fileprivate var renderFramesAccum: UInt64 = 0

    /// Visualizer callback — published to the audio thread with the same
    /// lock-free pattern as the vDSP filter: acquire-load of an atomic box
    /// pointer, release-store on swap, 100 ms grace period before release.
    fileprivate final class VisualizerCallbackBox {
        let callback: (UnsafePointer<Float>, UnsafePointer<Float>, Int) -> Void
        let owner: AnyObject?
        init(_ callback: @escaping (UnsafePointer<Float>, UnsafePointer<Float>, Int) -> Void, owner: AnyObject?) {
            self.callback = callback
            self.owner = owner
        }
    }

    private var _visualizerCallbackStrong: VisualizerCallbackBox?
    private var retiredVisualizerCallbacks: [VisualizerCallbackBox] = []

    private let _visualizerCallbackAtomic: UnsafeMutablePointer<SEQAtomicPtr> = {
        let p = UnsafeMutablePointer<SEQAtomicPtr>.allocate(capacity: 1)
        seq_atomic_ptr_init(p, nil)
        return p
    }()
    private let _visualizerCallbackReaders: UnsafeMutablePointer<SEQAtomicInt32> = {
        let p = UnsafeMutablePointer<SEQAtomicInt32>.allocate(capacity: 1)
        seq_atomic_int32_init(p, 0)
        return p
    }()
    private var reclamationScheduled = false

    @inline(__always)
    fileprivate func currentVisualizerCallback() -> VisualizerCallbackBox? {
        guard let p = seq_atomic_ptr_load_seq_cst(_visualizerCallbackAtomic) else { return nil }
        return Unmanaged<VisualizerCallbackBox>.fromOpaque(p).takeUnretainedValue()
    }

    @inline(__always)
    fileprivate func beginVisualizerCallbackRead() {
        _ = seq_atomic_int32_fetch_add_seq_cst(_visualizerCallbackReaders, 1)
    }

    @inline(__always)
    fileprivate func endVisualizerCallbackRead() {
        _ = seq_atomic_int32_fetch_add_seq_cst(_visualizerCallbackReaders, -1)
    }

    public var visualizerCallback: ((UnsafePointer<Float>, UnsafePointer<Float>, Int) -> Void)? {
        get { _visualizerCallbackStrong?.callback }
        set { setVisualizerCallback(newValue) }
    }

    func setVisualizerCallback(
        _ callback: ((UnsafePointer<Float>, UnsafePointer<Float>, Int) -> Void)?,
        owner: AnyObject? = nil
    ) {
        let previous = _visualizerCallbackStrong
        let box = callback.map { VisualizerCallbackBox($0, owner: owner) }
        _visualizerCallbackStrong = box
        let newPtr: UnsafeMutableRawPointer? = box.map { Unmanaged.passUnretained($0).toOpaque() }
        seq_atomic_ptr_store_seq_cst(_visualizerCallbackAtomic, newPtr)
        if let previous {
            retiredVisualizerCallbacks.append(previous)
            scheduleRetiredObjectReclamation()
        }
    }

    func removeVisualizerCallback(owner: AnyObject) {
        guard _visualizerCallbackStrong?.owner === owner else { return }
        setVisualizerCallback(nil)
    }

    private func scheduleRetiredObjectReclamation() {
        guard !reclamationScheduled else { return }
        reclamationScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(10)) { [weak self] in
            self?.reclaimRetiredObjects()
        }
    }

    private func reclaimRetiredObjects() {
        if seq_atomic_int32_load_seq_cst(_vdspFilterReaders) == 0 {
            retiredVDSPFilters.removeAll()
        }
        if seq_atomic_int32_load_seq_cst(_roomFilterReaders) == 0 {
            retiredRoomFilters.removeAll()
        }
        if seq_atomic_int32_load_seq_cst(_visualizerCallbackReaders) == 0 {
            retiredVisualizerCallbacks.removeAll()
        }
        if retiredVDSPFilters.isEmpty, retiredRoomFilters.isEmpty, retiredVisualizerCallbacks.isEmpty {
            reclamationScheduled = false
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(10)) { [weak self] in
                self?.reclaimRetiredObjects()
            }
        }
    }

    fileprivate var visualizerCounter: Int = 0
    fileprivate var visualizerInterval: Int =
        1024 // ⚡ Update visualizer every ~21ms (48kHz) - halved frequency to reduce CPU

    // Test tone
    fileprivate let testToneEnabledAtomic: UnsafeMutablePointer<SEQAtomicInt32> = {
        let pointer = UnsafeMutablePointer<SEQAtomicInt32>.allocate(capacity: 1)
        seq_atomic_int32_init(pointer, 0)
        return pointer
    }()
    fileprivate let testToneCommandAtomic: UnsafeMutablePointer<SEQAtomicInt64> = {
        let pointer = UnsafeMutablePointer<SEQAtomicInt64>.allocate(capacity: 1)
        seq_atomic_int64_init(pointer, Int64(Float(440).bitPattern))
        return pointer
    }()
    fileprivate var blackHoleTestTonePhase: Float = 0
    fileprivate var blackHoleTestToneResetGeneration: UInt32 = 0
    private var processTapTestTonePhase: Float = 0
    private var processTapTestToneResetGeneration: UInt32 = 0
    fileprivate var didLogInputInfo: Bool = false
    fileprivate var didLogToneWrite: Bool = false
    fileprivate var diagEvery: UInt64 = 480_000 // ⚡ OPTIMIZED: Log every ~10 seconds (48x less CPU overhead)

    // Ring buffer (extracted into SPSCRingBuffer for modularity)
    let ringBuffer = SPSCRingBuffer()
    fileprivate let ringTargetFillFrames = 512
    fileprivate var inputCallbackCounter: UInt64 = 0
    fileprivate let diagnosticInputCallbacks = CoreAudioEngine.makeDiagnosticCounter()
    fileprivate let diagnosticOutputCallbacks = CoreAudioEngine.makeDiagnosticCounter()
    fileprivate let diagnosticLastInputCallback = CoreAudioEngine.makeDiagnosticCounter()
    fileprivate let diagnosticLastOutputCallback = CoreAudioEngine.makeDiagnosticCounter()
    fileprivate let diagnosticLastBlackHoleReadError = CoreAudioEngine.makeDiagnosticCounter()
    fileprivate let diagnosticLastInputSignal = CoreAudioEngine.makeDiagnosticCounter()
    fileprivate let diagnosticLastOutputSignal = CoreAudioEngine.makeDiagnosticCounter()
    private let diagnosticNativeCallbacks = CoreAudioEngine.makeDiagnosticCounter()
    private let diagnosticLastNativeCallback = CoreAudioEngine.makeDiagnosticCounter()
    private let diagnosticNativeOutputCallbacks = CoreAudioEngine.makeDiagnosticCounter()
    fileprivate let diagnosticTestToneOutputSeen = CoreAudioEngine.makeDiagnosticCounter()
    fileprivate let diagnosticTestToneDeviceBufferSeen = CoreAudioEngine.makeDiagnosticCounter()
    /// Main-thread ownership for the UI test tone; the audio callback only sees the atomics.
    private var testToneOwner: UUID?
    fileprivate let inputPromotionStatusAtomic = CoreAudioEngine.makePromotionStatus()
    fileprivate let outputPromotionStatusAtomic = CoreAudioEngine.makePromotionStatus()
    fileprivate var preparedTimebase = RealtimeThread.prepareTimebase()

    var inputPromotionStatus: Int64 {
        seq_atomic_int64_load_acquire(inputPromotionStatusAtomic)
    }

    var outputPromotionStatus: Int64 {
        seq_atomic_int64_load_acquire(outputPromotionStatusAtomic)
    }
    private var callbackWindow: AudioCallbackWindow?
    fileprivate var lastOutSampleTimes: [Double] = []
    fileprivate var lastInSampleTimes: [Double] = []

    struct NativeRTSnapshot: Equatable {
        let epoch: UInt32
        let sampleRate: Double
        let nominalBufferFrames: UInt32
        let isValid: Bool
        let executedCallbacks: UInt64
        let earlyReturnCallbacks: UInt64
        let totalCallbackFrames: UInt64
        let executionNanosSum: UInt64
        let maxExecutionNanosSinceEpoch: UInt64
        let budgetOverrunCount: UInt64
        let cadenceGapCount: UInt64
        let maxCadenceNanosSinceEpoch: UInt64
        let bucketUnder250us: UInt64
        let bucket250To500us: UInt64
        let bucket500To1000us: UInt64
        let bucket1000To2000us: UInt64
        let bucketOver2000us: UInt64
        let minObservedFrames: UInt32
        let maxObservedFrames: UInt32
        let lastObservedMachTicks: UInt64

        init(
            epoch: UInt32,
            sampleRate: Double,
            nominalBufferFrames: UInt32,
            isValid: Bool = true,
            executedCallbacks: UInt64,
            earlyReturnCallbacks: UInt64,
            totalCallbackFrames: UInt64,
            executionNanosSum: UInt64,
            maxExecutionNanosSinceEpoch: UInt64,
            budgetOverrunCount: UInt64,
            cadenceGapCount: UInt64,
            maxCadenceNanosSinceEpoch: UInt64,
            bucketUnder250us: UInt64,
            bucket250To500us: UInt64,
            bucket500To1000us: UInt64,
            bucket1000To2000us: UInt64,
            bucketOver2000us: UInt64,
            minObservedFrames: UInt32,
            maxObservedFrames: UInt32,
            lastObservedMachTicks: UInt64
        ) {
            self.epoch = epoch
            self.sampleRate = sampleRate
            self.nominalBufferFrames = nominalBufferFrames
            self.isValid = isValid
            self.executedCallbacks = executedCallbacks
            self.earlyReturnCallbacks = earlyReturnCallbacks
            self.totalCallbackFrames = totalCallbackFrames
            self.executionNanosSum = executionNanosSum
            self.maxExecutionNanosSinceEpoch = maxExecutionNanosSinceEpoch
            self.budgetOverrunCount = budgetOverrunCount
            self.cadenceGapCount = cadenceGapCount
            self.maxCadenceNanosSinceEpoch = maxCadenceNanosSinceEpoch
            self.bucketUnder250us = bucketUnder250us
            self.bucket250To500us = bucket250To500us
            self.bucket500To1000us = bucket500To1000us
            self.bucket1000To2000us = bucket1000To2000us
            self.bucketOver2000us = bucketOver2000us
            self.minObservedFrames = minObservedFrames
            self.maxObservedFrames = maxObservedFrames
            self.lastObservedMachTicks = lastObservedMachTicks
        }

        var averageExecutionNanos: UInt64 {
            let total = executedCallbacks &+ earlyReturnCallbacks
            return total > 0 ? executionNanosSum / total : 0
        }

        func delta(from start: NativeRTSnapshot) -> (
            executed: UInt64,
            earlyReturns: UInt64,
            frames: UInt64,
            overruns: UInt64,
            cadenceGaps: UInt64,
            avgNanos: UInt64,
            cumulativeMaxExecutionNanos: UInt64,
            cumulativeMaxCadenceNanos: UInt64
        )? {
            guard isValid,
                  start.isValid,
                  epoch == start.epoch,
                  epoch > 0,
                  sampleRate == start.sampleRate,
                  sampleRate.isFinite,
                  sampleRate > 0,
                  nominalBufferFrames == start.nominalBufferFrames,
                  nominalBufferFrames > 0,
                  executedCallbacks >= start.executedCallbacks,
                  earlyReturnCallbacks >= start.earlyReturnCallbacks,
                  totalCallbackFrames >= start.totalCallbackFrames,
                  executionNanosSum >= start.executionNanosSum,
                  budgetOverrunCount >= start.budgetOverrunCount,
                  cadenceGapCount >= start.cadenceGapCount,
                  bucketUnder250us >= start.bucketUnder250us,
                  bucket250To500us >= start.bucket250To500us,
                  bucket500To1000us >= start.bucket500To1000us,
                  bucket1000To2000us >= start.bucket1000To2000us,
                  bucketOver2000us >= start.bucketOver2000us else {
                return nil
            }
            let dExecuted = executedCallbacks - start.executedCallbacks
            let dEarly = earlyReturnCallbacks - start.earlyReturnCallbacks
            let dTotalCallbacks = dExecuted + dEarly
            guard dTotalCallbacks > 0 else { return nil }

            let dFrames = totalCallbackFrames - start.totalCallbackFrames
            let dSumNanos = executionNanosSum - start.executionNanosSum
            let dOverruns = budgetOverrunCount - start.budgetOverrunCount
            let dGaps = cadenceGapCount - start.cadenceGapCount

            let dBucket1 = bucketUnder250us - start.bucketUnder250us
            let dBucket2 = bucket250To500us - start.bucket250To500us
            let dBucket3 = bucket500To1000us - start.bucket500To1000us
            let dBucket4 = bucket1000To2000us - start.bucket1000To2000us
            let dBucket5 = bucketOver2000us - start.bucketOver2000us
            let dBucketSum = dBucket1 + dBucket2 + dBucket3 + dBucket4 + dBucket5
            guard dBucketSum == dTotalCallbacks else { return nil }

            let avg = dSumNanos / dTotalCallbacks
            return (
                executed: dExecuted,
                earlyReturns: dEarly,
                frames: dFrames,
                overruns: dOverruns,
                cadenceGaps: dGaps,
                avgNanos: avg,
                cumulativeMaxExecutionNanos: maxExecutionNanosSinceEpoch,
                cumulativeMaxCadenceNanos: maxCadenceNanosSinceEpoch
            )
        }
    }

    final class NativeRTMetricsStorage {
        let rtMetricsEnabledAtomic: UnsafeMutablePointer<SEQAtomicInt32>
        let writerActiveAtomic: UnsafeMutablePointer<SEQAtomicInt32>
        let sequenceAtomic: UnsafeMutablePointer<SEQAtomicInt32>
        let epochAtomic: UnsafeMutablePointer<SEQAtomicInt32>
        let isEpochValidAtomic: UnsafeMutablePointer<SEQAtomicInt32>
        let sampleRateBitsAtomic: UnsafeMutablePointer<SEQAtomicInt64>
        let nominalFramesAtomic: UnsafeMutablePointer<SEQAtomicInt32>
        let executedCallbacksAtomic: UnsafeMutablePointer<SEQAtomicInt64>
        let earlyReturnCallbacksAtomic: UnsafeMutablePointer<SEQAtomicInt64>
        let totalCallbackFramesAtomic: UnsafeMutablePointer<SEQAtomicInt64>
        let executionNanosSumAtomic: UnsafeMutablePointer<SEQAtomicInt64>
        let maxExecutionNanosAtomic: UnsafeMutablePointer<SEQAtomicInt64>
        let budgetOverrunCountAtomic: UnsafeMutablePointer<SEQAtomicInt64>
        let cadenceGapCountAtomic: UnsafeMutablePointer<SEQAtomicInt64>
        let maxCadenceNanosAtomic: UnsafeMutablePointer<SEQAtomicInt64>
        let bucketUnder250usAtomic: UnsafeMutablePointer<SEQAtomicInt64>
        let bucket250To500usAtomic: UnsafeMutablePointer<SEQAtomicInt64>
        let bucket500To1000usAtomic: UnsafeMutablePointer<SEQAtomicInt64>
        let bucket1000To2000usAtomic: UnsafeMutablePointer<SEQAtomicInt64>
        let bucketOver2000usAtomic: UnsafeMutablePointer<SEQAtomicInt64>
        let minObservedFramesAtomic: UnsafeMutablePointer<SEQAtomicInt32>
        let maxObservedFramesAtomic: UnsafeMutablePointer<SEQAtomicInt32>
        let lastCallbackEntryTicksAtomic: UnsafeMutablePointer<SEQAtomicInt64>

        init() {
            rtMetricsEnabledAtomic = .allocate(capacity: 1)
            writerActiveAtomic = .allocate(capacity: 1)
            sequenceAtomic = .allocate(capacity: 1)
            epochAtomic = .allocate(capacity: 1)
            isEpochValidAtomic = .allocate(capacity: 1)
            sampleRateBitsAtomic = .allocate(capacity: 1)
            nominalFramesAtomic = .allocate(capacity: 1)
            executedCallbacksAtomic = .allocate(capacity: 1)
            earlyReturnCallbacksAtomic = .allocate(capacity: 1)
            totalCallbackFramesAtomic = .allocate(capacity: 1)
            executionNanosSumAtomic = .allocate(capacity: 1)
            maxExecutionNanosAtomic = .allocate(capacity: 1)
            budgetOverrunCountAtomic = .allocate(capacity: 1)
            cadenceGapCountAtomic = .allocate(capacity: 1)
            maxCadenceNanosAtomic = .allocate(capacity: 1)
            bucketUnder250usAtomic = .allocate(capacity: 1)
            bucket250To500usAtomic = .allocate(capacity: 1)
            bucket500To1000usAtomic = .allocate(capacity: 1)
            bucket1000To2000usAtomic = .allocate(capacity: 1)
            bucketOver2000usAtomic = .allocate(capacity: 1)
            minObservedFramesAtomic = .allocate(capacity: 1)
            maxObservedFramesAtomic = .allocate(capacity: 1)
            lastCallbackEntryTicksAtomic = .allocate(capacity: 1)

            seq_atomic_int32_init(rtMetricsEnabledAtomic, 0)
            seq_atomic_int32_init(writerActiveAtomic, 0)
            seq_atomic_int32_init(sequenceAtomic, 0)
            seq_atomic_int32_init(epochAtomic, 0)
            seq_atomic_int32_init(isEpochValidAtomic, 0)
            seq_atomic_int64_init(sampleRateBitsAtomic, 0)
            seq_atomic_int32_init(nominalFramesAtomic, 0)
            seq_atomic_int64_init(executedCallbacksAtomic, 0)
            seq_atomic_int64_init(earlyReturnCallbacksAtomic, 0)
            seq_atomic_int64_init(totalCallbackFramesAtomic, 0)
            seq_atomic_int64_init(executionNanosSumAtomic, 0)
            seq_atomic_int64_init(maxExecutionNanosAtomic, 0)
            seq_atomic_int64_init(budgetOverrunCountAtomic, 0)
            seq_atomic_int64_init(cadenceGapCountAtomic, 0)
            seq_atomic_int64_init(maxCadenceNanosAtomic, 0)
            seq_atomic_int64_init(bucketUnder250usAtomic, 0)
            seq_atomic_int64_init(bucket250To500usAtomic, 0)
            seq_atomic_int64_init(bucket500To1000usAtomic, 0)
            seq_atomic_int64_init(bucket1000To2000usAtomic, 0)
            seq_atomic_int64_init(bucketOver2000usAtomic, 0)
            seq_atomic_int32_init(minObservedFramesAtomic, Int32.max)
            seq_atomic_int32_init(maxObservedFramesAtomic, 0)
            seq_atomic_int64_init(lastCallbackEntryTicksAtomic, 0)
        }

        deinit {
            rtMetricsEnabledAtomic.deallocate()
            writerActiveAtomic.deallocate()
            sequenceAtomic.deallocate()
            epochAtomic.deallocate()
            isEpochValidAtomic.deallocate()
            sampleRateBitsAtomic.deallocate()
            nominalFramesAtomic.deallocate()
            executedCallbacksAtomic.deallocate()
            earlyReturnCallbacksAtomic.deallocate()
            totalCallbackFramesAtomic.deallocate()
            executionNanosSumAtomic.deallocate()
            maxExecutionNanosAtomic.deallocate()
            budgetOverrunCountAtomic.deallocate()
            cadenceGapCountAtomic.deallocate()
            maxCadenceNanosAtomic.deallocate()
            bucketUnder250usAtomic.deallocate()
            bucket250To500usAtomic.deallocate()
            bucket500To1000usAtomic.deallocate()
            bucket1000To2000usAtomic.deallocate()
            bucketOver2000usAtomic.deallocate()
            minObservedFramesAtomic.deallocate()
            maxObservedFramesAtomic.deallocate()
            lastCallbackEntryTicksAtomic.deallocate()
        }

        func startEpoch(sampleRate: Double, nominalFrames: UInt32) {
            guard sampleRate.isFinite, sampleRate >= 1000.0, sampleRate <= 10_000_000.0,
                  nominalFrames > 0, nominalFrames <= 16384 else {
                invalidateEpoch()
                return
            }
            let s = UInt32(bitPattern: seq_atomic_int32_load(sequenceAtomic) &+ 1)
            seq_atomic_int32_store_release(sequenceAtomic, Int32(bitPattern: s))

            let nextEpoch = UInt32(bitPattern: seq_atomic_int32_load(epochAtomic) &+ 1)
            seq_atomic_int32_store_release(epochAtomic, Int32(bitPattern: max(1, nextEpoch)))
            seq_atomic_int64_store_release(sampleRateBitsAtomic, Int64(bitPattern: sampleRate.bitPattern))
            seq_atomic_int32_store_release(nominalFramesAtomic, Int32(bitPattern: nominalFrames))
            seq_atomic_int64_store_release(lastCallbackEntryTicksAtomic, 0)
            seq_atomic_int32_store_release(isEpochValidAtomic, 1)

            seq_atomic_int32_store_release(sequenceAtomic, Int32(bitPattern: s &+ 1))
        }

        func invalidateEpoch() {
            let s = UInt32(bitPattern: seq_atomic_int32_load(sequenceAtomic) &+ 1)
            seq_atomic_int32_store_release(sequenceAtomic, Int32(bitPattern: s))
            seq_atomic_int32_store_release(isEpochValidAtomic, 0)
            seq_atomic_int32_store_release(sequenceAtomic, Int32(bitPattern: s &+ 1))
        }

        var isEpochValid: Bool {
            seq_atomic_int32_load(isEpochValidAtomic) != 0
        }

        func updateNominalFrames(_ frames: UInt32) {
            guard frames > 0, frames <= 16384 else { return }
            let s = UInt32(bitPattern: seq_atomic_int32_load(sequenceAtomic) &+ 1)
            seq_atomic_int32_store_release(sequenceAtomic, Int32(bitPattern: s))
            seq_atomic_int32_store_release(nominalFramesAtomic, Int32(bitPattern: frames))
            seq_atomic_int32_store_release(sequenceAtomic, Int32(bitPattern: s &+ 1))
        }

        func snapshot() -> NativeRTSnapshot? {
            let ep = UInt32(bitPattern: seq_atomic_int32_load(epochAtomic))
            guard ep > 0 else { return nil }

            for _ in 0..<10 {
                let s1 = UInt32(bitPattern: seq_atomic_int32_load(sequenceAtomic))
                if s1 & 1 != 0 { continue }

                let epCheck = UInt32(bitPattern: seq_atomic_int32_load(epochAtomic))
                guard epCheck == ep else { return nil }

                let valid = seq_atomic_int32_load(isEpochValidAtomic) != 0

                let srBits = UInt64(bitPattern: seq_atomic_int64_load_acquire(sampleRateBitsAtomic))
                let sr = Double(bitPattern: srBits)
                guard sr.isFinite, sr > 0 else { continue }

                let nf = UInt32(bitPattern: seq_atomic_int32_load(nominalFramesAtomic))
                guard nf > 0 else { continue }

                let exec = UInt64(bitPattern: seq_atomic_int64_load_acquire(executedCallbacksAtomic))
                let early = UInt64(bitPattern: seq_atomic_int64_load_acquire(earlyReturnCallbacksAtomic))
                let frames = UInt64(bitPattern: seq_atomic_int64_load_acquire(totalCallbackFramesAtomic))
                let sumNanos = UInt64(bitPattern: seq_atomic_int64_load_acquire(executionNanosSumAtomic))
                let maxNanos = UInt64(bitPattern: seq_atomic_int64_load_acquire(maxExecutionNanosAtomic))
                let overruns = UInt64(bitPattern: seq_atomic_int64_load_acquire(budgetOverrunCountAtomic))
                let gaps = UInt64(bitPattern: seq_atomic_int64_load_acquire(cadenceGapCountAtomic))
                let maxCadence = UInt64(bitPattern: seq_atomic_int64_load_acquire(maxCadenceNanosAtomic))
                let b1 = UInt64(bitPattern: seq_atomic_int64_load_acquire(bucketUnder250usAtomic))
                let b2 = UInt64(bitPattern: seq_atomic_int64_load_acquire(bucket250To500usAtomic))
                let b3 = UInt64(bitPattern: seq_atomic_int64_load_acquire(bucket500To1000usAtomic))
                let b4 = UInt64(bitPattern: seq_atomic_int64_load_acquire(bucket1000To2000usAtomic))
                let b5 = UInt64(bitPattern: seq_atomic_int64_load_acquire(bucketOver2000usAtomic))
                let minF = UInt32(bitPattern: seq_atomic_int32_load(minObservedFramesAtomic))
                let maxF = UInt32(bitPattern: seq_atomic_int32_load(maxObservedFramesAtomic))
                let lastTicks = UInt64(bitPattern: seq_atomic_int64_load_acquire(lastCallbackEntryTicksAtomic))

                let s2 = UInt32(bitPattern: seq_atomic_int32_load(sequenceAtomic))
                let epFinal = UInt32(bitPattern: seq_atomic_int32_load(epochAtomic))

                if s1 == s2, ep == epFinal {
                    return NativeRTSnapshot(
                        epoch: ep,
                        sampleRate: sr,
                        nominalBufferFrames: nf,
                        isValid: valid,
                        executedCallbacks: exec,
                        earlyReturnCallbacks: early,
                        totalCallbackFrames: frames,
                        executionNanosSum: sumNanos,
                        maxExecutionNanosSinceEpoch: maxNanos,
                        budgetOverrunCount: overruns,
                        cadenceGapCount: gaps,
                        maxCadenceNanosSinceEpoch: maxCadence,
                        bucketUnder250us: b1,
                        bucket250To500us: b2,
                        bucket500To1000us: b3,
                        bucket1000To2000us: b4,
                        bucketOver2000us: b5,
                        minObservedFrames: minF == Int32.max ? 0 : minF,
                        maxObservedFrames: maxF,
                        lastObservedMachTicks: lastTicks
                    )
                }
            }
            return nil
        }
    }

    let nativeRTMetricsStorage = NativeRTMetricsStorage()

    @inline(__always) var isNativeRTMetricsEnabled: Bool {
        seq_atomic_int32_load(nativeRTMetricsStorage.rtMetricsEnabledAtomic) != 0
    }
    private var nativeRTMetricsTimer: DispatchSourceTimer?

    static let machTimebase: mach_timebase_info_data_t = {
        var tb = mach_timebase_info_data_t()
        mach_timebase_info(&tb)
        return tb
    }()

    fileprivate var lastInputBufferFrames: UInt32 = 0
    #if DEBUG
        fileprivate var maxInputCallbackNanos: UInt64 = 0
        fileprivate var sumInputCallbackNanos: UInt64 = 0
        fileprivate var countInputCallbacks: UInt64 = 0
        private var diagStatsTimer: DispatchSourceTimer?
    #endif

    // Promote each audio callback thread to time-constraint scheduling on its
    // first invocation. Flags are read/written only from their own callback
    // thread, so non-atomic Bool is safe.
    fileprivate var didPromoteInputThread: Bool = false
    fileprivate var didPromoteOutputThread: Bool = false

    // MARK: - Singleton

    public static let shared = CoreAudioEngine()

    private static let promotionStatusNotAttempted = Int64(Int32.min)

    private static func makePromotionStatus() -> UnsafeMutablePointer<SEQAtomicInt64> {
        let pointer = UnsafeMutablePointer<SEQAtomicInt64>.allocate(capacity: 1)
        seq_atomic_int64_init(pointer, promotionStatusNotAttempted)
        return pointer
    }

    private static func makeDiagnosticCounter() -> UnsafeMutablePointer<SEQAtomicInt64> {
        let pointer = UnsafeMutablePointer<SEQAtomicInt64>.allocate(capacity: 1)
        seq_atomic_int64_init(pointer, 0)
        return pointer
    }

    // MARK: - Initialization

    init() {
        callbackWindow = AudioCallbackWindow(
            input: diagnosticInputCallbacks,
            output: diagnosticOutputCallbacks,
            native: diagnosticNativeCallbacks
        )
        if let saved = UserDefaults.standard.dictionary(forKey: originalDeviceSampleRatesKey) {
            originalDeviceSampleRates = saved.compactMapValues {
                ($0 as? NSNumber)?.doubleValue
            }
        }
        dlog("🎛️ CoreAudioEngine initialized", category: .engine)
    }

    private func allocateRingBuffer(capacityFrames: Int, channels: UInt32) {
        ringBuffer.allocate(capacityFrames: capacityFrames)
    }

    // MARK: - Device Sample Rate Helpers

    func getDeviceSampleRate(_ deviceID: AudioDeviceID) -> Double? {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var rate: Double = 0
        var size = UInt32(MemoryLayout<Double>.size)
        let status = AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &rate)
        if status != noErr || size != MemoryLayout<Double>.size || !rate.isFinite || rate <= 0 {
            dlog("⚠️ Failed to get device sample rate (\(deviceID)): \(status)", category: .engine)
            return nil
        }
        return rate
    }

    func deviceSampleRates() -> AudioSampleRateNegotiation.Rates? {
        guard let input = getDeviceSampleRate(inputDeviceID),
              let output = getDeviceSampleRate(outputDeviceID) else { return nil }
        return AudioSampleRateNegotiation.Rates(input: input, output: output)
    }

    private func verifyClientFormat(
        _ unit: AudioUnit,
        scope: AudioUnitScope,
        element: AudioUnitElement,
        expected: AudioStreamBasicDescription
    ) -> Bool {
        var format = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        let status = AudioUnitGetProperty(unit, kAudioUnitProperty_StreamFormat, scope, element, &format, &size)
        guard status == noErr, size == MemoryLayout<AudioStreamBasicDescription>.size,
              AudioClientFormatValidation.matches(format, expected: expected) else {
            recordSetupFailure("clientFormatReadback", status: status)
            return false
        }
        return true
    }

    private func setClientFormat(
        _ unit: AudioUnit,
        scope: AudioUnitScope,
        element: AudioUnitElement,
        format: AudioStreamBasicDescription
    ) -> Bool {
        var requested = format
        let status = AudioUnitSetProperty(
            unit, kAudioUnitProperty_StreamFormat, scope, element, &requested,
            UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        )
        guard status == noErr else {
            recordSetupFailure("clientFormatSet", status: status)
            return false
        }
        return verifyClientFormat(unit, scope: scope, element: element, expected: format)
    }

    private func getDeviceUID(_ deviceID: AudioDeviceID) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceUID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var uid: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>>.size)
        let status = withUnsafeMutablePointer(to: &uid) { pointer in
            AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, pointer)
        }
        guard status == noErr, size == MemoryLayout<Unmanaged<CFString>>.size, let uid else { return nil }
        return uid.takeRetainedValue() as String
    }

    private func findDeviceID(uid: String) throws -> AudioDeviceID? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &size
        ) == noErr, size > 0, Int(size) % MemoryLayout<AudioDeviceID>.size == 0 else {
            throw AudioSampleRateNegotiation.Failure.invalidMetadata
        }

        let expectedSize = size
        var deviceIDs = [AudioDeviceID](
            repeating: 0,
            count: Int(size) / MemoryLayout<AudioDeviceID>.size
        )
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &size,
            &deviceIDs
        ) == noErr, size == expectedSize else {
            throw AudioSampleRateNegotiation.Failure.invalidMetadata
        }
        for deviceID in deviceIDs {
            guard let observedUID = getDeviceUID(deviceID), !observedUID.isEmpty else {
                throw AudioSampleRateNegotiation.Failure.invalidMetadata
            }
            if observedUID == uid { return deviceID }
        }
        return nil
    }

    /// One-shot log of buffer frame size + allowed range at setup.
    /// Useful in bug reports to understand actual device latency.
    private func logDeviceBufferInfo(_ deviceID: AudioDeviceID, label: String) {
        var rangeAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyBufferFrameSizeRange,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var range = AudioValueRange()
        var rSize = UInt32(MemoryLayout<AudioValueRange>.size)
        let rangeStatus = AudioObjectGetPropertyData(deviceID, &rangeAddr, 0, nil, &rSize, &range)

        var sizeAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyBufferFrameSize,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var current: UInt32 = 0
        var cSize = UInt32(MemoryLayout<UInt32>.size)
        let currentStatus = AudioObjectGetPropertyData(deviceID, &sizeAddr, 0, nil, &cSize, &current)

        let rangeStr = rangeStatus == noErr
            ? "\(Int(range.mMinimum))..\(Int(range.mMaximum))"
            : "err=\(rangeStatus)"
        let currentStr = currentStatus == noErr ? "\(current)" : "err=\(currentStatus)"
        dlog(
            "\(label) (\(deviceID)) buffer frames: current=\(currentStr), range=\(rangeStr)",
            category: .engine
        )
    }

    private func deviceBufferFrameSize(_ deviceID: AudioDeviceID) -> UInt32? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyBufferFrameSize,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var frames: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &frames) == noErr,
              size == MemoryLayout<UInt32>.size, frames > 0 else { return nil }
        return frames
    }

    @discardableResult
    private func setDeviceBufferFrameSize(_ deviceID: AudioDeviceID, frames: UInt32) -> Bool {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyBufferFrameSize,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var f = frames
        let size = UInt32(MemoryLayout<UInt32>.size)
        let status = AudioObjectSetPropertyData(deviceID, &addr, 0, nil, size, &f)
        if status != noErr {
            dlog("⚠️ Failed to set buffer frame size (\(deviceID)) to \(frames): \(status)", category: .engine)
            return false
        }
        dlog("✅ Set device (\(deviceID)) buffer frame size to \(frames)", category: .engine)
        return true
    }

    private func setDeviceSampleRate(_ deviceID: AudioDeviceID, rate: Double) -> Bool {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var r = rate
        let size = UInt32(MemoryLayout<Double>.size)
        let status = AudioObjectSetPropertyData(deviceID, &addr, 0, nil, size, &r)
        if status != noErr {
            dlog("⚠️ Failed to set device sample rate (\(deviceID)) to \(rate): \(status)", category: .engine)
            return false
        }
        dlog("✅ Set device (\(deviceID)) sample rate to \(rate)", category: .engine)
        return true
    }

    /// Records a device's current nominal sample rate once, before we override it,
    /// so restoreDeviceSampleRates() can put it back when routing stops.
    private func captureOriginalSampleRate(_ deviceID: AudioDeviceID) -> Bool {
        guard let original = AudioSampleRateNegotiation.originalRate(
            uid: getDeviceUID(deviceID), saved: originalDeviceSampleRates,
            read: { self.getDeviceSampleRate(deviceID) }
        ) else { return false }
        originalDeviceSampleRates[original.uid] = original.rate
        persistOriginalDeviceSampleRates()
        return true
    }

    @discardableResult
    public func restoreDeviceSampleRates(requiredDeviceUID: String? = nil) -> Bool {
        restoreDeviceSampleRatesResult(requiredDeviceUID: requiredDeviceUID) == .succeeded
    }

    func restoreDeviceSampleRatesResult(requiredDeviceUID: String? = nil) -> SampleRateRestorationOutcome {
        guard !isRunning, inputUnit == nil, outputUnit == nil else {
            DiagnosticEventStore.shared.record("engine.restoreRate.failed", details: ["reason": "activeUnits"])
            return .failed
        }
        let result = AudioSampleRateNegotiation.restoreDetailed(
            saved: originalDeviceSampleRates,
            resolveDevice: { try self.findDeviceID(uid: $0) },
            read: { self.getDeviceSampleRate($0) },
            set: { self.setDeviceSampleRate($0, rate: $1) },
            pause: { Thread.sleep(forTimeInterval: 0.01) }
        )
        originalDeviceSampleRates = result.pending
        for reason in result.failures.values {
            DiagnosticEventStore.shared.record(
                reason == .deviceUnavailable ? "engine.restoreRate.deferred" : "engine.restoreRate.failed",
                details: ["reason": String(describing: reason)],
                coalesce: reason == .deviceUnavailable
            )
        }
        persistOriginalDeviceSampleRates()
        return SampleRateRestorationOutcome.evaluate(
            failures: result.failures,
            retryableMetadataFailures: result.retryableMetadataFailures,
            requiredDeviceUID: requiredDeviceUID
        )
    }

    func releaseDeviceResources() -> Bool {
        stop()
        return cleanup()
    }

    private func persistOriginalDeviceSampleRates() {
        if originalDeviceSampleRates.isEmpty {
            UserDefaults.standard.removeObject(forKey: originalDeviceSampleRatesKey)
        } else {
            UserDefaults.standard.set(originalDeviceSampleRates, forKey: originalDeviceSampleRatesKey)
        }
    }

    deinit {
        callbackWindow = nil
        cleanup()
        _vdspFilterAtomic.deallocate()
        _vdspFilterReaders.deallocate()
        _roomFilterAtomic.deallocate()
        _roomFilterReaders.deallocate()
        _visualizerCallbackAtomic.deallocate()
        _visualizerCallbackReaders.deallocate()
        isEnabledAtomic.deallocate()
        activeCeilingAtomic.deallocate()
        testToneEnabledAtomic.deallocate()
        testToneCommandAtomic.deallocate()
        diagnosticInputCallbacks.deallocate()
        diagnosticOutputCallbacks.deallocate()
        diagnosticLastInputCallback.deallocate()
        diagnosticLastOutputCallback.deallocate()
        diagnosticLastBlackHoleReadError.deallocate()
        diagnosticLastInputSignal.deallocate()
        diagnosticLastOutputSignal.deallocate()
        diagnosticNativeCallbacks.deallocate()
        diagnosticLastNativeCallback.deallocate()
        diagnosticNativeOutputCallbacks.deallocate()
        diagnosticTestToneOutputSeen.deallocate()
        diagnosticTestToneDeviceBufferSeen.deallocate()
        inputPromotionStatusAtomic.deallocate()
        outputPromotionStatusAtomic.deallocate()
    }

    // MARK: - Setup

    private func recordSetupFailure(_ step: String, status: OSStatus? = nil) {
        var details = ["step": step]
        if let status {
            details["status"] = "\(status)"
        }
        DiagnosticEventStore.shared.record("engine.setup.stepFailed", details: details)
    }

    public func setup(inputDevice: AudioDeviceID, outputDevice: AudioDeviceID, preferredSampleRate: Double? = nil) {
        DiagnosticEventStore.shared.record("engine.setup.request")
        dlog("🔧 Setting up Core Audio Engine...", category: .engine)
        dlog("   Input device: \(inputDevice)", category: .engine)
        dlog("   Output device: \(outputDevice)", category: .engine)

        self.inputDeviceID = inputDevice
        self.outputDeviceID = outputDevice

        // Stop old units before tearing them down so their callbacks can't
        // touch buffers that cleanup() is about to free.
        if isRunning {
            stop()
        }
        guard !isRunning else {
            recordSetupFailure("stop")
            return
        }

        // Cleanup any existing units/buffers
        guard cleanup() else {
            recordSetupFailure("cleanup")
            return
        }
        var setupSucceeded = false
        defer {
            if !setupSucceeded {
                DiagnosticEventStore.shared.record("engine.setup.failed")
                if cleanup() {
                    restoreDeviceSampleRates()
                }
            }
        }

        guard captureOriginalSampleRate(outputDevice), captureOriginalSampleRate(inputDevice) else {
            recordSetupFailure("originalSampleRates")
            return
        }

        let negotiation = AudioSampleRateNegotiation.resolve(
            preferredRate: preferredSampleRate,
            read: { self.deviceSampleRates() },
            setInput: { self.setDeviceSampleRate(inputDevice, rate: $0) },
            setOutput: { self.setDeviceSampleRate(outputDevice, rate: $0) },
            pause: { Thread.sleep(forTimeInterval: 0.01) }
        )
        guard case let .success(finalOutRate) = negotiation else {
            recordSetupFailure("sampleRateNegotiation")
            dlog("Sample rate negotiation failed: \(negotiation)", level: .error, category: .engine)
            return
        }
        let finalInRate = finalOutRate
        self.currentSampleRate = finalOutRate
        rebuildActiveEQFilter(sampleRate: finalOutRate)
        rebuildRoomFilter(sampleRate: finalOutRate)
        DiagnosticEventStore.shared.record(
            "engine.setup.format",
            details: [
                "inputRateHz": String(format: "%.0f", finalInRate),
                "outputRateHz": String(format: "%.0f", finalOutRate),
                "ratesMatch": String(abs(finalInRate - finalOutRate) < 1.0)
            ]
        )
        dlog("📡 Final sample rates: input=\(finalInRate)Hz, output=\(finalOutRate)Hz", category: .engine)

        guard let bufferConfiguration = AudioBufferSizeNegotiation.resolve(
            inputDevice: inputDevice,
            outputDevice: outputDevice,
            read: { self.deviceBufferFrameSize($0) },
            set: { self.setDeviceBufferFrameSize($0, frames: $1) }
        ) else {
            recordSetupFailure("bufferFrameSizes")
            dlog("Could not confirm device buffer frame sizes", level: .error, category: .engine)
            return
        }
        let actualInputBufferFrames = bufferConfiguration.inputFrames
        let actualOutputBufferFrames = bufferConfiguration.outputFrames
        DiagnosticEventStore.shared.record("engine.setup.buffers", details: [
            "inputFrames": "\(actualInputBufferFrames)",
            "outputFrames": "\(actualOutputBufferFrames)",
            "inputRequestConfirmed": "\(bufferConfiguration.inputRequestConfirmed)",
            "outputRequestConfirmed": "\(bufferConfiguration.outputRequestConfirmed)"
        ])
        if actualInputBufferFrames != actualOutputBufferFrames {
            DiagnosticEventStore.shared.record("engine.setup.bufferMismatch", details: [
                "inputFrames": "\(actualInputBufferFrames)",
                "outputFrames": "\(actualOutputBufferFrames)"
            ])
            dlog(
                "ℹ️ Buffer size mismatch: input=\(actualInputBufferFrames), output=\(actualOutputBufferFrames). SPSCRingBuffer adapts.",
                category: .engine
            )
        }

        logDeviceBufferInfo(inputDevice, label: "INPUT")
        logDeviceBufferInfo(outputDevice, label: "OUTPUT")

        // Desired client format (Float32, non-interleaved, up to 2ch)
        let targetSampleRate: Double = self.currentSampleRate
        var clientFormat = AudioStreamBasicDescription(
            mSampleRate: targetSampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonInterleaved,
            mBytesPerPacket: 4,
            mFramesPerPacket: 1,
            mBytesPerFrame: 4,
            mChannelsPerFrame: 2,
            mBitsPerChannel: 32,
            mReserved: 0
        )
        var outputClientFormat = clientFormat
        var maxFramesPerSlice: UInt32 = 4096
        let mfsSize = UInt32(MemoryLayout<UInt32>.size)

        // MARK: Create INPUT unit (HAL, attached to virtual audio device)

        do {
            var desc = AudioComponentDescription(
                componentType: kAudioUnitType_Output,
                componentSubType: kAudioUnitSubType_HALOutput,
                componentManufacturer: kAudioUnitManufacturer_Apple,
                componentFlags: 0,
                componentFlagsMask: 0
            )
            guard let comp = AudioComponentFindNext(nil, &desc) else {
                recordSetupFailure("inputComponent")
                dlog("❌ Failed to find HAL Output Audio Component (input)", category: .engine)
                return
            }
            var unit: AudioUnit?
            var status = AudioComponentInstanceNew(comp, &unit)
            guard status == noErr, let iu = unit else {
                recordSetupFailure("inputUnitCreate", status: status)
                dlog("❌ Failed to create INPUT unit: \(status)", category: .engine)
                return
            }
            inputUnit = iu

            var enable: UInt32 = 1
            var disable: UInt32 = 0

            // Enable input on element 1, disable output on element 0
            status = AudioUnitSetProperty(
                iu,
                kAudioOutputUnitProperty_EnableIO,
                kAudioUnitScope_Input,
                1,
                &enable,
                UInt32(MemoryLayout<UInt32>.size)
            )
            if status != noErr {
                recordSetupFailure("inputEnable", status: status)
                dlog("❌ Failed to enable INPUT on inputUnit: \(status)", category: .engine)
                return
            }
            status = AudioUnitSetProperty(
                iu,
                kAudioOutputUnitProperty_EnableIO,
                kAudioUnitScope_Output,
                0,
                &disable,
                UInt32(MemoryLayout<UInt32>.size)
            )
            if status != noErr {
                recordSetupFailure("inputDisableOutput", status: status)
                dlog("❌ Failed to disable OUTPUT on inputUnit: \(status)", category: .engine)
                return
            }

            // Attach to virtual audio input device
            var inDev = inputDevice
            status = AudioUnitSetProperty(
                iu,
                kAudioOutputUnitProperty_CurrentDevice,
                kAudioUnitScope_Global,
                0,
                &inDev,
                UInt32(MemoryLayout<AudioDeviceID>.size)
            )
            if status != noErr {
                recordSetupFailure("inputDevice", status: status)
                dlog("❌ Failed to set INPUT device: \(status)", category: .engine)
                return
            }

            // Query actual input format to derive channel count
            var inFormat = AudioStreamBasicDescription()
            var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
            status = AudioUnitGetProperty(
                iu,
                kAudioUnitProperty_StreamFormat,
                kAudioUnitScope_Input,
                1,
                &inFormat,
                &size
            )
            if status == noErr, AudioClientFormatValidation.isValidHardwareFormat(inFormat, size: size) {
                let isFloat = (inFormat.mFormatFlags & kAudioFormatFlagIsFloat) != 0
                let bitsPerChannel = inFormat.mBitsPerChannel
                dlog(
                    "📊 Input device format: \(inFormat.mChannelsPerFrame)ch, \(inFormat.mSampleRate)Hz, \(bitsPerChannel)bit, float=\(isFloat)",
                    category: .engine
                )
                self.channelCount = max(1, min(2, inFormat.mChannelsPerFrame))
            } else {
                recordSetupFailure("inputDeviceFormat", status: status)
                return
            }
            clientFormat.mChannelsPerFrame = self.channelCount

            dlog(
                "🎯 Forcing client sample rate: \(targetSampleRate)Hz (set devices to 48k in Audio MIDI Setup)",
                category: .engine
            )

            // Configure client stream format on INPUT unit's output (element 1)
            guard setClientFormat(iu, scope: kAudioUnitScope_Output, element: 1, format: clientFormat) else { return }
            _ = AudioUnitSetProperty(
                iu,
                kAudioUnitProperty_MaximumFramesPerSlice,
                kAudioUnitScope_Global,
                0,
                &maxFramesPerSlice,
                mfsSize
            )
            // Log INPUT client format (what AudioUnitRender will produce)
            var clientFmtCheck = AudioStreamBasicDescription()
            var cfSz = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
            if AudioUnitGetProperty(
                iu,
                kAudioUnitProperty_StreamFormat,
                kAudioUnitScope_Output,
                1,
                &clientFmtCheck,
                &cfSz
            ) == noErr {
                let interleaved = (clientFmtCheck.mFormatFlags & kAudioFormatFlagIsNonInterleaved) == 0
                dlog(
                    "📊 INPUT client format: \(clientFmtCheck.mChannelsPerFrame)ch, \(clientFmtCheck.mSampleRate)Hz, interleaved=\(interleaved)",
                    category: .engine
                )
            }

            // Register INPUT callback (push) — we will call AudioUnitRender inside it and write to ring buffer
            let selfPointer = Unmanaged.passUnretained(self).toOpaque()
            var inputCB = AURenderCallbackStruct(inputProc: inputCaptureCallbackFunction, inputProcRefCon: selfPointer)
            let statusCB = AudioUnitSetProperty(
                iu,
                kAudioOutputUnitProperty_SetInputCallback,
                kAudioUnitScope_Global,
                0,
                &inputCB,
                UInt32(MemoryLayout<AURenderCallbackStruct>.size)
            )
            if statusCB == noErr {
                dlog("✅ INPUT: SetInputCallback registered", category: .engine)
            } else {
                recordSetupFailure("inputCallback", status: statusCB)
                dlog("❌ INPUT: SetInputCallback failed — status=\(statusCB)", category: .engine)
                return
            }
        }

        // MARK: Create OUTPUT unit (HAL, attached to physical output)

        do {
            var desc = AudioComponentDescription(
                componentType: kAudioUnitType_Output,
                componentSubType: kAudioUnitSubType_HALOutput,
                componentManufacturer: kAudioUnitManufacturer_Apple,
                componentFlags: 0,
                componentFlagsMask: 0
            )
            guard let comp = AudioComponentFindNext(nil, &desc) else {
                recordSetupFailure("outputComponent")
                dlog("❌ Failed to find HAL Output Audio Component (output)", category: .engine)
                return
            }
            var unit: AudioUnit?
            var status = AudioComponentInstanceNew(comp, &unit)
            guard status == noErr, let ou = unit else {
                recordSetupFailure("outputUnitCreate", status: status)
                dlog("❌ Failed to create OUTPUT unit: \(status)", category: .engine)
                return
            }
            outputUnit = ou

            var enable: UInt32 = 1
            var disable: UInt32 = 0

            // Enable output on element 0, disable input on element 1
            status = AudioUnitSetProperty(
                ou,
                kAudioOutputUnitProperty_EnableIO,
                kAudioUnitScope_Output,
                0,
                &enable,
                UInt32(MemoryLayout<UInt32>.size)
            )
            if status != noErr {
                recordSetupFailure("outputEnable", status: status)
                dlog("❌ Failed to enable OUTPUT on outputUnit: \(status)", category: .engine)
                return
            }
            status = AudioUnitSetProperty(
                ou,
                kAudioOutputUnitProperty_EnableIO,
                kAudioUnitScope_Input,
                1,
                &disable,
                UInt32(MemoryLayout<UInt32>.size)
            )
            if status != noErr {
                recordSetupFailure("outputDisableInput", status: status)
                dlog("❌ Failed to disable INPUT on outputUnit: \(status)", category: .engine)
                return
            }

            // Attach to physical output device
            var outDev = outputDevice
            status = AudioUnitSetProperty(
                ou,
                kAudioOutputUnitProperty_CurrentDevice,
                kAudioUnitScope_Global,
                0,
                &outDev,
                UInt32(MemoryLayout<AudioDeviceID>.size)
            )
            if status != noErr {
                recordSetupFailure("outputDevice", status: status)
                dlog("❌ Failed to set OUTPUT device: \(status)", category: .engine)
                return
            }

            // Configure client stream format on OUTPUT unit's input (element 0)
            // Match device interleaving to avoid conversion issues
            var deviceFmt = AudioStreamBasicDescription()
            var deviceFmtSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
            status = AudioUnitGetProperty(
                ou,
                kAudioUnitProperty_StreamFormat,
                kAudioUnitScope_Output,
                0,
                &deviceFmt,
                &deviceFmtSize
            )
            guard status == noErr,
                  AudioClientFormatValidation.isValidHardwareFormat(deviceFmt, size: deviceFmtSize) else {
                recordSetupFailure("outputDeviceFormat", status: status)
                return
            }
            do {
                let deviceInterleaved = (deviceFmt.mFormatFlags & kAudioFormatFlagIsNonInterleaved) == 0
                let ch = max(UInt32(1), min(UInt32(2), deviceFmt.mChannelsPerFrame))
                let clientOutFormat = AudioStreamBasicDescription(
                    mSampleRate: targetSampleRate,
                    mFormatID: kAudioFormatLinearPCM,
                    mFormatFlags: deviceInterleaved ? (kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked) :
                        (kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonInterleaved),
                    mBytesPerPacket: deviceInterleaved ? (4 * ch) : 4,
                    mFramesPerPacket: 1,
                    mBytesPerFrame: deviceInterleaved ? (4 * ch) : 4,
                    mChannelsPerFrame: ch,
                    mBitsPerChannel: 32,
                    mReserved: 0
                )
                outputClientFormat = clientOutFormat
                guard setClientFormat(ou, scope: kAudioUnitScope_Input, element: 0, format: clientOutFormat)
                else { return }
            }
            _ = AudioUnitSetProperty(
                ou,
                kAudioUnitProperty_MaximumFramesPerSlice,
                kAudioUnitScope_Global,
                0,
                &maxFramesPerSlice,
                mfsSize
            )

            // Ensure output unit allocates its own render buffers (so ioData is non-nil)
            var shouldAllocate: UInt32 = 1
            status = AudioUnitSetProperty(
                ou,
                kAudioUnitProperty_ShouldAllocateBuffer,
                kAudioUnitScope_Input,
                0,
                &shouldAllocate,
                UInt32(MemoryLayout<UInt32>.size)
            )
            if status != noErr {
                recordSetupFailure("outputBufferAllocation", status: status)
                dlog("⚠️ Failed to set ShouldAllocateBuffer on outputUnit: \(status)", category: .engine)
            }

            // Set render callback on OUTPUT unit (scope Input, element 0)
            let selfPointer = Unmanaged.passUnretained(self).toOpaque()
            var renderCallback = AURenderCallbackStruct(
                inputProc: renderCallbackFunction,
                inputProcRefCon: selfPointer
            )
            status = AudioUnitSetProperty(
                ou,
                kAudioUnitProperty_SetRenderCallback,
                kAudioUnitScope_Input,
                0,
                &renderCallback,
                UInt32(MemoryLayout<AURenderCallbackStruct>.size)
            )
            if status != noErr {
                recordSetupFailure("outputRenderCallback", status: status)
                dlog("❌ Failed to set render callback: \(status)", category: .engine)
                return
            }
        }

        // Initialize both units
        if let iu = inputUnit {
            let s = AudioUnitInitialize(iu)
            if s != noErr {
                recordSetupFailure("inputInitialize", status: s)
                dlog("❌ Failed to initialize INPUT unit: \(s)", category: .engine)
                return
            }
        }
        if let ou = outputUnit {
            let s = AudioUnitInitialize(ou)
            if s != noErr {
                recordSetupFailure("outputInitialize", status: s)
                dlog("❌ Failed to initialize OUTPUT unit: \(s)", category: .engine)
                return
            }
        }

        guard case .success = AudioSampleRateNegotiation.waitForRate(
            currentSampleRate, read: { self.deviceSampleRates() },
            pause: { Thread.sleep(forTimeInterval: 0.01) }
        ), let iu = inputUnit, let ou = outputUnit,
        verifyClientFormat(iu, scope: kAudioUnitScope_Output, element: 1, expected: clientFormat),
        verifyClientFormat(ou, scope: kAudioUnitScope_Input, element: 0, expected: outputClientFormat) else {
            recordSetupFailure("initializedSampleRates")
            return
        }

        // Diagnostic: Inspect output unit stream formats
        if let ou = outputUnit {
            var fmt = AudioStreamBasicDescription()
            var sz = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
            if AudioUnitGetProperty(ou, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0, &fmt, &sz) == noErr {
                let interleaved = (fmt.mFormatFlags & kAudioFormatFlagIsNonInterleaved) == 0
                dlog(
                    "📊 Output unit input format: \(fmt.mChannelsPerFrame)ch, \(fmt.mSampleRate)Hz, interleaved=\(interleaved)",
                    category: .engine
                )
            }
            if AudioUnitGetProperty(ou, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 0, &fmt, &sz) ==
                noErr {
                let interleaved = (fmt.mFormatFlags & kAudioFormatFlagIsNonInterleaved) == 0
                dlog(
                    "📊 Output unit device format: \(fmt.mChannelsPerFrame)ch, \(fmt.mSampleRate)Hz, interleaved=\(interleaved)",
                    category: .engine
                )
            }
        }

        // 🔧 The MaximumFramesPerSlice writes above are best-effort: a unit may
        // reject or clamp them. Allocating for the requested value while a unit
        // kept a larger one is what lets a callback ask for more frames than the
        // buffers hold, so the buffers follow whatever the units actually report.
        let effectiveMaxFrames = max(
            maxFramesPerSlice,
            max(
                readMaximumFramesPerSlice(inputUnit) ?? maxFramesPerSlice,
                readMaximumFramesPerSlice(outputUnit) ?? maxFramesPerSlice
            )
        )
        if effectiveMaxFrames != maxFramesPerSlice {
            dlog(
                "⚠️ Requested MaximumFramesPerSlice \(maxFramesPerSlice), units report \(effectiveMaxFrames) — allocating for the larger value",
                level: .error,
                category: .engine
            )
        }

        // Pre-allocate buffers for render callback (after channelCount is known)
        allocateInputBuffer(maxFrames: effectiveMaxFrames, channels: self.channelCount)
        allocateOutputBuffer(maxFrames: effectiveMaxFrames, channels: self.channelCount)
        allocateRingBuffer(capacityFrames: Int(effectiveMaxFrames) * 16, channels: self.channelCount)
        guard inputBufferList != nil,
              outputBufferList != nil,
              outputScratchLeft != nil,
              outputScratchRight != nil,
              ringBuffer.isAllocated else {
            recordSetupFailure("bufferAllocation")
            dlog("❌ Failed to allocate audio buffers", level: .error, category: .engine)
            return
        }
        isSetupComplete = true
        setupSucceeded = true
        DiagnosticEventStore.shared.record(
            "engine.setup.ready",
            details: [
                "bufferFrames": "\(allocatedFrameCapacity)",
                "channels": "\(channelCount)",
                "sampleRateHz": String(format: "%.0f", currentSampleRate)
            ]
        )

        dlog("✅ Core Audio Units initialized successfully", category: .engine)
        dlog("🎤 Ready for real-time audio processing", category: .engine)
        dlog("🎛️ Biquad filter system ready (EQ not applied yet)", category: .engine)
    }

    // MARK: - EQ Application

    // 🔧 Пресети приходять і з зовнішніх файлів — NaN/Inf/екстремальні dB не мають дійти до фільтрів
    nonisolated private static func sanitizedDB(_ value: Float) -> Float {
        value.isFinite ? max(-20.0, min(20.0, value)) : 0.0
    }

    // 🔧 AutoEQ може вимагати глибшого ослаблення, ніж ручний діапазон −20…0 дБ.
    // Глибокий, але скінченний preamp не має мовчки викидати Direct/parametric каскад.
    nonisolated private static func sanitizedPreampDB(_ value: Float) -> Float {
        value.isFinite
            ? max(AppConstants.EQ.minimumAutomaticPreampDB, min(20.0, value))
            : 0.0
    }

    nonisolated static func sanitizedOutputBoost(_ value: Float) -> Float {
        value.isFinite ? min(max(value, 0.0), OutputSafetyProcessor.maximumBoostDB) : 0.0
    }

    /// Apply fixed-band EQ (10 bands)
    public func applyFixedBandEQ(
        _ gains: [Float],
        preamp: Float = 0.0,
        outputBoost: Float = 0.0,
        calibrationPreamp: Float = 0
    ) {
        clearDirectEQConfiguration()
        activeEQMode = .tenBand
        let preamp = Self.sanitizedPreampDB(preamp)
        let gains = gains.map(Self.sanitizedDB)
        let outputBoost = Self.sanitizedOutputBoost(outputBoost)
        self.preampGain = preamp
        calibrationPreampGain = calibrationPreamp.isFinite ? min(0, max(-20, calibrationPreamp)) : 0
        self.outputBoostGain = outputBoost
        self.eqGains = gains

        let bands = FixedBandEQDefinition.bands(mode: .tenBand, gains: gains)

        // ⚡ Use vDSP optimized filter (5-10x faster, ~5-10% CPU)
        let filter = BiquadFilterVDSP(sampleRate: Float(currentSampleRate))
        filter.configure(
            bands: bands,
            preamp: preamp + calibrationPreampGain,
            outputBoost: outputBoost,
            sampleRate: Float(currentSampleRate)
        )
        self.vdspFilter = filter
        updateActiveCeiling(outputBoost: outputBoost)
    }

    /// Apply 31-band graphic EQ using parametric peaks
    public func applyGraphicEQ31(
        _ gains: [Float],
        preamp: Float = 0.0,
        outputBoost: Float = 0.0,
        calibrationPreamp: Float = 0
    ) {
        clearDirectEQConfiguration()
        activeEQMode = .thirtyOneBand
        let preamp = Self.sanitizedPreampDB(preamp)
        let gains = gains.map(Self.sanitizedDB)
        let outputBoost = Self.sanitizedOutputBoost(outputBoost)
        self.preampGain = preamp
        calibrationPreampGain = calibrationPreamp.isFinite ? min(0, max(-20, calibrationPreamp)) : 0
        self.outputBoostGain = outputBoost
        self.eqGains = gains

        let bands = FixedBandEQDefinition.bands(mode: .thirtyOneBand, gains: gains)

        // ⚡ Use vDSP optimized filter (5-10x faster, ~5-10% CPU even with 31 bands)
        let filter = BiquadFilterVDSP(sampleRate: Float(currentSampleRate))
        filter.configure(
            bands: bands,
            preamp: preamp + calibrationPreampGain,
            outputBoost: outputBoost,
            sampleRate: Float(currentSampleRate)
        )
        self.vdspFilter = filter
        updateActiveCeiling(outputBoost: outputBoost)
    }

    func directEQPreampLimit(
        _ filters: [AutoEQSourceFilter], calibrationBands: [ParametricBand], calibrationPreamp: Float
    ) -> Float? {
        let rate = Float(currentSampleRate)
        guard rate.isFinite, rate > 0, AutoEQSourceFilter.validDirect(filters),
              filters.allSatisfy({ Float($0.frequency) < rate / 2 }) else { return nil }
        let sourceBands = filters.map(\.band)
        var centerErrorBudget = 0.25
        for (source, band) in zip(filters, sourceBands) {
            switch band.filterType {
            case .highShelf,
                 .lowShelf,
                 .peak:
                if band.gain == 0 { continue }
            default:
                break
            }
            let coefficients = BiquadResponseCalculator.coefficients(
                frequency: band.frequency, gain: band.gain, q: band.q,
                type: band.filterType, sampleRate: rate
            )
            guard !coefficients.isIdentity, coefficients.isStable,
                  let center = try? EQConverter.response(
                      coefficients, frequency: source.frequency, rate: currentSampleRate
                  )
            else { return nil }
            centerErrorBudget -= source.centerResponseError(center)
            guard centerErrorBudget >= 0 else { return nil }
        }
        guard let limit = try? EQConverter.directPreampLimit(
            bands: sourceBands + calibrationBands, sampleRate: currentSampleRate
        ) else { return nil }
        return min(0, limit - calibrationPreamp)
    }

    @discardableResult
    func applyDirectEQ(
        _ filters: [AutoEQSourceFilter], preamp: Float, outputBoost: Float,
        calibrationBands: [ParametricBand], calibrationPreamp: Float, retainingRequest: Bool = false
    ) -> Float? {
        guard preamp.isFinite, preamp >= AppConstants.EQ.minimumAutomaticPreampDB,
              AutoEQSourceFilter.validDirect(filters) else { return nil }
        let configuration = DirectEQConfiguration(
            filters: filters, calibrationBands: calibrationBands, preamp: Self.sanitizedPreampDB(preamp),
            outputBoost: Self.sanitizedOutputBoost(outputBoost),
            calibrationPreamp: calibrationPreamp.isFinite ? min(0, max(-20, calibrationPreamp)) : 0
        )
        return installDirectEQ(configuration, retainingRequest: retainingRequest)
    }

    @discardableResult
    private func installDirectEQ(
        _ configuration: DirectEQConfiguration, retainingRequest: Bool
    ) -> Float? {
        if let limit = directEQPreampLimit(
            configuration.filters, calibrationBands: configuration.calibrationBands,
            calibrationPreamp: configuration.calibrationPreamp
        ) {
            let attenuation = min(configuration.preamp, limit)
            if attenuation >= AppConstants.EQ.minimumAutomaticPreampDB {
                let rate = Float(currentSampleRate)
                let filter = BiquadFilterVDSP(sampleRate: rate)
                filter.configure(
                    bands: configuration.filters.map(\.band) + configuration.calibrationBands,
                    preamp: attenuation + configuration.calibrationPreamp,
                    outputBoost: configuration.outputBoost, sampleRate: rate, minimumGainMagnitude: 0
                )
                if filter.isPrepared {
                    var requested = configuration
                    if !retainingRequest { requested.preamp = attenuation }
                    activeDirectEQ = requested
                    appliedDirectPreamp = attenuation
                    appliedDirectPreampLimit = limit
                    vdspFilter = filter
                    updateActiveCeiling(outputBoost: configuration.outputBoost)
                    setDirectEQAvailability(true)
                    return attenuation
                }
            }
        }
        if retainingRequest {
            let currentRate = Float(currentSampleRate)
            let rate = currentRate.isFinite && currentRate > 0 ? currentRate : 48000
            let safe = BiquadFilterVDSP(sampleRate: rate)
            let attenuation = min(0, configuration.preamp + configuration.calibrationPreamp)
            if let limit = try? EQConverter.preampLimit(
                bands: configuration.calibrationBands, sampleRate: Double(rate)
            ) {
                safe.configure(
                    bands: configuration.calibrationBands, preamp: min(attenuation, limit), sampleRate: rate
                )
            } else {
                safe.configure(bands: [], preamp: attenuation, sampleRate: rate)
            }
            if !safe.isPrepared {
                safe.configure(bands: [], preamp: attenuation, sampleRate: rate)
            }
            activeDirectEQ = configuration
            appliedDirectPreamp = nil
            appliedDirectPreampLimit = nil
            vdspFilter = safe
            updateActiveCeiling(outputBoost: 0.0)
            setDirectEQAvailability(false)
        }
        return nil
    }

    private func clearDirectEQConfiguration() {
        activeDirectEQ = nil
        appliedDirectPreamp = nil
        appliedDirectPreampLimit = nil
        setDirectEQAvailability(false)
    }

    private func setDirectEQAvailability(_ value: Bool) {
        if isDirectEQAvailable != value { isDirectEQAvailable = value }
    }

    /// Rebuild active vDSP filter with new sample rate (called on sample rate change)
    func rebuildActiveEQFilter(sampleRate: Double) {
        currentSampleRate = sampleRate
        guard vdspFilter != nil else { return }
        if let activeDirectEQ {
            installDirectEQ(activeDirectEQ, retainingRequest: true)
        } else if activeEQMode == .thirtyOneBand {
            applyGraphicEQ31(
                eqGains,
                preamp: preampGain,
                outputBoost: outputBoostGain,
                calibrationPreamp: calibrationPreampGain
            )
        } else {
            applyFixedBandEQ(
                eqGains,
                preamp: preampGain,
                outputBoost: outputBoostGain,
                calibrationPreamp: calibrationPreampGain
            )
        }
    }

    /// Clear EQ
    public func clearEQ() {
        clearDirectEQConfiguration()
        activeEQMode = .tenBand
        self.vdspFilter = nil
        updateActiveCeiling(outputBoost: 0.0)
        self.preampGain = 0.0
        calibrationPreampGain = 0
        self.eqGains = Array(repeating: 0.0, count: 10)
        dlog("🎛️ EQ cleared", category: .engine)
    }

    // MARK: - Control

    @discardableResult
    public func start() -> Bool {
        guard let iu = inputUnit, let ou = outputUnit, isSetupComplete, !isRunning else {
            DiagnosticEventStore.shared.record("engine.start.failed", details: ["reason": "notReady"])
            dlog("⚠️ Core Audio Engine already running or not set up", category: .engine)
            return false
        }
        for counter in [
            diagnosticInputCallbacks,
            diagnosticOutputCallbacks,
            diagnosticLastInputCallback,
            diagnosticLastOutputCallback,
            diagnosticLastBlackHoleReadError,
            diagnosticLastInputSignal,
            diagnosticLastOutputSignal
        ] {
            seq_atomic_int64_store_release(counter, 0)
        }
        seq_atomic_int64_store_release(inputPromotionStatusAtomic, Self.promotionStatusNotAttempted)
        seq_atomic_int64_store_release(outputPromotionStatusAtomic, Self.promotionStatusNotAttempted)
        preparedTimebase = RealtimeThread.prepareTimebase()
        callbackWindow?.reset()
        ringBuffer.reset()
        ringBuffer.primeSilence(frames: 1024)
        let s1 = AudioOutputUnitStart(ou)
        guard s1 == noErr else {
            DiagnosticEventStore.shared.record("engine.start.failed", details: ["outputStatus": "\(s1)"])
            dlog("❌ Failed to start Core Audio Engine output: \(s1)", level: .error, category: .engine)
            return false
        }
        let fillAfterOutputStart = ringBuffer.availableForReading
        let s2 = AudioOutputUnitStart(iu)
        guard s2 == noErr else {
            AudioOutputUnitStop(ou)
            DiagnosticEventStore.shared.record("engine.start.failed", details: ["inputStatus": "\(s2)"])
            dlog("❌ Failed to start Core Audio Engine input: \(s2)", level: .error, category: .engine)
            return false
        }

        isRunning = true
        DiagnosticEventStore.shared.record("engine.start.succeeded", details: [
            "fillAfterOutputStart": "\(fillAfterOutputStart)",
            "fillAfterInputStart": "\(ringBuffer.availableForReading)"
        ])
        dlog("✅ Core Audio Engine started", category: .engine)
        dlog("   Audio flows: Input → EQ Processing → Output", category: .engine)
        #if DEBUG
            startDiagStatsTimer()
        #endif
        return true
    }

    /// Audio-thread health timer. Flushes every 30s on main queue; only logs
    /// when something interesting happens (high max, underrun, overrun) so we
    /// don't pollute the console during normal operation.
    private func startDiagStatsTimer() {
        #if DEBUG
            diagStatsTimer?.cancel()
            let t = DispatchSource.makeTimerSource(queue: .main)
            t.schedule(deadline: .now() + 30.0, repeating: 30.0)
            t.setEventHandler { [weak self] in
                guard let self else { return }
                let health = self.snapshotAudioHealth(source: "periodic")
                if health.isNotable {
                    dlog(
                        "⚠️ Audio health: max=\(health.maxNanos / 1000)µs avg=\(health.averageNanos / 1000)µs " +
                            "(deadline=\(health.deadlineNanos / 1000)µs) " +
                            "under=\(health.underruns) over=\(health.overruns)",
                        level: .warning,
                        category: .engine
                    )
                }
            }
            t.resume()
            diagStatsTimer = t
        #endif
    }

    private func snapshotAudioHealth(source: String) -> (
        underruns: Int32,
        overruns: Int32,
        fill: Int32,
        requested: UInt32,
        capacity: Int,
        intervalSeconds: Double,
        maxNanos: UInt64,
        averageNanos: UInt64,
        deadlineNanos: UInt64,
        isNotable: Bool
    ) {
        let diag = ringBuffer.snapshotAndResetDiag()
        var maxNanos: UInt64 = 0
        var averageNanos: UInt64 = 0
        var deadlineNanos: UInt64 = 0

        #if DEBUG
            maxNanos = maxInputCallbackNanos
            averageNanos = countInputCallbacks > 0 ? sumInputCallbackNanos / countInputCallbacks : 0
            maxInputCallbackNanos = 0
            sumInputCallbackNanos = 0
            countInputCallbacks = 0
            deadlineNanos = lastInputBufferFrames > 0
                ? UInt64(Double(lastInputBufferFrames) / currentSampleRate * 1_000_000_000)
                : 0
        #endif

        let isNotable = diag.underruns > 0 || diag.overruns > 0 ||
            (deadlineNanos > 0 && maxNanos > deadlineNanos / 2)
        if isNotable {
            var details = [
                "bufferCapacityFrames": "\(diag.capacity)",
                "fillFramesBeforeRead": "\(diag.fill)",
                "requestedFrames": "\(diag.requested)",
                "intervalSeconds": String(format: "%.3f", diag.intervalSeconds),
                "overruns": "\(diag.overruns)",
                "source": source,
                "underruns": "\(diag.underruns)",
                "callbackTiming": "unavailable"
            ]
            #if DEBUG
                details["callbackTiming"] = "debug"
                details.merge([
                    "averageCallbackMicros": "\(averageNanos / 1000)",
                    "deadlineMicros": "\(deadlineNanos / 1000)",
                    "maxCallbackMicros": "\(maxNanos / 1000)"
                ], uniquingKeysWith: { _, new in new })
            #endif
            DiagnosticEventStore.shared.record("engine.audioHealth", details: details)
        }

        return (
            diag.underruns,
            diag.overruns,
            diag.fill,
            diag.requested,
            diag.capacity,
            diag.intervalSeconds,
            maxNanos,
            averageNanos,
            deadlineNanos,
            isNotable
        )
    }

    private func stopDiagStatsTimer() {
        #if DEBUG
            diagStatsTimer?.cancel()
            diagStatsTimer = nil
        #endif
    }

    public func stop() {
        let wasRunning = isRunning
        // Stop test tone if running
        if seq_atomic_int32_load(testToneEnabledAtomic) != 0 {
            seq_atomic_int32_store_release(testToneEnabledAtomic, 0)
            dlog("🔕 Test tone auto-stopped (engine stopping)", category: .engine)
        }
        testToneOwner = nil

        var stopFailed = false
        if let iu = inputUnit {
            let status = AudioOutputUnitStop(iu)
            if status != noErr {
                stopFailed = true
                DiagnosticEventStore.shared.record(
                    "engine.stop.failed", details: ["unit": "input", "status": "\(status)"]
                )
                dlog("AudioOutputUnitStop input failed: \(status)", level: .error, category: .engine)
            }
        }
        if let ou = outputUnit {
            let status = AudioOutputUnitStop(ou)
            if status != noErr {
                stopFailed = true
                DiagnosticEventStore.shared.record(
                    "engine.stop.failed", details: ["unit": "output", "status": "\(status)"]
                )
                dlog("AudioOutputUnitStop output failed: \(status)", level: .error, category: .engine)
            }
        }
        if stopFailed {
            isRunning = true
            return
        }
        isRunning = false
        if wasRunning {
            DiagnosticEventStore.shared.record("engine.stop")
        }

        // Re-promote callback threads on next start (they may be new threads).
        didPromoteInputThread = false
        didPromoteOutputThread = false
        seq_atomic_int64_store_release(inputPromotionStatusAtomic, Self.promotionStatusNotAttempted)
        seq_atomic_int64_store_release(outputPromotionStatusAtomic, Self.promotionStatusNotAttempted)

        peakMeter.resetToZero()
        ringBuffer.reset()

        #if DEBUG
            stopDiagStatsTimer()
        #endif
        stopNativeRTMetricsTimer()
        pendingNativeRTNominalBufferFrames = nil
        seq_atomic_int32_store_release(nativeRTMetricsStorage.rtMetricsEnabledAtomic, 0)
        seq_atomic_int64_store_release(nativeRTMetricsStorage.lastCallbackEntryTicksAtomic, 0)

        dlog("🛑 Core Audio Engine stopped", category: .engine)
    }

    // MARK: - Diagnostics API

    var isTestToneActive: Bool {
        seq_atomic_int32_load(testToneEnabledAtomic) != 0
    }

    func recentMeteredSignal() -> (input: Bool, postEQ: Bool) {
        let input = seq_atomic_int64_load_acquire(diagnosticLastInputSignal)
        let postEQ = seq_atomic_int64_load_acquire(diagnosticLastOutputSignal)
        let now = mach_absolute_time()
        return (Self.isRecentSignal(input, now: now), Self.isRecentSignal(postEQ, now: now))
    }

    static func isRecentSignal(_ timestamp: Int64, now: UInt64) -> Bool {
        let observed = UInt64(bitPattern: timestamp)
        guard observed != 0, observed <= now else { return false }
        return AudioConvertHostTimeToNanos(now - observed) <= 2_000_000_000
    }

    private static func microphoneAccessDescription(_ status: AVAuthorizationStatus) -> String {
        switch status {
        case .authorized: "authorized"
        case .denied: "denied"
        case .restricted: "restricted"
        case .notDetermined: "not determined"
        @unknown default: "unknown"
        }
    }

    func diagnosticSummary(backend: ActiveAudioRoutingBackend) -> String {
        let pipeline = vdspFilter != nil ? "vDSP" : "none"
        let now = mach_absolute_time()
        let microphoneAccess = Self.microphoneAccessDescription(AVCaptureDevice.authorizationStatus(for: .audio))
        let lastBlackHoleReadError = seq_atomic_int64_load_acquire(diagnosticLastBlackHoleReadError)
        let summary = """
        Setup complete: \(isSetupComplete)
        Engine running: \(isRunning)
        Processing pipeline: \(pipeline)
        Client sample rate: \(String(format: "%.0f", currentSampleRate)) Hz
        Channels: \(channelCount)
        Processing buffer capacity (not latency): \(allocatedFrameCapacity) frames
        Last metered input signal above -80 dBFS: \(Self.ageDescription(seq_atomic_int64_load_acquire(diagnosticLastInputSignal), now: now))
        Last metered post-EQ signal above -80 dBFS: \(Self.ageDescription(seq_atomic_int64_load_acquire(diagnosticLastOutputSignal), now: now))
        BlackHole microphone access: \(microphoneAccess)
        Last BlackHole input read error: \(lastBlackHoleReadError == 0 ? "not observed" : String(lastBlackHoleReadError))
        Test tone active: \(isTestToneActive)
        Signal in physical output buffer during last test tone: \(testToneOutputObserved)
        """
        if backend == .native, isRunning {
            let recent = callbackWindow?.recentCounts()
            var nativeSummary = summary + "\n" + """
            Process Tap callbacks in current run: \(seq_atomic_int64_load_acquire(diagnosticNativeCallbacks))
            Process Tap callbacks in approximately the last 60 seconds: \(recent?.native ?? 0)
            Last Process Tap callback: \(Self.ageDescription(seq_atomic_int64_load_acquire(diagnosticLastNativeCallback), now: now))
            Process Tap callbacks with populated output: \(seq_atomic_int64_load_acquire(diagnosticNativeOutputCallbacks))
            BlackHole ring-buffer health: not applicable (backend inactive)
            """
            if let snap = nativeRTMetricsStorage.snapshot(), snap.executedCallbacks + snap.earlyReturnCallbacks > 0 {
                nativeSummary += "\n" + """
                Native RT metrics epoch: \(snap.epoch) (status: \(snap.isValid ? "valid" : "invalid"))
                Executed callbacks: \(snap.executedCallbacks)
                Early return callbacks: \(snap.earlyReturnCallbacks)
                Total processed frames: \(snap.totalCallbackFrames)
                Observed callback frames: min=\(snap.minObservedFrames), max=\(snap.maxObservedFrames) (nominal=\(snap.nominalBufferFrames))
                Average callback execution: \(snap.averageExecutionNanos / 1000)µs
                Cumulative max callback execution: \(snap.maxExecutionNanosSinceEpoch / 1000)µs
                Budget overruns: \(snap.budgetOverrunCount)
                Cadence gaps (>1.5x nominal): \(snap.cadenceGapCount) (max cadence=\(snap.maxCadenceNanosSinceEpoch / 1000)µs)
                Duration histogram: <250µs: \(snap.bucketUnder250us), 250-500µs: \(snap.bucket250To500us), 500-1000µs: \(snap.bucket500To1000us), 1000-2000µs: \(snap.bucket1000To2000us), >2000µs: \(snap.bucketOver2000us)
                """
            }
            return nativeSummary
        }
        guard backend == .blackHole, isRunning else {
            return summary + "\nBlackHole ring-buffer health: not applicable (backend inactive)"
        }
        let health = snapshotAudioHealth(source: "export")
        let lifetime = ringBuffer.lifetimeDiagnostics()
        let recent = callbackWindow?.recentCounts()
        return summary + "\n" + """
        Input callbacks in current run: \(seq_atomic_int64_load_acquire(diagnosticInputCallbacks))
        Output callbacks in current run: \(seq_atomic_int64_load_acquire(diagnosticOutputCallbacks))
        Input thread priority promotion: \(Self.promotionStatusDescription(seq_atomic_int64_load_acquire(inputPromotionStatusAtomic)))
        Output thread priority promotion: \(Self.promotionStatusDescription(seq_atomic_int64_load_acquire(outputPromotionStatusAtomic)))
        Input callbacks in approximately the last 60 seconds: \(recent?.input ?? 0)
        Output callbacks in approximately the last 60 seconds: \(recent?.output ?? 0)
        Last input callback: \(Self.ageDescription(seq_atomic_int64_load_acquire(diagnosticLastInputCallback), now: now))
        Last output callback: \(Self.ageDescription(seq_atomic_int64_load_acquire(diagnosticLastOutputCallback), now: now))
        Ring-buffer capacity: \(health.capacity) frames
        Last ring-buffer fill before read: \(health.fill) frames
        Frames requested by that read: \(health.requested)
        Counter interval: \(String(
            format: "%.3f",
            health.intervalSeconds
        )) seconds since previous sample or buffer reset
        Underruns in interval: \(health.underruns)
        Overruns in interval: \(health.overruns)
        Underruns since launch: \(lifetime.underruns)
        Overruns since launch: \(lifetime.overruns)
        Last underrun: \(Self.ageDescription(Int64(bitPattern: lifetime.lastUnderrun), now: now))
        Last overrun: \(Self.ageDescription(Int64(bitPattern: lifetime.lastOverrun), now: now))
        Export resets interval counters. Fill is a last-read snapshot, not measured end-to-end latency.
        """
    }

    static func promotionStatusDescription(_ rawValue: Int64) -> String {
        if rawValue == promotionStatusNotAttempted {
            return "not attempted"
        }
        if rawValue == 0 {
            return "success (0)"
        }
        return "failed (\(rawValue))"
    }

    static func ageDescription(_ timestamp: Int64, now: UInt64) -> String {
        guard timestamp != 0 else { return "not observed" }
        let observed = UInt64(bitPattern: timestamp)
        let ticks = now >= observed ? now - observed : 0
        let elapsed = AudioConvertHostTimeToNanos(ticks)
        return String(format: "%.1f seconds ago", Double(elapsed) / 1_000_000_000)
    }

    public func printAudioUnitDiagnostics() {
        dlog("===== CoreAudioEngine Diagnostics =====", category: .engine)
        dlog("Devices: input=\(inputDeviceID), output=\(outputDeviceID)", category: .engine)
        if let inSR = getDeviceSampleRate(inputDeviceID) { dlog("Input device SR: \(inSR)", category: .engine) }
        if let outSR = getDeviceSampleRate(outputDeviceID) { dlog("Output device SR: \(outSR)", category: .engine) }
        dlog("Client sampleRate: \(currentSampleRate), channels: \(channelCount)", category: .engine)

        if let iu = inputUnit {
            var fmt = AudioStreamBasicDescription(); var sz = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
            if AudioUnitGetProperty(iu, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 1, &fmt, &sz) ==
                noErr {
                let interleaved = (fmt.mFormatFlags & kAudioFormatFlagIsNonInterleaved) == 0
                dlog(
                    "INPUT client fmt: \(fmt.mChannelsPerFrame)ch, \(fmt.mSampleRate)Hz, interleaved=\(interleaved)",
                    category: .engine
                )
            }
        }
        if let ou = outputUnit {
            var fmt = AudioStreamBasicDescription(); var sz = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
            if AudioUnitGetProperty(ou, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0, &fmt, &sz) == noErr {
                let interleaved = (fmt.mFormatFlags & kAudioFormatFlagIsNonInterleaved) == 0
                dlog(
                    "OUTPUT client fmt: \(fmt.mChannelsPerFrame)ch, \(fmt.mSampleRate)Hz, interleaved=\(interleaved)",
                    category: .engine
                )
            }
            if AudioUnitGetProperty(ou, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 0, &fmt, &sz) ==
                noErr {
                let interleaved = (fmt.mFormatFlags & kAudioFormatFlagIsNonInterleaved) == 0
                dlog(
                    "OUTPUT device fmt: \(fmt.mChannelsPerFrame)ch, \(fmt.mSampleRate)Hz, interleaved=\(interleaved)",
                    category: .engine
                )
            }
        }
        dlog(
            "Buffers: inputABL capBytes=\(bufferCapacity), ring=\(ringBuffer.capacity) frames, rbRead=\(ringBuffer.readIndex), rbWrite=\(ringBuffer.writeIndex), avail=\(ringBuffer.availableForReading)",
            category: .engine
        )
        dlog("Engine running: \(isRunning)", category: .engine)
        dlog("Last OUT timestamps: \(lastOutSampleTimes.suffix(5))", category: .engine)
        dlog("Last IN timestamps: \(lastInSampleTimes.suffix(5))", category: .engine)
        dlog("=======================================", category: .engine)
    }

    fileprivate func appendOutTs(_ s: Double) {
        lastOutSampleTimes.append(s)
        if lastOutSampleTimes.count > 32 { lastOutSampleTimes.removeFirst(lastOutSampleTimes.count - 32) }
    }

    fileprivate func appendInTs(_ s: Double) {
        lastInSampleTimes.append(s)
        if lastInSampleTimes.count > 32 { lastInSampleTimes.removeFirst(lastInSampleTimes.count - 32) }
    }

    // MARK: - Meter Publishing (delegated to PeakMeter)

    /// 🔧 Thread safety: lock serializes cleanup between deinit and setup().
    /// The body is idempotent (every handle is nil-ed after release), so it is
    /// safe to call again on every device re-setup.
    private let cleanupLock = NSLock()

    @discardableResult
    private func cleanup() -> Bool {
        cleanupLock.lock()
        defer { cleanupLock.unlock() }
        isSetupComplete = false

        if let iu = inputUnit {
            guard disposeAudioUnit(iu) else { return false }
            inputUnit = nil
        }
        if let ou = outputUnit {
            guard disposeAudioUnit(ou) else { return false }
            outputUnit = nil
        }
        if let abl = inputABL, let ablPtr = inputBufferList {
            for i in 0..<abl.count where abl[i].mData != nil {
                free(abl[i].mData)
                abl[i].mData = nil
            }
            free(UnsafeMutableRawPointer(ablPtr))
            inputABL = nil
            inputBufferList = nil
        }
        if let abl = outputABL, let ablPtr = outputBufferList {
            for i in 0..<abl.count where abl[i].mData != nil {
                free(abl[i].mData)
                abl[i].mData = nil
            }
            free(UnsafeMutableRawPointer(ablPtr))
            outputABL = nil
            outputBufferList = nil
        }

        outputScratchLeft?.deallocate()
        outputScratchRight?.deallocate()
        outputScratchLeft = nil
        outputScratchRight = nil

        // Deallocate ring buffer (safe to call multiple times)
        ringBuffer.deallocate()

        dlog("✅ CoreAudioEngine: Cleanup complete (including ring buffers)", category: .engine)
        return true
    }

    private func disposeAudioUnit(_ unit: AudioUnit) -> Bool {
        for (step, operation) in [
            ("stop", { AudioOutputUnitStop(unit) }),
            ("uninitialize", { AudioUnitUninitialize(unit) }),
            ("dispose", { AudioComponentInstanceDispose(unit) })
        ] {
            let status = operation()
            guard status == noErr else {
                DiagnosticEventStore.shared.record(
                    "engine.cleanup.failed", details: ["step": step, "status": "\(status)"]
                )
                dlog("Audio unit cleanup failed at \(step): \(status)", level: .error, category: .engine)
                return false
            }
        }
        return true
    }

    // MARK: - Buffer Management

    /// Reads back the frame limit a unit actually accepted, or nil if it cannot be queried.
    private func readMaximumFramesPerSlice(_ unit: AudioUnit?) -> UInt32? {
        guard let unit else { return nil }
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        let status = AudioUnitGetProperty(
            unit,
            kAudioUnitProperty_MaximumFramesPerSlice,
            kAudioUnitScope_Global,
            0,
            &value,
            &size
        )
        guard status == noErr, value > 0 else { return nil }
        return value
    }

    private func allocateInputBuffer(maxFrames: UInt32, channels: UInt32) {
        if let abl = inputABL, let ablPtr = inputBufferList {
            for i in 0..<abl.count where abl[i].mData != nil {
                free(abl[i].mData)
                abl[i].mData = nil
            }
            free(UnsafeMutableRawPointer(ablPtr))
            inputABL = nil
            inputBufferList = nil
        }
        let bytesPerFrame: UInt32 = 4
        bufferCapacity = maxFrames * bytesPerFrame
        allocatedFrameCapacity = maxFrames
        let totalSize = MemoryLayout<AudioBufferList>.size + (Int(channels) - 1) * MemoryLayout<AudioBuffer>.stride
        guard let rawPtr = malloc(totalSize) else { return }
        let ablPtr = rawPtr.bindMemory(to: AudioBufferList.self, capacity: 1)
        ablPtr.pointee.mNumberBuffers = channels
        let abl = UnsafeMutableAudioBufferListPointer(ablPtr)
        for i in 0..<Int(channels) {
            abl[i].mNumberChannels = 1
            abl[i].mDataByteSize = bufferCapacity
            abl[i].mData = malloc(Int(bufferCapacity))
        }
        inputABL = abl
        inputBufferList = ablPtr
        dlog("🎛️ Pre-allocated input buffer: \(maxFrames) frames, \(channels) channels", category: .engine)
    }

    private func allocateOutputBuffer(maxFrames: UInt32, channels: UInt32) {
        outputScratchLeft?.deallocate()
        outputScratchRight?.deallocate()
        outputScratchLeft = .allocate(capacity: Int(maxFrames) * 2)
        outputScratchRight = .allocate(capacity: Int(maxFrames))
        if let abl = outputABL, let ablPtr = outputBufferList {
            for i in 0..<abl.count where abl[i].mData != nil {
                free(abl[i].mData)
                abl[i].mData = nil
            }
            free(UnsafeMutableRawPointer(ablPtr))
            outputABL = nil
            outputBufferList = nil
        }
        let bytesPerFrame: UInt32 = 4
        let capacity = maxFrames * bytesPerFrame
        let totalSize = MemoryLayout<AudioBufferList>.size + (Int(channels) - 1) * MemoryLayout<AudioBuffer>.stride
        guard let rawPtr = malloc(totalSize) else { return }
        let ablPtr = rawPtr.bindMemory(to: AudioBufferList.self, capacity: 1)
        ablPtr.pointee.mNumberBuffers = channels
        let abl = UnsafeMutableAudioBufferListPointer(ablPtr)
        for i in 0..<Int(channels) {
            abl[i].mNumberChannels = 1
            abl[i].mDataByteSize = capacity
            abl[i].mData = malloc(Int(capacity))
        }
        outputABL = abl
        outputBufferList = ablPtr
        dlog("🎛️ Pre-allocated output buffer: \(maxFrames) frames, \(channels) channels", category: .engine)
    }

    // MARK: - EQ Control

    /// Set single EQ band (rebuilds filter chain)
    public func setEQBand(index: Int, gain: Float) {
        guard index >= 0, index < eqGains.count, gain.isFinite else { return }
        eqGains[index] = max(-20.0, min(20.0, gain))

        // Rebuild filter chain with new gains
        applyCurrentEQGains()
    }

    /// Get current band gain
    public func getBandGain(index: Int) -> Float {
        guard index < eqGains.count else { return 0.0 }
        return eqGains[index]
    }

    /// Enable/disable EQ processing (bypass)
    public func setEnabled(_ enabled: Bool) {
        isEnabled = enabled
        dlog("🎛️ CoreAudioEngine EQ \(enabled ? "enabled" : "bypassed")", category: .engine)
    }

    public func startTestTone(_ freq: Float = 440.0, owner: UUID? = nil) {
        seq_atomic_int64_store_release(diagnosticTestToneOutputSeen, 0)
        seq_atomic_int64_store_release(diagnosticTestToneDeviceBufferSeen, 0)
        guard isRunning else {
            dlog("⚠️ Cannot start test tone: CoreAudioEngine not running", category: .engine)
            dlog("   Please enable EQ first", category: .engine)
            return
        }
        testToneOwner = owner

        let previousCommand = UInt64(bitPattern: seq_atomic_int64_load_relaxed(testToneCommandAtomic))
        let resetGeneration = UInt32(truncatingIfNeeded: previousCommand >> 32) &+ 1
        let command = UInt64(resetGeneration) << 32 | UInt64(freq.bitPattern)
        seq_atomic_int64_store_release(testToneCommandAtomic, Int64(bitPattern: command))
        seq_atomic_int32_store_release(testToneEnabledAtomic, 1)
        DiagnosticEventStore.shared.record("engine.testTone.started", details: ["frequencyHz": "\(freq)"])
        dlog("🔔 Test tone enabled: \(freq) Hz", category: .engine)
    }

    /// Starts a UI test tone only when no other tone is active.
    /// Returns false when the engine is stopped or another owner already has a tone.
    @discardableResult
    public func startTestToneIfIdle(_ freq: Float = 440.0, owner: UUID) -> Bool {
        guard seq_atomic_int32_load(testToneEnabledAtomic) == 0 else { return false }
        startTestTone(freq, owner: owner)
        return seq_atomic_int32_load(testToneEnabledAtomic) != 0
    }

    /// Finishes a UI test tone only for the owner that started it.
    /// Returns nil when the session was replaced, stopped, or invalidated.
    public func finishTestTone(owner: UUID) -> Bool? {
        guard testToneOwner == owner else { return nil }
        let observed = testToneOutputObserved
        stopTestTone(owner: owner)
        return observed
    }

    public func stopTestTone(owner: UUID? = nil) {
        if let owner, testToneOwner != owner { return }
        testToneOwner = nil
        seq_atomic_int32_store_release(testToneEnabledAtomic, 0)
        DiagnosticEventStore.shared.record("engine.testTone.stopped", details: [
            "postEQSignalObserved": "\(seq_atomic_int64_load_acquire(diagnosticTestToneOutputSeen) != 0)",
            "outputBufferSignalObserved": "\(testToneOutputObserved)"
        ])
        dlog("🔕 Test tone disabled", category: .engine)
    }

    var testToneOutputObserved: Bool {
        seq_atomic_int64_load_acquire(diagnosticTestToneDeviceBufferSeen) != 0
    }

    @inline(__always)
    func noteNativeTestToneOutput(left: UnsafePointer<Float>, right: UnsafePointer<Float>, frameCount: Int) {
        guard seq_atomic_int32_load(testToneEnabledAtomic) != 0,
              seq_atomic_int64_load_acquire(diagnosticTestToneOutputSeen) != 0,
              frameCount > 0 else { return }
        var leftPeak: Float = 0
        var rightPeak: Float = 0
        vDSP_maxmgv(left, 1, &leftPeak, vDSP_Length(frameCount))
        vDSP_maxmgv(right, 1, &rightPeak, vDSP_Length(frameCount))
        if max(leftPeak, rightPeak) > 0.0001 {
            seq_atomic_int64_store_release(diagnosticTestToneDeviceBufferSeen, 1)
        }
    }

    @inline(__always)
    func noteNativeCallbackInvocation() {
        seq_atomic_int64_fetch_add(diagnosticNativeCallbacks, 1)
        seq_atomic_int64_store_release(diagnosticLastNativeCallback, Int64(bitPattern: mach_absolute_time()))
    }

    @inline(__always)
    func noteNativeOutputCallback(frameCount: Int) {
        guard frameCount > 0 else { return }
        seq_atomic_int64_fetch_add(diagnosticNativeOutputCallbacks, 1)
    }

    @inline(__always)
    func noteNativeRenderMetrics(entryTicks: UInt64, exitTicks: UInt64, frameCount: Int, earlyReturn: Bool) {
        guard seq_atomic_int32_load(nativeRTMetricsStorage.rtMetricsEnabledAtomic) != 0 else { return }

        if seq_atomic_int32_exchange(nativeRTMetricsStorage.writerActiveAtomic, 1) != 0 {
            return
        }
        defer {
            seq_atomic_int32_store_release(nativeRTMetricsStorage.writerActiveAtomic, 0)
        }

        guard entryTicks > 0, exitTicks >= entryTicks else { return }

        let elapsedTicks = exitTicks &- entryTicks
        let tb = CoreAudioEngine.machTimebase
        guard tb.denom > 0 else { return }

        let (multiplied, multOverflow) = elapsedTicks.multipliedReportingOverflow(by: UInt64(tb.numer))
        let elapsedNanos: UInt64 = if multOverflow {
            UInt64.max
        } else {
            multiplied / UInt64(tb.denom)
        }

        let srBits = UInt64(bitPattern: seq_atomic_int64_load_acquire(nativeRTMetricsStorage.sampleRateBitsAtomic))
        let sr = Double(bitPattern: srBits)
        guard sr.isFinite, sr >= 1000.0, sr <= 10_000_000.0 else { return }

        let s = UInt32(bitPattern: seq_atomic_int32_load(nativeRTMetricsStorage.sequenceAtomic) &+ 1)
        seq_atomic_int32_store_release(nativeRTMetricsStorage.sequenceAtomic, Int32(bitPattern: s))

        let lastEntry =
            UInt64(bitPattern: seq_atomic_int64_load_relaxed(nativeRTMetricsStorage.lastCallbackEntryTicksAtomic))
        if lastEntry > 0, entryTicks >= lastEntry {
            let cadenceTicks = entryTicks &- lastEntry
            let (cadenceMult, cadenceOverflow) = cadenceTicks.multipliedReportingOverflow(by: UInt64(tb.numer))
            let cadenceNanos: UInt64 = cadenceOverflow ? UInt64.max : cadenceMult / UInt64(tb.denom)

            seq_atomic_int64_store_max_bounded(
                nativeRTMetricsStorage.maxCadenceNanosAtomic,
                Int64(bitPattern: cadenceNanos)
            )

            let nominalFrames =
                UInt64(bitPattern: Int64(seq_atomic_int32_load(nativeRTMetricsStorage.nominalFramesAtomic)))
            if nominalFrames > 0 {
                let periodSeconds = Double(nominalFrames) / sr
                if periodSeconds.isFinite, periodSeconds > 0, periodSeconds < 3600.0 {
                    let nominalPeriodNanos = UInt64(periodSeconds * 1_000_000_000.0)
                    let gapThreshold = nominalPeriodNanos &+ (nominalPeriodNanos >> 1)
                    if cadenceNanos > gapThreshold {
                        seq_atomic_int64_fetch_add(nativeRTMetricsStorage.cadenceGapCountAtomic, 1)
                    }
                }
            }
        }
        seq_atomic_int64_store_relaxed(
            nativeRTMetricsStorage.lastCallbackEntryTicksAtomic,
            Int64(bitPattern: entryTicks)
        )

        if earlyReturn {
            seq_atomic_int64_fetch_add(nativeRTMetricsStorage.earlyReturnCallbacksAtomic, 1)
        } else {
            seq_atomic_int64_fetch_add(nativeRTMetricsStorage.executedCallbacksAtomic, 1)
            let framesUInt = UInt64(clamping: max(0, frameCount))
            seq_atomic_int64_fetch_add(nativeRTMetricsStorage.totalCallbackFramesAtomic, Int64(bitPattern: framesUInt))

            let framesU32 = UInt32(clamping: max(0, frameCount))
            let curMin = UInt32(bitPattern: seq_atomic_int32_load(nativeRTMetricsStorage.minObservedFramesAtomic))
            if framesU32 < curMin {
                seq_atomic_int32_store_relaxed(
                    nativeRTMetricsStorage.minObservedFramesAtomic,
                    Int32(bitPattern: framesU32)
                )
            }
            let curMax = UInt32(bitPattern: seq_atomic_int32_load(nativeRTMetricsStorage.maxObservedFramesAtomic))
            if framesU32 > curMax {
                seq_atomic_int32_store_relaxed(
                    nativeRTMetricsStorage.maxObservedFramesAtomic,
                    Int32(bitPattern: framesU32)
                )
            }
        }

        seq_atomic_int64_fetch_add(nativeRTMetricsStorage.executionNanosSumAtomic, Int64(bitPattern: elapsedNanos))
        seq_atomic_int64_store_max_bounded(
            nativeRTMetricsStorage.maxExecutionNanosAtomic,
            Int64(bitPattern: elapsedNanos)
        )

        if elapsedNanos < 250_000 {
            seq_atomic_int64_fetch_add(nativeRTMetricsStorage.bucketUnder250usAtomic, 1)
        } else if elapsedNanos < 500_000 {
            seq_atomic_int64_fetch_add(nativeRTMetricsStorage.bucket250To500usAtomic, 1)
        } else if elapsedNanos < 1_000_000 {
            seq_atomic_int64_fetch_add(nativeRTMetricsStorage.bucket500To1000usAtomic, 1)
        } else if elapsedNanos < 2_000_000 {
            seq_atomic_int64_fetch_add(nativeRTMetricsStorage.bucket1000To2000usAtomic, 1)
        } else {
            seq_atomic_int64_fetch_add(nativeRTMetricsStorage.bucketOver2000usAtomic, 1)
        }

        if frameCount > 0 {
            let budgetSeconds = Double(frameCount) / sr
            if budgetSeconds.isFinite, budgetSeconds > 0, budgetSeconds < 3600.0 {
                let budgetNanos = UInt64(budgetSeconds * 1_000_000_000.0)
                if elapsedNanos > budgetNanos {
                    seq_atomic_int64_fetch_add(nativeRTMetricsStorage.budgetOverrunCountAtomic, 1)
                }
            }
        }

        seq_atomic_int32_store_release(nativeRTMetricsStorage.sequenceAtomic, Int32(bitPattern: s &+ 1))
    }

    /// Set all bands at once
    public func setAllBands(_ gains: [Float]) {
        guard gains.allSatisfy(\.isFinite) else { return }
        for (index, gain) in gains.prefix(eqGains.count).enumerated() {
            eqGains[index] = max(-20.0, min(20.0, gain))
        }

        // Rebuild filter chain
        applyCurrentEQGains()
    }

    private func applyCurrentEQGains() {
        if let activeDirectEQ {
            installDirectEQ(activeDirectEQ, retainingRequest: true)
            return
        }
        switch activeEQMode {
        case .tenBand:
            applyFixedBandEQ(
                eqGains,
                preamp: preampGain,
                outputBoost: outputBoostGain,
                calibrationPreamp: calibrationPreampGain
            )
        case .thirtyOneBand:
            applyGraphicEQ31(
                eqGains,
                preamp: preampGain,
                outputBoost: outputBoostGain,
                calibrationPreamp: calibrationPreampGain
            )
        }
    }

    // MARK: - Room Correction

    private var activeRoomNotchFilters: [(frequency: Float, gain: Float, q: Float)] = []
    private var roomABComparison: (id: UUID, filtered: Bool, bypassGain: Float)?

    static func roomABBypassGain(
        notchFilters: [(frequency: Float, gain: Float, q: Float)], sampleRate: Double
    ) -> Float? {
        guard sampleRate.isFinite, sampleRate >= 100, Float(sampleRate).isFinite,
              !notchFilters.isEmpty, notchFilters.count <= 256,
              notchFilters.allSatisfy({
                  $0.frequency.isFinite && $0.frequency > 0 && $0.gain.isFinite && $0.gain <= 0
                      && $0.gain >= -60 && $0.q.isFinite && $0.q > 0
              })
        else { return nil }
        let bands = notchFilters.map {
            ParametricBand(frequency: $0.frequency, gain: $0.gain, q: $0.q, filterType: .peak)
        }
        let coefficients = BiquadResponseCalculator.preparedCoefficients(bands: bands, sampleRate: Float(sampleRate))
        let upper = min(20000, sampleRate * 0.49)
        let logRange = log(upper / 20)
        let pointCount = 4097
        var energy = 0.0
        for index in 0..<pointCount {
            let frequency = 20 * exp(logRange * Double(index) / Double(pointCount - 1))
            let omega = 2 * Double.pi * frequency / sampleRate
            let c1 = cos(omega), s1 = sin(omega), c2 = cos(2 * omega), s2 = sin(2 * omega)
            var power = 1.0
            for c in coefficients {
                let nr = Double(c.b0) + Double(c.b1) * c1 + Double(c.b2) * c2
                let ni = Double(c.b1) * s1 + Double(c.b2) * s2
                let dr = 1 + Double(c.a1) * c1 + Double(c.a2) * c2
                let di = Double(c.a1) * s1 + Double(c.a2) * s2
                let denominator = dr * dr + di * di
                guard denominator.isFinite, denominator > 0 else { return nil }
                power *= (nr * nr + ni * ni) / denominator
            }
            guard power.isFinite, power >= 0 else { return nil }
            energy += min(1, power) * (index == 0 || index == pointCount - 1 ? 0.5 : 1)
        }
        let meanPower = max(Double.leastNonzeroMagnitude, energy / Double(pointCount - 1))
        return Float(max(-60, min(0, 10 * log10(meanPower))))
    }

    func beginRoomABComparison(_ notchFilters: [(frequency: Float, gain: Float, q: Float)]) -> UUID? {
        guard let gain = Self.roomABBypassGain(notchFilters: notchFilters, sampleRate: currentSampleRate)
        else { return nil }
        let id = UUID()
        activeRoomNotchFilters = notchFilters
        roomABComparison = (id, true, gain)
        rebuildRoomFilter(sampleRate: currentSampleRate)
        return id
    }

    func roomABGainMatchOffset(for id: UUID) -> Float? {
        guard roomABComparison?.id == id else { return nil }
        return roomABComparison?.bypassGain
    }

    @discardableResult
    func setRoomABComparisonPhase(_ id: UUID, filtered: Bool) -> Bool {
        guard roomABComparison?.id == id else { return false }
        roomABComparison?.filtered = filtered
        rebuildRoomFilter(sampleRate: currentSampleRate)
        return roomABComparison?.id == id
    }

    func endRoomABComparison(_ id: UUID, restoreFilters: Bool = true) {
        guard let comparison = roomABComparison, comparison.id == id else { return }
        if !restoreFilters, !comparison.filtered { activeRoomNotchFilters = [] }
        roomABComparison = nil
        rebuildRoomFilter(sampleRate: currentSampleRate)
    }

    /// Apply notch filters on top of the current EQ preset (room correction).
    /// Run as an independent filter cascade so active EQ presets are preserved.
    public func applyRoomNotchFilters(_ notchFilters: [(frequency: Float, gain: Float, q: Float)]) {
        roomABComparison = nil
        activeRoomNotchFilters = notchFilters
        guard !notchFilters.isEmpty else {
            clearRoomNotchFilters()
            return
        }

        rebuildRoomFilter(sampleRate: currentSampleRate)
        dlog("🏠 Applied \(notchFilters.count) room correction notch filter(s)", category: .engine)
    }

    /// Clear room correction notch filters (restore previous EQ state).
    public func clearRoomNotchFilters() {
        roomABComparison = nil
        activeRoomNotchFilters = []
        self.roomFilter = nil
        dlog("🏠 Room correction filters cleared", category: .engine)
    }

    func rebuildRoomFilter(sampleRate: Double) {
        guard sampleRate.isFinite, sampleRate > 0, Float(sampleRate).isFinite else { return }
        if roomABComparison != nil {
            guard let gain = Self.roomABBypassGain(notchFilters: activeRoomNotchFilters, sampleRate: sampleRate) else {
                roomABComparison = nil
                rebuildRoomFilter(sampleRate: sampleRate)
                return
            }
            roomABComparison?.bypassGain = gain
        }
        guard !activeRoomNotchFilters.isEmpty else {
            self.roomFilter = nil
            return
        }
        let filtered = roomABComparison?.filtered ?? true
        let bands = filtered ? activeRoomNotchFilters.map { f in
            ParametricBand(frequency: f.frequency, gain: f.gain, q: f.q, filterType: .peak)
        } : []
        let filter = BiquadFilterVDSP(sampleRate: Float(sampleRate))
        filter.configure(
            bands: bands,
            preamp: filtered ? 0 : (roomABComparison?.bypassGain ?? 0),
            outputBoost: 0.0,
            sampleRate: Float(sampleRate)
        )
        self.roomFilter = filter
    }

    fileprivate var pendingNativeRTNominalBufferFrames: UInt32?

    func setPendingNativeRTNominalBufferFrames(_ frames: UInt32) {
        guard frames > 0, frames <= 16384 else { return }
        pendingNativeRTNominalBufferFrames = frames
    }

    func setNativeRTNominalBufferFrames(_ frames: UInt32) {
        guard frames > 0, frames <= 16384 else { return }
        nativeRTMetricsStorage.updateNominalFrames(frames)
    }

    func invalidateNativeRTMetrics(reason: String, nominal: UInt32 = 0, running: UInt32 = 0) {
        nativeRTMetricsStorage.invalidateEpoch()
        var details: [String: String] = ["reason": reason]
        if nominal > 0 { details["nominal"] = "\(nominal)" }
        if running > 0 { details["running"] = "\(running)" }
        DiagnosticEventStore.shared.record("engine.nativeRTMetrics.invalidated", details: details)
    }

    func prepareProcessTap(
        sampleRate: Double,
        outputDeviceID: AudioDeviceID,
        bufferFrames: UInt32,
        nominalBufferFrames: UInt32? = nil
    ) {
        seq_atomic_int64_store_release(diagnosticLastInputSignal, 0)
        seq_atomic_int64_store_release(diagnosticLastOutputSignal, 0)
        seq_atomic_int64_store_release(diagnosticNativeCallbacks, 0)
        seq_atomic_int64_store_release(diagnosticLastNativeCallback, 0)
        seq_atomic_int64_store_release(diagnosticNativeOutputCallbacks, 0)
        callbackWindow?.reset()
        currentSampleRate = sampleRate
        rebuildActiveEQFilter(sampleRate: sampleRate)
        rebuildRoomFilter(sampleRate: sampleRate)
        channelCount = 2
        inputDeviceID = 0
        self.outputDeviceID = outputDeviceID
        allocatedFrameCapacity = min(max(bufferFrames, 1), 4096)
        isSetupComplete = true

        let actualNominal = nominalBufferFrames ?? pendingNativeRTNominalBufferFrames ??
            (bufferFrames > 0 ? bufferFrames : nil)
        pendingNativeRTNominalBufferFrames = nil
        if let actualNominal, actualNominal > 0 {
            nativeRTMetricsStorage.startEpoch(sampleRate: sampleRate, nominalFrames: actualNominal)
        } else {
            nativeRTMetricsStorage.invalidateEpoch()
        }
        let rtEnabled = UserDefaults.standard.bool(forKey: "enableRTDiagnostics")
        seq_atomic_int32_store_release(nativeRTMetricsStorage.rtMetricsEnabledAtomic, rtEnabled ? 1 : 0)
        if rtEnabled {
            startNativeRTMetricsTimer()
        } else {
            stopNativeRTMetricsTimer()
        }
    }

    func markProcessTapStarted() {
        isRunning = true
        DiagnosticEventStore.shared.record("engine.start.succeeded", details: ["backend": "native"])
    }

    var rawNativeCallbackCount: Int64 {
        seq_atomic_int64_load_acquire(diagnosticNativeCallbacks)
    }

    func recordNativeRTMetrics(to store: DiagnosticEventStore = .shared) {
        let rawCallbacks = seq_atomic_int64_load_acquire(diagnosticNativeCallbacks)
        guard let snap = nativeRTMetricsStorage.snapshot() else {
            store.record("engine.nativeRTMetrics", details: [
                "version": "1",
                "status": "invalid",
                "epoch": "0",
                "epochValid": "false",
                "enabled": "\(isNativeRTMetricsEnabled)",
                "sampleRateHz": "0",
                "nominalFrames": "0",
                "ioProcInvocations": "\(rawCallbacks)",
                "callbacks": "{\"executed\":0,\"earlyReturns\":0,\"totalFrames\":0}",
                "execution": "{\"sumNanos\":0,\"maxNanos\":0}",
                "anomalies": "{\"budgetOverruns\":0,\"cadenceGaps\":0,\"maxCadenceNanos\":0}",
                "frameBounds": "{\"min\":0,\"max\":0}",
                "histogram": "{\"under250us\":0,\"250To500us\":0,\"500To1000us\":0,\"1000To2000us\":0,\"over2000us\":0}"
            ], kind: .telemetry)
            return
        }
        store.record("engine.nativeRTMetrics", details: [
            "version": "1",
            "status": snap.isValid ? "valid" : "invalid",
            "epoch": "\(snap.epoch)",
            "epochValid": "\(snap.isValid)",
            "enabled": "\(isNativeRTMetricsEnabled)",
            "sampleRateHz": String(format: "%.0f", snap.sampleRate),
            "nominalFrames": "\(snap.nominalBufferFrames)",
            "ioProcInvocations": "\(rawCallbacks)",
            "callbacks": "{\"executed\":\(snap.executedCallbacks),\"earlyReturns\":\(snap.earlyReturnCallbacks),\"totalFrames\":\(snap.totalCallbackFrames)}",
            "execution": "{\"sumNanos\":\(snap.executionNanosSum),\"maxNanos\":\(snap.maxExecutionNanosSinceEpoch)}",
            "anomalies": "{\"budgetOverruns\":\(snap.budgetOverrunCount),\"cadenceGaps\":\(snap.cadenceGapCount),\"maxCadenceNanos\":\(snap.maxCadenceNanosSinceEpoch)}",
            "frameBounds": "{\"min\":\(snap.minObservedFrames),\"max\":\(snap.maxObservedFrames)}",
            "histogram": "{\"under250us\":\(snap.bucketUnder250us),\"250To500us\":\(snap.bucket250To500us),\"500To1000us\":\(snap.bucket500To1000us),\"1000To2000us\":\(snap.bucket1000To2000us),\"over2000us\":\(snap.bucketOver2000us)}"
        ], kind: .telemetry)
    }

    private func startNativeRTMetricsTimer() {
        nativeRTMetricsTimer?.cancel()
        let t = DispatchSource.makeTimerSource(queue: .main)
        t.schedule(deadline: .now() + 30.0, repeating: 30.0)
        t.setEventHandler { [weak self] in
            self?.recordNativeRTMetrics(to: .shared)
        }
        t.resume()
        nativeRTMetricsTimer = t
    }

    private func stopNativeRTMetricsTimer() {
        nativeRTMetricsTimer?.cancel()
        nativeRTMetricsTimer = nil
    }

    @inline(__always)
    func generateProcessTapTestToneIfNeeded(
        left: UnsafeMutablePointer<Float>,
        right: UnsafeMutablePointer<Float>,
        frameCount: Int
    ) {
        guard seq_atomic_int32_load(testToneEnabledAtomic) != 0 else { return }
        let command = UInt64(bitPattern: seq_atomic_int64_load_acquire(testToneCommandAtomic))
        let resetGeneration = UInt32(truncatingIfNeeded: command >> 32)
        if processTapTestToneResetGeneration != resetGeneration {
            processTapTestTonePhase = 0
            processTapTestToneResetGeneration = resetGeneration
        }
        let frequency = Float(bitPattern: UInt32(truncatingIfNeeded: command))
        let twoPi = Float.pi * 2
        let increment = twoPi * frequency / Float(currentSampleRate)
        var phase = processTapTestTonePhase
        for index in 0..<frameCount {
            left[index] = sinf(phase) * 0.2
            phase += increment
            if phase > twoPi { phase -= twoPi }
        }
        memcpy(right, left, frameCount * MemoryLayout<Float>.size)
        processTapTestTonePhase = phase
    }

    @inline(__always)
    func processStereoInPlace(
        left: UnsafeMutablePointer<Float>,
        right: UnsafeMutablePointer<Float>,
        frameCount: Int,
        isBlackHoleTestTone: Bool = false
    ) {
        let meterTick = peakMeter.shouldSample(frameCount: frameCount)
        if meterTick {
            peakMeter.sampleInput(
                bufferL: left,
                bufferR: right,
                frameCount: frameCount,
                channelCount: 2
            )
            if !isBlackHoleTestTone, peakMeter.rtInputPeak > 0.0001 {
                seq_atomic_int64_store_release(diagnosticLastInputSignal, Int64(bitPattern: mach_absolute_time()))
            }
        }

        if seq_atomic_int32_load(isEnabledAtomic) != 0 {
            beginVDSPFilterRead()
            if let vdsp = currentVDSPFilter() {
                peakMeter.recordLimiterGain(vdsp.processStereo(left, right, frameCount: frameCount))
            }
            endVDSPFilterRead()

            beginRoomFilterRead()
            if let room = currentRoomFilter() {
                peakMeter.recordLimiterGain(room.processStereo(left, right, frameCount: frameCount))
            }
            endRoomFilterRead()
        }

        if meterTick {
            peakMeter.sampleOutput(
                bufferL: left,
                bufferR: right,
                frameCount: frameCount,
                channelCount: 2
            )
            if peakMeter.rtOutputPeak > 0.0001 {
                if !isBlackHoleTestTone {
                    seq_atomic_int64_store_release(diagnosticLastOutputSignal, Int64(bitPattern: mach_absolute_time()))
                }
                if seq_atomic_int32_load(testToneEnabledAtomic) != 0 {
                    seq_atomic_int64_store_release(diagnosticTestToneOutputSeen, 1)
                }
            }
        }

        visualizerCounter += frameCount
        if visualizerCounter >= visualizerInterval {
            visualizerCounter = 0
            beginVisualizerCallbackRead()
            if let box = currentVisualizerCallback() {
                box.callback(left, right, frameCount)
            }
            endVisualizerCallbackRead()
        }
    }
}

private final class AudioCallbackWindow: @unchecked Sendable {
    private struct Sample {
        let time: TimeInterval
        let input: Int64
        let output: Int64
        let native: Int64
    }

    private let queue = DispatchQueue(label: "SystemEQ.diagnostics.callbackWindow")
    private let input: UnsafeMutablePointer<SEQAtomicInt64>
    private let output: UnsafeMutablePointer<SEQAtomicInt64>
    private let native: UnsafeMutablePointer<SEQAtomicInt64>
    private var samples: [Sample] = []
    private var timer: DispatchSourceTimer?

    init(
        input: UnsafeMutablePointer<SEQAtomicInt64>,
        output: UnsafeMutablePointer<SEQAtomicInt64>,
        native: UnsafeMutablePointer<SEQAtomicInt64>
    ) {
        self.input = input
        self.output = output
        self.native = native
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 1, repeating: 1)
        timer.setEventHandler { [weak self] in self?.sample() }
        self.timer = timer
        timer.resume()
    }

    deinit {
        timer?.cancel()
    }

    func reset() {
        queue.sync {
            samples = [Sample(time: ProcessInfo.processInfo.systemUptime, input: 0, output: 0, native: 0)]
        }
    }

    func recentCounts() -> (input: Int64, output: Int64, native: Int64) {
        queue.sync {
            sample()
            guard let first = samples.first, let last = samples.last else { return (0, 0, 0) }
            return (
                max(0, last.input - first.input),
                max(0, last.output - first.output),
                max(0, last.native - first.native)
            )
        }
    }

    private func sample() {
        let now = ProcessInfo.processInfo.systemUptime
        samples.append(Sample(
            time: now,
            input: seq_atomic_int64_load_acquire(input),
            output: seq_atomic_int64_load_acquire(output),
            native: seq_atomic_int64_load_acquire(native)
        ))
        samples.removeAll { now - $0.time > 61 }
    }
}

// MARK: - Render Callback

nonisolated enum CoreAudioOutput {
    static func provideFallback(
        buffers: UnsafeMutableAudioBufferListPointer, capacity: Int,
        left: UnsafeMutablePointer<Float>?, right: UnsafeMutablePointer<Float>?
    ) -> OSStatus {
        guard capacity > 0, capacity <= Int(UInt32.max) / (2 * MemoryLayout<Float>.stride) else {
            return kAudioUnitErr_TooManyFramesToProcess
        }
        for index in buffers.indices where buffers[index].mData == nil {
            let channels = Int(buffers[index].mNumberChannels)
            let pointer: UnsafeMutablePointer<Float>?
            if buffers.count == 1, channels == 1 || channels == 2 {
                pointer = left
            } else if buffers.count == 2, channels == 1 {
                pointer = index == 0 ? left : right
            } else {
                return kAudioUnitErr_FormatNotSupported
            }
            guard let pointer else { return kAudio_ParamError }
            buffers[index].mData = UnsafeMutableRawPointer(pointer)
            buffers[index].mDataByteSize = UInt32(capacity * channels * MemoryLayout<Float>.stride)
        }
        return noErr
    }

    static func render(
        ring: SPSCRingBuffer,
        buffers: UnsafeMutableAudioBufferListPointer,
        frames: Int,
        capacity: Int,
        targetFill: Int,
        scratchLeft: UnsafeMutablePointer<Float>?,
        scratchRight: UnsafeMutablePointer<Float>?,
        ceiling: Float = 1.0
    ) -> OSStatus {
        guard frames >= 0, frames <= capacity else { return kAudioUnitErr_TooManyFramesToProcess }
        guard frames > 0 else { return noErr }
        guard ceiling.isFinite, ceiling > 0 else { return kAudio_ParamError }
        let stride = MemoryLayout<Float>.stride
        var low = -ceiling
        var high = ceiling
        if buffers.count == 1 {
            let channels = Int(buffers[0].mNumberChannels)
            guard channels == 1 || channels == 2 else { return kAudioUnitErr_FormatNotSupported }
            guard frames <= Int(buffers[0].mDataByteSize) / stride / channels,
                  let output = buffers[0].mData?.assumingMemoryBound(to: Float.self)
            else { return kAudio_ParamError }
            if channels == 2 {
                ring.readInterleavedResampled(outPtr: output, framesRequested: frames, targetFillFrames: targetFill)
                let totalCount = frames * 2
                for index in 0..<totalCount where !output[index].isFinite {
                    output[index] = 0
                }
                vDSP_vclip(output, 1, &low, &high, output, 1, vDSP_Length(totalCount))
            } else {
                guard let scratchLeft, let scratchRight else { return kAudio_ParamError }
                ring.readNonInterleavedResampled(
                    outL: scratchLeft, outR: scratchRight, framesRequested: frames, targetFillFrames: targetFill
                )
                for index in 0..<frames {
                    let mixed = scratchLeft[index] * 0.5 + scratchRight[index] * 0.5
                    output[index] = mixed.isFinite ? mixed : 0.0
                }
                vDSP_vclip(output, 1, &low, &high, output, 1, vDSP_Length(frames))
            }
            buffers[0].mDataByteSize = UInt32(frames * channels * stride)
        } else if buffers.count == 2 {
            guard buffers[0].mNumberChannels == 1, buffers[1].mNumberChannels == 1 else {
                return kAudioUnitErr_FormatNotSupported
            }
            guard frames <= Int(buffers[0].mDataByteSize) / stride,
                  frames <= Int(buffers[1].mDataByteSize) / stride,
                  let left = buffers[0].mData?.assumingMemoryBound(to: Float.self),
                  let right = buffers[1].mData?.assumingMemoryBound(to: Float.self)
            else { return kAudio_ParamError }
            ring.readNonInterleavedResampled(
                outL: left,
                outR: right,
                framesRequested: frames,
                targetFillFrames: targetFill
            )
            for index in 0..<frames {
                if !left[index].isFinite { left[index] = 0 }
                if !right[index].isFinite { right[index] = 0 }
            }
            vDSP_vclip(left, 1, &low, &high, left, 1, vDSP_Length(frames))
            vDSP_vclip(right, 1, &low, &high, right, 1, vDSP_Length(frames))
            buffers[0].mDataByteSize = UInt32(frames * stride)
            buffers[1].mDataByteSize = UInt32(frames * stride)
        } else {
            return kAudioUnitErr_FormatNotSupported
        }
        return noErr
    }

    static func peak(buffers: UnsafeMutableAudioBufferListPointer, frames: Int) -> Float {
        guard frames > 0 else { return 0 }
        var peak: Float = 0
        for buffer in buffers {
            let channels = Int(buffer.mNumberChannels)
            guard channels > 0, let pointer = buffer.mData?.assumingMemoryBound(to: Float.self) else { continue }
            let available = Int(buffer.mDataByteSize) / MemoryLayout<Float>.stride
            let count = min(frames, available / channels) * channels
            guard count > 0 else { continue }
            var bufferPeak: Float = 0
            vDSP_maxmgv(pointer, 1, &bufferPeak, vDSP_Length(count))
            peak = max(peak, bufferPeak)
        }
        return peak
    }
}

private func renderCallbackFunction(
    inRefCon: UnsafeMutableRawPointer,
    ioActionFlags: UnsafeMutablePointer<AudioUnitRenderActionFlags>,
    inTimeStamp: UnsafePointer<AudioTimeStamp>,
    inBusNumber: UInt32,
    inNumberFrames: UInt32,
    ioData: UnsafeMutablePointer<AudioBufferList>?
) -> OSStatus {
    // Get reference to CoreAudioEngine
    let engine = Unmanaged<CoreAudioEngine>.fromOpaque(inRefCon).takeUnretainedValue()

    // One-shot real-time priority promotion for the output render thread.
    if !engine.didPromoteOutputThread, inNumberFrames > 0, inNumberFrames <= engine.allocatedFrameCapacity {
        engine.didPromoteOutputThread = true
        let period = Double(inNumberFrames) / engine.currentSampleRate
        let status = RealtimeThread.promoteCurrentThread(
            timebase: engine.preparedTimebase,
            periodSec: period,
            computationSec: period * 0.5,
            constraintSec: period * 0.85
        )
        seq_atomic_int64_store_release(engine.outputPromotionStatusAtomic, Int64(status))
    }

    // Ensure ioData buffers have valid memory (fallback to preallocated buffers)
    if let ioData {
        let out = UnsafeMutableAudioBufferListPointer(ioData)
        let status = CoreAudioOutput.provideFallback(
            buffers: out, capacity: Int(engine.allocatedFrameCapacity),
            left: engine.outputScratchLeft, right: engine.outputScratchRight
        )
        guard status == noErr else { return status }
    }

    // Diagnostics about output buffers and callback cadence
    engine.renderFramesAccum &+= 1
    seq_atomic_int64_fetch_add(engine.diagnosticOutputCallbacks, 1)
    seq_atomic_int64_store_release(engine.diagnosticLastOutputCallback, Int64(bitPattern: mach_absolute_time()))
    // ⚡ No logging in render callback — real-time safety.

    // Note: test tone now generated in input callback and passes through ring buffer

    // RING READ: consume audio frames from ring buffer and feed to output
    guard let ioData else { return noErr }
    let outputBuffers = UnsafeMutableAudioBufferListPointer(ioData)
    let framesRequested = Int(inNumberFrames)
    // 🔧 Fallback-буфери з outputABL мають ємність allocatedFrameCapacity — не писати більше
    guard inNumberFrames <= engine.allocatedFrameCapacity else {
        return kAudioUnitErr_TooManyFramesToProcess
    }

    let ceiling = Float(bitPattern: UInt32(bitPattern: seq_atomic_int32_load(engine.activeCeilingAtomic)))
    let status = CoreAudioOutput.render(
        ring: engine.ringBuffer,
        buffers: outputBuffers,
        frames: framesRequested,
        capacity: Int(engine.allocatedFrameCapacity),
        targetFill: engine.ringTargetFillFrames,
        scratchLeft: engine.outputScratchLeft,
        scratchRight: engine.outputScratchRight,
        ceiling: ceiling
    )
    guard status == noErr else { return status }
    if seq_atomic_int32_load(engine.testToneEnabledAtomic) != 0,
       seq_atomic_int64_load_acquire(engine.diagnosticTestToneOutputSeen) != 0 {
        let peak = CoreAudioOutput.peak(buffers: outputBuffers, frames: framesRequested)
        if peak > 0.0001 {
            seq_atomic_int64_store_release(engine.diagnosticTestToneDeviceBufferSeen, 1)
        }
    }
    return noErr
}

#if DEBUG
    @inline(__always)
    private func machNanosSince(_ start: UInt64) -> UInt64 {
        let end = mach_absolute_time()
        let tb = CoreAudioEngine.machTimebase
        return (end &- start) &* UInt64(tb.numer) / UInt64(tb.denom)
    }
#endif

private func inputCaptureCallbackFunction(
    inRefCon: UnsafeMutableRawPointer,
    ioActionFlags: UnsafeMutablePointer<AudioUnitRenderActionFlags>,
    inTimeStamp: UnsafePointer<AudioTimeStamp>,
    inBusNumber: UInt32,
    inNumberFrames: UInt32,
    ioData: UnsafeMutablePointer<AudioBufferList>?
) -> OSStatus {
    #if DEBUG
        let diagStart = mach_absolute_time()
    #endif

    let engine = Unmanaged<CoreAudioEngine>.fromOpaque(inRefCon).takeUnretainedValue()
    engine.inputCallbackCounter &+= 1
    seq_atomic_int64_fetch_add(engine.diagnosticInputCallbacks, 1)
    seq_atomic_int64_store_release(engine.diagnosticLastInputCallback, Int64(bitPattern: mach_absolute_time()))
    engine.lastInputBufferFrames = inNumberFrames

    // One-shot real-time priority promotion for the input capture thread.
    if !engine.didPromoteInputThread, inNumberFrames > 0, inNumberFrames <= engine.allocatedFrameCapacity {
        engine.didPromoteInputThread = true
        let period = Double(inNumberFrames) / engine.currentSampleRate
        let status = RealtimeThread.promoteCurrentThread(
            timebase: engine.preparedTimebase,
            periodSec: period,
            computationSec: period * 0.5,
            constraintSec: period * 0.85
        )
        seq_atomic_int64_store_release(engine.inputPromotionStatusAtomic, Int64(status))
    }
    let tsIn = inTimeStamp.pointee

    // Prepare scratch input ABL (deinterleaved)
    guard let iu = engine.inputUnit,
          let inputBufferList = engine.inputBufferList else { return kAudioUnitErr_Uninitialized }
    let bytesPerFrame: UInt32 = 4
    let frames = Int(inNumberFrames)
    // 🔧 Пристрій, що порушує MaximumFramesPerSlice, не має писати за межі преалокованих буферів
    guard inNumberFrames > 0, inNumberFrames <= engine.allocatedFrameCapacity else {
        return kAudioUnitErr_TooManyFramesToProcess
    }
    let bufferSize = inNumberFrames * bytesPerFrame
    let inABL = UnsafeMutableAudioBufferListPointer(inputBufferList)
    for i in 0..<Int(engine.channelCount) {
        inABL[i].mDataByteSize = bufferSize
    }

    // If test tone enabled, synthesize into inABL and bypass AudioUnitRender
    let isTestTone = seq_atomic_int32_load(engine.testToneEnabledAtomic) != 0
    if isTestTone {
        let sr = Float(engine.currentSampleRate)
        let twoPi = Float.pi * 2.0
        let command = UInt64(bitPattern: seq_atomic_int64_load_acquire(engine.testToneCommandAtomic))
        let resetGeneration = UInt32(truncatingIfNeeded: command >> 32)
        if engine.blackHoleTestToneResetGeneration != resetGeneration {
            engine.blackHoleTestTonePhase = 0
            engine.blackHoleTestToneResetGeneration = resetGeneration
        }
        let freq = Float(bitPattern: UInt32(truncatingIfNeeded: command))
        var phase = engine.blackHoleTestTonePhase
        let inc = twoPi * freq / sr
        if let lPtr = inABL[0].mData?.assumingMemoryBound(to: Float.self) {
            for i in 0..<frames {
                let s = sinf(phase) * 0.2; lPtr[i] = s; phase += inc; if phase > twoPi { phase -= twoPi }
            }
            if engine.channelCount > 1, let rPtr = inABL[1].mData?.assumingMemoryBound(to: Float.self) {
                memcpy(rPtr, lPtr, frames * MemoryLayout<Float>.size)
            }
        }
        engine.blackHoleTestTonePhase = phase
    } else {
        // Pull from virtual audio input into inABL
        var ts = tsIn // safe to pass input timeline timestamp
        let status = AudioUnitRender(iu, ioActionFlags, &ts, 1, inNumberFrames, inputBufferList)
        if status != noErr {
            seq_atomic_int64_store_release(engine.diagnosticLastBlackHoleReadError, Int64(status))
            return status
        }
    }
    if let inL = inABL[0].mData?.assumingMemoryBound(to: Float.self) {
        let inR = engine.channelCount > 1
            ? inABL[1].mData?.assumingMemoryBound(to: Float.self)
            : inL
        if let inR {
            engine.processStereoInPlace(left: inL, right: inR, frameCount: frames, isBlackHoleTestTone: isTestTone)
        }
    }

    // Write to ring buffer (deinterleaved) — delegated to SPSCRingBuffer
    if let inL = inABL[0].mData?.assumingMemoryBound(to: Float.self) {
        let inR = engine.channelCount > 1 ? inABL[1].mData?.assumingMemoryBound(to: Float.self) : nil
        engine.ringBuffer.write(inL: inL, inR: inR, frameCount: frames)
    }
    #if DEBUG
        let nanos = machNanosSince(diagStart)
        if nanos > engine.maxInputCallbackNanos { engine.maxInputCallbackNanos = nanos }
        engine.sumInputCallbackNanos &+= nanos
        engine.countInputCallbacks &+= 1
    #endif

    return noErr
}
