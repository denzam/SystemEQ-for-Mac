//
//  AudioRouter.swift
//  SystemEQ for Mac
//
//  Audio Device Management and Routing
//  Handles device enumeration, BlackHole setup, and system audio routing
//

import AppKit
import AVFoundation
import Combine
import CoreAudio
import Foundation
import SwiftUI

// MARK: - Audio Device

public struct AudioDevice: Identifiable, Equatable {
    public let id: AudioDeviceID
    public let name: String
    public let uid: String
    public let isInput: Bool
    public let isOutput: Bool

    public init(id: AudioDeviceID, name: String, uid: String, isInput: Bool, isOutput: Bool) {
        self.id = id
        self.name = name
        self.uid = uid
        self.isInput = isInput
        self.isOutput = isOutput
    }

    nonisolated static func isInternalNativeDevice(uid: String) -> Bool {
        uid.hasPrefix("com.denzam.SystemEQ.native.")
    }

    nonisolated var canBeProcessedOutput: Bool {
        isOutput && id != kAudioObjectUnknown && !uid.isEmpty &&
            !Self.isInternalNativeDevice(uid: uid) &&
            !name.lowercased().contains(AppConstants.DeviceNames.blackHoleLowercase) &&
            !uid.lowercased().contains(AppConstants.DeviceNames.blackHoleLowercase)
    }
}

enum AudioOutputSelectionPolicy {
    nonisolated static func bestAvailable(in devices: [AudioDevice]) -> AudioDevice? {
        let eligible = devices.filter(\.canBeProcessedOutput)
        for priority in AppConstants.DeviceNames.priorityDevices {
            if let device = eligible.first(where: { $0.name.lowercased().contains(priority) }) {
                return device
            }
        }
        return eligible.first(where: {
            $0.name.lowercased().contains("usb") || $0.uid.lowercased().contains("usb")
        }) ?? eligible.first
    }

    nonisolated static func preferred(
        in devices: [AudioDevice], preferredUID: String?, selectedUID: String?, activeUID: String?
    ) -> AudioDevice? {
        for uid in [preferredUID, selectedUID, activeUID].compactMap(\.self) {
            if let device = devices.first(where: { $0.uid == uid && $0.canBeProcessedOutput }) {
                return device
            }
        }
        return bestAvailable(in: devices)
    }
}

struct BackendVolumeHandoff {
    let outputUID: String
    let volume: NativeVolumeState?
    var preparedVirtualOutput: (id: AudioDeviceID, volume: OutputVolumeState)?
    var isLevelFromDecibels: Bool = false

    func volume(for outputUID: String) -> NativeVolumeState? {
        self.outputUID == outputUID ? volume : nil
    }

    static func resolveRetryHandoff(
        outputUID: String,
        liveVirtual: OutputVolumeState?,
        heldVirtual: OutputVolumeState?,
        prior: BackendVolumeHandoff?,
        readDecibelVolume: () -> NativeVolumeState?
    ) -> BackendVolumeHandoff? {
        let priorVolume = prior?.volume(for: outputUID)
        let mergedMute = liveVirtual?.isMuted ?? heldVirtual?.isMuted ?? priorVolume?.isMuted ?? false
        let mergedScalar = liveVirtual?.scalar ?? heldVirtual?.scalar
        if mergedScalar == 0 {
            return BackendVolumeHandoff(
                outputUID: outputUID,
                volume: NativeVolumeState(level: 0, isMuted: mergedMute),
                isLevelFromDecibels: true
            )
        }
        if let decibelVolume = readDecibelVolume() {
            return BackendVolumeHandoff(
                outputUID: outputUID,
                volume: NativeVolumeState(level: decibelVolume.level, isMuted: mergedMute),
                isLevelFromDecibels: true
            )
        }
        if let priorVolume, prior?.isLevelFromDecibels == true {
            return BackendVolumeHandoff(
                outputUID: outputUID,
                volume: NativeVolumeState(level: priorVolume.level, isMuted: mergedMute),
                isLevelFromDecibels: true
            )
        }
        if mergedMute {
            let fallbackLevel = mergedScalar ?? priorVolume?.level ?? 0
            return BackendVolumeHandoff(
                outputUID: outputUID,
                volume: NativeVolumeState(level: fallbackLevel, isMuted: true),
                isLevelFromDecibels: false
            )
        }
        return nil
    }
}

struct OutputVolumeState: Equatable, Sendable {
    let scalar: Float
    let isMuted: Bool?

    nonisolated init?(scalar: Float, isMuted: Bool?) {
        guard scalar.isFinite else { return nil }
        self.scalar = min(max(scalar, 0), 1)
        self.isMuted = isMuted
    }
}

@MainActor
final class RoutingWakeRecovery {
    private var task: Task<Void, Never>?
    private var generation: UInt64 = 0
    private(set) var shouldResume = false

    var isPending: Bool {
        task != nil
    }

    var isSuspended: Bool {
        shouldResume || isPending
    }

    func cancel() {
        generation &+= 1
        task?.cancel()
        task = nil
        shouldResume = false
    }

    func suspend(isActive: Bool) -> Bool {
        guard isActive || isPending || shouldResume else { return false }
        cancel()
        shouldResume = true
        return true
    }

    @discardableResult
    func resume(
        wait: @escaping @MainActor () async throws -> Void,
        refresh: @escaping @MainActor () async -> Void,
        restart: @escaping @MainActor () -> Void
    ) -> Task<Void, Never>? {
        guard shouldResume else { return nil }
        cancel()
        let expectedGeneration = generation
        let pending = Task { @MainActor [weak self] in
            defer {
                if self?.generation == expectedGeneration { self?.task = nil }
            }
            do { try await wait() } catch { return }
            guard let self, self.generation == expectedGeneration, !Task.isCancelled else { return }
            await refresh()
            guard self.generation == expectedGeneration, !Task.isCancelled else { return }
            self.task = nil
            restart()
        }
        task = pending
        return pending
    }
}

enum RoutingRequestReason: String, CaseIterable {
    case request
    case backendPreferenceChanged
    case bufferPreferenceChanged
    case outputSelected
    case sampleRateChanged
    case systemOutputChanged
    case preferredOutputReturned
    case outputDisconnected
    case deviceRecovery
    case wake
}

enum NativeBufferChangePolicy {
    static func shouldRestartNative(
        isRoutingOwned: Bool,
        activeBackend: ActiveAudioRoutingBackend,
        backendPreference: AudioRoutingBackendPreference,
        isMetadataRetryPending: Bool,
        isWakeSuspended: Bool
    ) -> Bool {
        guard !isWakeSuspended else { return false }
        if isRoutingOwned, activeBackend == .native {
            return true
        }
        return isMetadataRetryPending && activeBackend != .blackHole && backendPreference != .blackHole
    }
}

enum OutputVolumeTransfer {
    static func transfer(
        from source: AudioDeviceID,
        to destination: AudioDeviceID,
        read: (AudioDeviceID) -> OutputVolumeState?,
        write: (OutputVolumeState, AudioDeviceID) -> Bool,
        fallback: OutputVolumeState? = nil
    ) -> Bool {
        guard source != destination, let state = read(source) ?? fallback else { return false }
        return write(state, destination)
    }
}

enum OutputVolumeFallbackRestore {
    static func restore(
        deviceID: AudioDeviceID,
        virtualID: AudioDeviceID?,
        fallback: OutputVolumeState?,
        transfer: (AudioDeviceID, AudioDeviceID) -> Bool,
        read: (AudioDeviceID) -> OutputVolumeState?,
        write: (OutputVolumeState, OutputVolumeState?, AudioDeviceID) -> Bool
    ) -> Bool {
        if let virtualID, transfer(virtualID, deviceID) {
            return true
        }
        guard let fallback else { return false }
        return write(fallback, read(deviceID), deviceID)
    }
}

enum DefaultOutputVerificationPolicy {
    nonisolated static func shouldVerify(requestGeneration: UInt64, currentGeneration: UInt64) -> Bool {
        requestGeneration == currentGeneration
    }

    nonisolated static func shouldRecoverStuckVirtualOutput(
        activeBackend: ActiveAudioRoutingBackend,
        activeOutputUID: String?,
        targetUID: String,
        observedSystemOutputID: AudioDeviceID,
        virtualOutputID: AudioDeviceID?
    ) -> Bool {
        guard activeBackend == .native,
              activeOutputUID == targetUID,
              let virtualOutputID else {
            return false
        }
        return observedSystemOutputID == virtualOutputID
    }

    nonisolated static func shouldAbortUnroutedBlackHole(
        activeBackend: ActiveAudioRoutingBackend,
        activeInputUID: String?,
        targetUID: String,
        observedSystemOutputID: AudioDeviceID?,
        virtualOutputID: AudioDeviceID?,
        targetDeviceID: AudioDeviceID? = nil
    ) -> Bool {
        guard activeBackend == .blackHole,
              activeInputUID == targetUID,
              let expectedID = virtualOutputID ?? targetDeviceID else {
            return false
        }
        guard let observedSystemOutputID else { return true }
        return observedSystemOutputID != expectedID
    }
}

enum DefaultOutputChangeAction: Equatable {
    case ignore
    case switchOutput(updatePreferredOutput: Bool, reason: RoutingRequestReason)
}

enum DefaultOutputChangePolicy {
    nonisolated static func action(
        activeBackend: ActiveAudioRoutingBackend,
        systemOutput: AudioDevice?,
        outputDevices: [AudioDevice],
        activeOutputUID: String?,
        preferredOutputUID: String?,
        engineOutputDeviceID: AudioDeviceID
    ) -> DefaultOutputChangeAction {
        guard let systemOutput, systemOutput.canBeProcessedOutput else {
            return .ignore
        }

        if activeBackend == .native,
           activeOutputUID == systemOutput.uid,
           engineOutputDeviceID == systemOutput.id {
            return .ignore
        }

        guard activeBackend == .native else {
            return .switchOutput(updatePreferredOutput: true, reason: .systemOutputChanged)
        }

        let activeDevice = activeOutputUID.flatMap { uid in
            outputDevices.first(where: { $0.uid == uid })
        }
        let activeOutputPresent = activeDevice != nil
        let activeOutputStable = activeDevice?.id == engineOutputDeviceID
        let preferredOutputPresent = preferredOutputUID == nil ||
            outputDevices.contains(where: { $0.uid == preferredOutputUID })

        return .switchOutput(
            updatePreferredOutput: activeOutputStable && preferredOutputPresent,
            reason: activeOutputPresent ? .systemOutputChanged : .outputDisconnected
        )
    }
}

enum NativeTopologyChangeAction: Equatable {
    case none
    case restart(reason: RoutingRequestReason)
    case stopRouting
}

enum NativeTopologyChangePolicy {
    nonisolated static func action(
        outputDevices: [AudioDevice],
        activeOutputUID: String?,
        preferredOutputUID: String?,
        engineIsRunning: Bool,
        engineOutputDeviceID: AudioDeviceID
    ) -> NativeTopologyChangeAction {
        guard let outputUID = activeOutputUID else { return .none }
        if let wantedUID = preferredOutputUID,
           wantedUID != outputUID,
           outputDevices.contains(where: { $0.uid == wantedUID && $0.canBeProcessedOutput }) {
            return .restart(reason: .preferredOutputReturned)
        }
        guard let output = outputDevices.first(where: { $0.uid == outputUID }) else {
            guard AudioOutputSelectionPolicy.bestAvailable(in: outputDevices) != nil else {
                return .stopRouting
            }
            return .restart(reason: .outputDisconnected)
        }
        if !engineIsRunning || engineOutputDeviceID != output.id {
            return .restart(reason: .deviceRecovery)
        }
        return .none
    }
}

enum NativeRoutingFailureRecovery {
    case none
    case restore(AudioDevice)
    case recoverPhysicalOutput
}

enum NativeRoutingFailureRecoveryPolicy {
    nonisolated static func recovery(
        previous: AudioDevice?,
        attempted: AudioDevice,
        previousWasVirtual: Bool
    ) -> NativeRoutingFailureRecovery {
        guard let previous else { return .none }
        if previousWasVirtual { return .recoverPhysicalOutput }
        guard previous.id != attempted.id else { return .none }
        return .restore(previous)
    }
}

enum BlackHoleGainStaging {
    private static let unityState = OutputVolumeState(scalar: 1, isMuted: false)

    static func prepareVirtualOutput(
        physicalDevice: AudioDeviceID,
        virtualDevice: AudioDeviceID,
        preserving preservedVolume: OutputVolumeState? = nil,
        read: (AudioDeviceID) -> OutputVolumeState?,
        hasVolumeControl: ((AudioDeviceID) -> Bool)? = nil,
        write: (OutputVolumeState, AudioDeviceID) -> Bool
    ) -> Bool {
        guard physicalDevice != virtualDevice else { return false }
        let expected: OutputVolumeState?
        if let preservedVolume {
            expected = preservedVolume
        } else if let physicalVolume = read(physicalDevice) {
            expected = physicalVolume
        } else if hasVolumeControl?(physicalDevice) == true {
            return false
        } else {
            expected = unityState
        }
        guard let expected else { return false }
        guard write(expected, virtualDevice), let observed = read(virtualDevice) else { return false }
        return matches(observed, expected: expected)
    }

    static func setPhysicalOutputToUnity(
        _ deviceID: AudioDeviceID,
        read: (AudioDeviceID) -> OutputVolumeState?,
        hasVolumeControl: ((AudioDeviceID) -> Bool)? = nil,
        write: (OutputVolumeState, AudioDeviceID) -> Bool
    ) -> Bool {
        guard let observed = read(deviceID) else {
            return !(hasVolumeControl?(deviceID) ?? false)
        }
        if isUnity(observed) { return true }
        guard let unityState else { return false }
        guard write(unityState, deviceID), let verified = read(deviceID) else { return false }
        return isUnity(verified)
    }

    static func isUnity(_ state: OutputVolumeState) -> Bool {
        state.scalar >= 0.999 && state.isMuted != true
    }

    static func mergedPartialVolume(scalar: Float?, isMuted: Bool?, held: OutputVolumeState?) -> OutputVolumeState? {
        guard let finalScalar = scalar ?? held?.scalar else { return nil }
        return OutputVolumeState(scalar: finalScalar, isMuted: isMuted ?? held?.isMuted)
    }

    static func mergedHeldVirtualVolume(live: OutputVolumeState?, held: OutputVolumeState?) -> OutputVolumeState? {
        mergedPartialVolume(scalar: live?.scalar, isMuted: live?.isMuted, held: held)
    }

    static func transferredNativeVolume(
        _ state: OutputVolumeState?, readDecibels: () -> Float?
    ) -> NativeVolumeState? {
        transferredNativeHandoff(outputUID: "", live: state, readDecibels: readDecibels)?.volume
    }

    static func transferredNativeHandoff(
        outputUID: String,
        live: OutputVolumeState?,
        liveMuted: Bool? = nil,
        readDecibels: () -> Float?
    ) -> BackendVolumeHandoff? {
        let isMuted = live?.isMuted ?? liveMuted ?? false
        if live?.scalar == 0 {
            return BackendVolumeHandoff(
                outputUID: outputUID,
                volume: NativeVolumeState(level: 0, isMuted: isMuted),
                isLevelFromDecibels: true
            )
        }
        if live != nil || isMuted {
            if let decibels = readDecibels(),
               let converted = NativeVolumeState(decibels: decibels, isMuted: isMuted) {
                return BackendVolumeHandoff(
                    outputUID: outputUID,
                    volume: converted,
                    isLevelFromDecibels: true
                )
            }
        }
        guard isMuted else { return nil }
        return BackendVolumeHandoff(
            outputUID: outputUID,
            volume: NativeVolumeState(level: live?.scalar ?? 0, isMuted: true),
            isLevelFromDecibels: false
        )
    }

    static func prepareTransferredVolume(
        _ volume: NativeVolumeState,
        minimumDecibels: Float? = nil,
        read: () -> OutputVolumeState?,
        readDecibels: () -> Float?,
        writeDecibels: (Float) -> Bool,
        write: (OutputVolumeState, OutputVolumeState) -> Bool
    ) -> OutputVolumeState? {
        guard let initial = read() else { return nil }
        let supportsMute = initial.isMuted != nil
        let targetDecibels = volume.decibels.flatMap { value -> Float? in
            guard supportsMute || !volume.isMuted, value > (minimumDecibels ?? -.infinity) else { return nil }
            return value
        }
        if let targetDecibels {
            guard writeDecibels(targetDecibels), let observed = readDecibels(),
                  abs(observed - targetDecibels) <= 0.05 else { return nil }
        }
        guard let observed = read(),
              let expected = OutputVolumeState(
                  scalar: targetDecibels == nil ? 0 : observed.scalar,
                  isMuted: supportsMute ? volume.isMuted : nil
              ),
              write(expected, observed),
              let verified = read(),
              matches(verified, expected: expected) else { return nil }
        return verified
    }

    fileprivate static func matches(_ observed: OutputVolumeState, expected: OutputVolumeState) -> Bool {
        abs(observed.scalar - expected.scalar) <= 0.001 &&
            (expected.isMuted == nil || observed.isMuted == expected.isMuted)
    }
}

enum BlackHoleVolumeChangeAction {
    case acceptObserved
    case restoreExpected
    case ignore
}

enum BlackHoleVolumeChangePolicy {
    static let coalescingDelayNanoseconds: UInt64 = 1_000_000

    static func action(
        for scopes: Set<AudioObjectPropertyScope>,
        observed: OutputVolumeState? = nil,
        rejectedInput: OutputVolumeState? = nil,
        preservingMixedScopes: Bool = false
    ) -> BlackHoleVolumeChangeAction {
        if preservingMixedScopes, scopes.contains(kAudioObjectPropertyScopeInput),
           scopes.contains(kAudioObjectPropertyScopeOutput) {
            return .restoreExpected
        }
        if scopes.contains(kAudioObjectPropertyScopeOutput),
           let observed, let rejectedInput, observed == rejectedInput {
            return .restoreExpected
        }
        if scopes.contains(kAudioObjectPropertyScopeOutput) {
            return .acceptObserved
        }
        if scopes.contains(kAudioObjectPropertyScopeInput) {
            return .restoreExpected
        }
        return .ignore
    }

    nonisolated static func needsVolumeWrite(
        from observed: OutputVolumeState?,
        to expected: OutputVolumeState
    ) -> Bool {
        observed?.scalar != expected.scalar
    }

    nonisolated static func needsMuteWrite(
        from observed: OutputVolumeState?,
        to expected: OutputVolumeState
    ) -> Bool {
        guard let expectedMute = expected.isMuted else { return false }
        return observed?.isMuted != expectedMute
    }
}

struct BlackHoleInputVolumeEchoGuard {
    private var rejected: (state: OutputVolumeState, time: UInt64)?
    private var recoveryStartedAt: UInt64?

    mutating func beginRecovery(at time: UInt64) {
        recoveryStartedAt = time
    }

    func isRecovering(at time: UInt64) -> Bool {
        guard let recoveryStartedAt else { return false }
        return time &- recoveryStartedAt < 100_000_000
    }

    mutating func record(_ state: OutputVolumeState, at time: UInt64) {
        rejected = (state, time)
    }

    func state(at time: UInt64) -> OutputVolumeState? {
        guard let rejected, time &- rejected.time < 100_000_000 else { return nil }
        return rejected.state
    }

    mutating func acceptOutputChange() {
        rejected = nil
    }

    mutating func reset() {
        rejected = nil
        recoveryStartedAt = nil
    }
}

enum AudioRoutingRequestPolicy {
    static func start(
        reason: RoutingRequestReason,
        persistEnabledStateOnFailure: Bool,
        operation: (Bool) -> Bool,
        cleanup: (Bool) -> Void,
        restoreSampleRates: () -> Void,
        preservedOutputIsCurrent: () -> Bool,
        restoreOutput: () -> Void
    ) -> Bool {
        let isRecovery = reason != .request
        let succeeded = operation(isRecovery ? false : persistEnabledStateOnFailure)
        if !succeeded, isRecovery {
            stop(cleanup: cleanup)
            restoreSampleRates()
            if preservedOutputIsCurrent() { restoreOutput() }
        }
        return succeeded
    }

    static func stop(cleanup: (Bool) -> Void) {
        cleanup(false)
    }
}

enum AudioRoutingStartPolicy {
    static func start(
        preference: AudioRoutingBackendPreference,
        persistEnabledStateOnFailure: Bool,
        prepareNative: () -> Bool = { true },
        native: (Bool) -> Bool,
        shouldFallbackAfterNativeFailure: () -> Bool = { true },
        blackHole: (Bool) -> Bool,
        onFallback: () -> Void
    ) -> Bool {
        switch preference {
        case .native:
            guard prepareNative() else { return false }
            return native(persistEnabledStateOnFailure)
        case .blackHole:
            return blackHole(persistEnabledStateOnFailure)
        case .automatic:
            guard prepareNative() else { return false }
            if native(false) { return true }
            guard shouldFallbackAfterNativeFailure() else { return false }
            onFallback()
            return blackHole(persistEnabledStateOnFailure)
        }
    }
}

private struct AudioPropertyListenerRegistration {
    let deviceID: AudioDeviceID
    let address: AudioObjectPropertyAddress
    let block: AudioObjectPropertyListenerBlock
}

@MainActor
final class RoutingSampleRateRecovery {
    private(set) var generation: UInt64 = 0
    private var pending: Task<Void, Never>?

    func cancel() {
        generation &+= 1
        pending?.cancel()
        pending = nil
    }

    func reconcile(
        rates: AudioSampleRateNegotiation.Rates?,
        currentRate: Double,
        restart: () -> Void
    ) -> Bool {
        guard let rates, rates.isValid else { return false }
        if !rates.matches(currentRate) { restart() }
        return true
    }

    @discardableResult
    func schedule(
        generation: UInt64,
        wait: @escaping @MainActor () async throws -> Void = { try await Task.sleep(nanoseconds: 100_000_000) },
        restart: @escaping @MainActor () -> Void
    ) -> Task<Void, Never>? {
        guard generation == self.generation else { return nil }
        pending?.cancel()
        let task = Task { @MainActor [weak self] in
            do {
                try await wait()
            } catch {
                return
            }
            guard !Task.isCancelled, let self, self.generation == generation else { return }
            self.pending = nil
            restart()
        }
        pending = task
        return task
    }
}

enum PendingMetadataRetryDefaultOutputAction: Equatable {
    case ignore
    case switchOutput(AudioDevice)
    case cancelRetry
}

enum PendingMetadataRetryTopologyAction: Equatable {
    case keepPending
    case cancelRetry
}

enum PendingMetadataRetryPolicy {
    nonisolated static func defaultOutputAction(
        systemOutput: AudioDevice?,
        outputDevices: [AudioDevice],
        targetOutputUID: String,
        ignoredRollbackUID: String?
    ) -> PendingMetadataRetryDefaultOutputAction {
        guard let systemOutput, systemOutput.canBeProcessedOutput else {
            return .ignore
        }
        if systemOutput.uid == targetOutputUID {
            return .ignore
        }
        let targetStillPresent = outputDevices.contains {
            $0.uid == targetOutputUID && $0.canBeProcessedOutput
        }
        guard targetStillPresent else {
            return .cancelRetry
        }
        if systemOutput.uid == ignoredRollbackUID {
            return .ignore
        }
        return .switchOutput(systemOutput)
    }

    nonisolated static func topologyAction(
        outputDevices: [AudioDevice],
        targetOutputUID: String
    ) -> PendingMetadataRetryTopologyAction {
        let targetStillPresent = outputDevices.contains {
            $0.uid == targetOutputUID && $0.canBeProcessedOutput
        }
        return targetStillPresent ? .keepPending : .cancelRetry
    }
}

@MainActor
final class NativeMetadataRetryRecovery {
    static let retryDelayNanoseconds: UInt64 = 250_000_000

    private(set) var generation: UInt64 = 0
    private(set) var targetOutputUID: String?
    private(set) var ignoredRollbackUID: String?
    private(set) var persistEnabledStateOnFailure = false
    private(set) var wasEQEnabled = false
    private var task: Task<Void, Never>?
    private var pendingCleanup: (@MainActor () -> Void)?
    private(set) var heldVirtualOutput: (id: AudioDeviceID, volume: OutputVolumeState?)?
    private(set) var heldVolumeHandoff: BackendVolumeHandoff?

    var isPending: Bool {
        task != nil
    }

    func cancel(runCleanup: Bool = true) {
        generation &+= 1
        task?.cancel()
        task = nil
        heldVirtualOutput = nil
        heldVolumeHandoff = nil
        targetOutputUID = nil
        ignoredRollbackUID = nil
        persistEnabledStateOnFailure = false
        wasEQEnabled = false
        let cleanup = pendingCleanup
        pendingCleanup = nil
        if runCleanup { cleanup?() }
    }

    @discardableResult
    func schedule(
        wait: @escaping @MainActor () async throws -> Void = {
            try await Task.sleep(nanoseconds: NativeMetadataRetryRecovery.retryDelayNanoseconds)
        },
        retry: @escaping @MainActor () -> Void
    ) -> Task<Void, Never>? {
        cancel()
        let expectedGeneration = generation
        let pending = Task { @MainActor [weak self] in
            defer {
                if self?.generation == expectedGeneration {
                    self?.task = nil
                    self?.targetOutputUID = nil
                    self?.ignoredRollbackUID = nil
                    self?.persistEnabledStateOnFailure = false
                    self?.wasEQEnabled = false
                }
            }
            do {
                try await wait()
            } catch {
                return
            }
            guard !Task.isCancelled, let self, self.generation == expectedGeneration else { return }
            self.task = nil
            self.targetOutputUID = nil
            self.ignoredRollbackUID = nil
            self.persistEnabledStateOnFailure = false
            self.wasEQEnabled = false
            self.generation &+= 1
            retry()
        }
        task = pending
        return pending
    }

    @discardableResult
    func scheduleRetryIfNeeded(
        started: Bool,
        allowRetry: Bool,
        retryableMetadataFailure: Bool,
        targetOutputUID: String?,
        ignoredRollbackUID: String? = nil,
        persistEnabledStateOnFailure: Bool = false,
        wasEQEnabled: Bool,
        isWakeSuspended: @escaping @MainActor () -> Bool,
        setEQEnabled: @escaping @MainActor (Bool) -> Void,
        canRetryTarget: @escaping @MainActor (String) -> Bool = { _ in true },
        wait: @escaping @MainActor () async throws -> Void = {
            try await Task.sleep(nanoseconds: NativeMetadataRetryRecovery.retryDelayNanoseconds)
        },
        retryAttempt: @escaping @MainActor () -> Bool,
        heldVirtualOutput: (id: AudioDeviceID, volume: OutputVolumeState?)? = nil,
        heldVolumeHandoff: BackendVolumeHandoff? = nil,
        onCancel: (@MainActor () -> Void)? = nil,
        onTargetUnavailable: @escaping @MainActor () -> Void = {},
        onRetryResult: @escaping @MainActor (_ succeeded: Bool, _ persistFailure: Bool) -> Void = { _, _ in }
    ) -> Bool {
        guard !started, allowRetry, retryableMetadataFailure, let targetOutputUID, !targetOutputUID.isEmpty else {
            return false
        }
        cancel()
        self.targetOutputUID = targetOutputUID
        self.ignoredRollbackUID = ignoredRollbackUID
        self.persistEnabledStateOnFailure = persistEnabledStateOnFailure
        self.wasEQEnabled = wasEQEnabled
        self.heldVirtualOutput = heldVirtualOutput
        self.heldVolumeHandoff = heldVolumeHandoff
        pendingCleanup = onCancel
        let expectedGeneration = generation
        let pending = Task { @MainActor [weak self] in
            defer {
                if self?.generation == expectedGeneration {
                    self?.task = nil
                    self?.targetOutputUID = nil
                    self?.ignoredRollbackUID = nil
                    self?.persistEnabledStateOnFailure = false
                    self?.wasEQEnabled = false
                    let cleanup = self?.pendingCleanup
                    self?.pendingCleanup = nil
                    self?.heldVirtualOutput = nil
                    self?.heldVolumeHandoff = nil
                    cleanup?()
                }
            }
            do {
                try await wait()
            } catch {
                return
            }
            guard !Task.isCancelled, let self, self.generation == expectedGeneration else { return }
            let targetUID = self.targetOutputUID
            let persistFailure = self.persistEnabledStateOnFailure
            let restoreEQ = self.wasEQEnabled
            let cleanup = self.pendingCleanup
            self.pendingCleanup = nil
            self.heldVirtualOutput = nil
            self.heldVolumeHandoff = nil
            self.task = nil
            self.targetOutputUID = nil
            self.ignoredRollbackUID = nil
            self.persistEnabledStateOnFailure = false
            self.wasEQEnabled = false
            self.generation &+= 1

            guard !isWakeSuspended() else {
                cleanup?()
                return
            }
            guard let targetUID, canRetryTarget(targetUID) else {
                if restoreEQ {
                    setEQEnabled(false)
                }
                cleanup?()
                onTargetUnavailable()
                return
            }
            if restoreEQ {
                setEQEnabled(true)
            }
            let retried = retryAttempt()
            if !retried, restoreEQ {
                setEQEnabled(false)
            }
            onRetryResult(retried, persistFailure)
        }
        task = pending
        return true
    }
}

// MARK: - Audio Router

public final class AudioRouter: ObservableObject {
    enum SystemEvent: CaseIterable {
        case devicesChanged
        case defaultOutputChanged
        case willSleep
        case didWake
    }

    private let isTestHost: Bool
    private let eventHandler: ((SystemEvent) -> Void)?

    // MARK: - Published Properties

    @Published public var inputDevices: [AudioDevice] = []
    @Published public var outputDevices: [AudioDevice] = []

    @Published public var selectedInputDevice: AudioDevice?
    @Published public var selectedOutputDevice: AudioDevice?

    @Published public var blackHoleDetected: Bool = false

    @Published public var statusMessage: String = "Checking devices..."
    @Published public var isRoutingActive: Bool = false
    @Published private(set) var routingStartFailed = false
    @Published private(set) var routingSessionID = UUID()
    @Published private(set) var activeBackend: ActiveAudioRoutingBackend = .none
    @Published private(set) var nativeBufferPreference = NativeBufferPreference.load(from: .standard)
    @Published private(set) var nativeBufferApplication: NativeBufferApplication?
    @Published private(set) var backendPreference: AudioRoutingBackendPreference = {
        let rawValue = UserDefaults.standard.string(forKey: AudioRouter.backendPreferenceKey)
        return rawValue.flatMap(AudioRoutingBackendPreference.init(rawValue:)) ?? .automatic
    }()

    // MARK: - Private Properties

    private var originalSystemOutputDevice: AudioDevice?
    private var deviceChangeDebounceTask: Task<Void, Never>?
    private var defaultOutputChangeTask: Task<Void, Never>?
    private var defaultOutputRequestGeneration: UInt64 = 0
    private var blackHoleVolumeListeners: [AudioPropertyListenerRegistration] = []
    private var blackHoleSampleRateListeners: [AudioPropertyListenerRegistration] = []
    private let sampleRateRecovery = RoutingSampleRateRecovery()
    private var blackHoleVolumeChangeTask: Task<Void, Never>?
    private var pendingBlackHoleVolumeChangeScopes: Set<AudioObjectPropertyScope> = []
    private var expectedBlackHoleOutputVolume: OutputVolumeState?
    private var preUnityPhysicalOutputVolume: (uid: String, state: OutputVolumeState)?
    private var blackHoleInputVolumeEchoGuard = BlackHoleInputVolumeEchoGuard()
    private var blackHoleVolumeGeneration: UInt64 = 0
    private var monitoredBlackHoleDeviceID: AudioDeviceID?
    private var processTapEngineStorage: AnyObject?

    static let backendPreferenceKey = "audioRoutingBackend"

    var canEnableRouting: Bool {
        guard selectedOutputDevice != nil else { return false }
        if backendPreference == .blackHole { return blackHoleDetected }
        if #available(macOS 14.4, *) { return true }
        return backendPreference == .automatic && blackHoleDetected
    }

    var hasEligibleSelectedOutput: Bool {
        guard let selectedOutputDevice else { return false }
        return outputDevices.contains {
            $0.uid == selectedOutputDevice.uid && $0.canBeProcessedOutput
        }
    }

    /// UID of the real (non-BlackHole) system output, persisted so a crash that
    /// left the system on BlackHole can still be recovered on next launch.
    private let originalOutputUIDKey = "originalSystemOutputUID"

    /// UIDs of the devices the engine is currently routing through. A UID survives
    /// unplug/replug, an AudioDeviceID does not — so this is what we validate
    /// against whenever the device list changes.
    private var activeInputUID: String?
    private var activeOutputUID: String?

    /// The output we actually want, as opposed to `activeOutputUID` which can be
    /// a temporary fallback. Set once when routing starts and left alone by
    /// fallback rebuilds, so a later topology change can switch back to it.
    private var preferredOutputUID: String?

    /// Set when sleep interrupted an active routing session, so wake restores it.
    private let wakeRecovery = RoutingWakeRecovery()
    private let metadataRetry = NativeMetadataRetryRecovery()

    /// Whether we are the reason the system default output is BlackHole — true even
    /// while the engine is stopped (between sleep and the wake restart, or after a
    /// restart that failed). Quitting in that window must still restore the real
    /// output, which `CoreAudioEngine.isRunning` alone would not catch.
    public var isRoutingOwned: Bool {
        guard !isTestHost else { return false }
        return activeBackend != .none || activeInputUID != nil || CoreAudioEngine.shared.isRunning
    }

    var isMetadataRetryPending: Bool {
        guard !isTestHost else { return false }
        return metadataRetry.isPending
    }

    public static let shared = AudioRouter()

    // MARK: - Initialization

    private convenience init() {
        self.init(isTestHost: TestHostRuntime.isActive, installObservers: { router in
            router.setupDeviceChangeListener()
            router.setupDefaultOutputChangeListener()
            router.setupNotificationObservers()
            router.setupSleepWakeObservers()
        })
    }

    init(
        isTestHost: Bool,
        installObservers: (AudioRouter) -> Void,
        handleEvent: ((SystemEvent) -> Void)? = nil
    ) {
        self.isTestHost = isTestHost
        eventHandler = handleEvent
        guard !isTestHost else { return }
        bindRoutingStatus()
        installObservers(self)
    }

    private func bindRoutingStatus() {
        Publishers.CombineLatest3(
            CoreAudioEngine.shared.$isRunning,
            CoreAudioEngine.shared.$isEnabled,
            $activeBackend
        )
        .map { running, enabled, backend in
            running && enabled && backend != .none
        }
        .removeDuplicates()
        .assign(to: &$isRoutingActive)
    }

    func setNativeBufferPreference(_ preference: NativeBufferPreference) {
        guard !isTestHost, preference != nativeBufferPreference else { return }
        preference.save(to: .standard)
        nativeBufferPreference = preference

        let wasRetryPending = metadataRetry.isPending
        guard NativeBufferChangePolicy.shouldRestartNative(
            isRoutingOwned: isRoutingOwned,
            activeBackend: activeBackend,
            backendPreference: backendPreference,
            isMetadataRetryPending: wasRetryPending,
            isWakeSuspended: wakeRecovery.isSuspended
        ) else {
            return
        }

        var handoff: BackendVolumeHandoff?
        var heldVirtualVolume: OutputVolumeState?
        var retryVirtualOutputID: AudioDeviceID?
        var retainsHeldVirtualOutput = false
        if activeBackend == .native,
           let output = preferredOutputDevice(),
           activeOutputUID == output.uid,
           let volume = NativeVolumeControl.shared.volumeState(for: output.id) {
            handoff = BackendVolumeHandoff(outputUID: output.uid, volume: volume)
        } else if wasRetryPending,
                  let held = metadataRetry.heldVirtualOutput,
                  currentSystemOutputDeviceID().map({ $0 == held.id }) ?? true,
                  let output = preferredOutputDevice(),
                  output.uid == metadataRetry.targetOutputUID {
            retryVirtualOutputID = held.id
            retainsHeldVirtualOutput = true
            let liveVirtual = Self.outputVolumeState(for: held.id)
            let virtualState = BlackHoleGainStaging.mergedHeldVirtualVolume(
                live: liveVirtual,
                held: held.volume
            )
            heldVirtualVolume = virtualState
            if let resolvedHandoff = BackendVolumeHandoff.resolveRetryHandoff(
                outputUID: output.uid,
                liveVirtual: liveVirtual,
                heldVirtual: held.volume,
                prior: metadataRetry.heldVolumeHandoff,
                readDecibelVolume: { Self.readBlackHoleDecibelVolume(held.id) }
            ) {
                handoff = resolvedHandoff
            } else {
                DiagnosticEventStore.shared.record("routing.volumeHandoff.skipped", details: ["reason": "read"])
            }
        }
        metadataRetry.cancel(runCleanup: !retainsHeldVirtualOutput)
        let switched = enableEQRouting(
            forceRestart: true,
            reason: .bufferPreferenceChanged,
            volumeHandoff: handoff,
            retryVirtualOutputID: retryVirtualOutputID,
            heldVirtualVolume: heldVirtualVolume
        )
        if wasRetryPending {
            if switched {
                AudioEngine.shared.resolveDeferredEnable(succeeded: true)
            } else if !metadataRetry.isPending {
                AudioEngine.shared.cancelDeferredEnableWithoutClearingIntent()
            }
        }
    }

    func setBackendPreference(_ preference: AudioRoutingBackendPreference) {
        guard !isTestHost else { return }
        guard backendPreference != preference else { return }
        var handoff: BackendVolumeHandoff?
        var retainsHeldVirtualOutput = false
        if preference == .blackHole, let held = metadataRetry.heldVirtualOutput,
           currentSystemOutputDevice()?.id == held.id, let output = preferredOutputDevice(),
           output.uid == metadataRetry.targetOutputUID {
            guard let volume = Self.readHeldVirtualVolume(for: held.id, merging: held.volume) else {
                DiagnosticEventStore.shared.record(
                    "routing.volumeHandoff.failed",
                    details: ["reason": "virtualVolumeRead"]
                )
                return
            }
            handoff = BackendVolumeHandoff(
                outputUID: output.uid, volume: nil, preparedVirtualOutput: (held.id, volume)
            )
            retainsHeldVirtualOutput = true
        } else if let output = preferredOutputDevice(), activeOutputUID == output.uid {
            if activeBackend == .native,
               let volume = NativeVolumeControl.shared.volumeState(for: output.id) {
                if preference == .blackHole, currentSystemOutputDevice()?.id == output.id {
                    guard let prepared = stageBlackHoleBeforeStoppingNative(volume, physicalOutput: output) else {
                        return
                    }
                    handoff = BackendVolumeHandoff(
                        outputUID: output.uid, volume: volume, preparedVirtualOutput: prepared
                    )
                } else {
                    handoff = BackendVolumeHandoff(outputUID: output.uid, volume: volume)
                }
            } else if activeBackend == .blackHole, preference != .blackHole,
                      NativeVolumeControl.needsSoftwareVolume(output.id),
                      let virtualOutput = blackHoleOutputDevice(),
                      currentSystemOutputDevice()?.id == virtualOutput.id {
                if let resolvedHandoff = Self.readBlackHoleNativeHandoff(
                    deviceID: virtualOutput.id,
                    outputUID: output.uid
                ) {
                    handoff = resolvedHandoff
                } else {
                    DiagnosticEventStore.shared.record("routing.volumeHandoff.skipped", details: ["reason": "read"])
                }
            }
        }
        let wasRetryPending = metadataRetry.isPending
        metadataRetry.cancel(runCleanup: !retainsHeldVirtualOutput)
        backendPreference = preference
        UserDefaults.standard.set(preference.rawValue, forKey: Self.backendPreferenceKey)
        updateStatus()
        if isRoutingOwned || wasRetryPending {
            let switched = enableEQRouting(
                forceRestart: true, reason: .backendPreferenceChanged, volumeHandoff: handoff
            )
            if !switched, let prepared = handoff?.preparedVirtualOutput,
               currentSystemOutputDevice()?.id == prepared.id {
                restoreOriginalSystemOutputDevice()
            }
            if wasRetryPending, switched || !metadataRetry.isPending {
                AudioEngine.shared.resolveDeferredEnable(succeeded: switched)
            }
        }
    }

    private func stageBlackHoleBeforeStoppingNative(
        _ volume: NativeVolumeState, physicalOutput: AudioDevice
    ) -> (id: AudioDeviceID, volume: OutputVolumeState)? {
        guard let virtual = blackHoleOutputDevice(),
              inputDevices.contains(where: { $0.uid == virtual.uid }),
              let preparedVolume = Self.applyBlackHoleVolume(volume, to: virtual.id) else {
            DiagnosticEventStore.shared.record("routing.volumeHandoff.failed", details: ["reason": "prepareVirtual"])
            return nil
        }
        saveCurrentSystemOutputDevice()
        guard setAsDefaultOutputDevice(virtual),
              currentSystemOutputDevice()?.id == virtual.id else {
            setAsDefaultOutputDevice(physicalOutput)
            DiagnosticEventStore.shared.record("routing.volumeHandoff.failed", details: ["reason": "switchToVirtual"])
            return nil
        }
        return (virtual.id, preparedVolume)
    }

    private func setupNotificationObservers() {
        // Listen for device changes from UI
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleDeviceChanged),
            name: NSNotification.Name("AudioDeviceChanged"),
            object: nil
        )
    }

    @objc
    private func handleDeviceChanged(_ notification: Notification) {
        // Handle device changes if needed
        guard let userInfo = notification.userInfo else { return }

        if let inputID = userInfo["inputDeviceID"] as? AudioDeviceID,
           let outputID = userInfo["outputDeviceID"] as? AudioDeviceID {
            dlog("Audio devices changed: input=\(inputID), output=\(outputID)", category: .routing)
        }
    }

    // MARK: - Device Enumeration

    public func refreshDevices() async {
        guard !isTestHost else { return }
        // Perform blocking CoreAudio calls on a background thread.
        let (rawInputs, rawOutputs) = await Task.detached {
            let inputs = AudioRouter.getDevices(isInput: true)
            let outputs = AudioRouter.getDevices(isOutput: true)
            return (inputs, outputs)
        }.value

        // Update the UI and published properties on the Main Actor.
        await MainActor.run {
            guard !self.isTestHost else { return }
            // Construct AudioDevice values on the MainActor to satisfy Swift concurrency.
            self.inputDevices = rawInputs.map { info in
                AudioDevice(
                    id: info.id,
                    name: info.name,
                    uid: info.uid,
                    isInput: info.hasInput,
                    isOutput: info.hasOutput
                )
            }
            self.outputDevices = rawOutputs.map { info in
                AudioDevice(
                    id: info.id,
                    name: info.name,
                    uid: info.uid,
                    isInput: info.hasInput,
                    isOutput: info.hasOutput
                )
            }

            self.detectBlackHole()

            // Save the original system output, but only on the first run.
            if self.originalSystemOutputDevice == nil {
                self.saveCurrentSystemOutputDevice()
            }

            // Auto-select devices if they haven't been selected yet.
            if self.selectedInputDevice == nil,
               let blackHole = self.inputDevices
               .first(where: { $0.name.contains(AppConstants.DeviceNames.blackHole) }) {
                self.selectedInputDevice = blackHole
            }

            if !self.isRoutingOwned {
                if let reconciled = AudioOutputSelectionPolicy.preferred(
                    in: self.outputDevices,
                    preferredUID: self.preferredOutputUID,
                    selectedUID: self.selectedOutputDevice?.uid,
                    activeUID: nil
                ) {
                    self.selectedOutputDevice = reconciled
                    if self.preferredOutputUID == nil {
                        self.preferredOutputUID = reconciled.uid
                    }
                } else {
                    self.selectedOutputDevice = nil
                }
            } else if self.selectedOutputDevice == nil {
                self.selectedOutputDevice = self.findBestPhysicalOutputDevice()
            }

            self.updateStatus()
            if !self.isRoutingOwned {
                CoreAudioEngine.shared.restoreDeviceSampleRates()
            }
        }
    }

    /// Internal representation used by the nonisolated CoreAudio helper.
    private struct RawDeviceInfo {
        let id: AudioDeviceID
        let name: String
        let uid: String
        let hasInput: Bool
        let hasOutput: Bool
    }

    nonisolated private static func getDevices(isInput: Bool = false, isOutput: Bool = false) -> [RawDeviceInfo] {
        var propertyAddress = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )

        var dataSize: UInt32 = 0
        var status = AudioObjectGetPropertyDataSize(
            AudioObjectID(kAudioObjectSystemObject),
            &propertyAddress,
            0,
            nil,
            &dataSize
        )

        guard status == noErr else {
            errorLog("Failed to get device list size: \(status)", category: .routing)
            return []
        }

        let deviceCount = Int(dataSize) / MemoryLayout<AudioDeviceID>.size
        var deviceIDs = [AudioDeviceID](repeating: 0, count: deviceCount)

        status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &propertyAddress,
            0,
            nil,
            &dataSize,
            &deviceIDs
        )

        guard status == noErr else {
            errorLog("Failed to get device list: \(status)", category: .routing)
            return []
        }

        return deviceIDs.compactMap { deviceID -> RawDeviceInfo? in
            guard let name = AudioRouter.getDeviceName(deviceID),
                  let uid = AudioRouter.getDeviceUID(deviceID),
                  !AudioDevice.isInternalNativeDevice(uid: uid) else {
                return nil
            }

            let hasInput = AudioRouter.hasInputStreams(deviceID)
            let hasOutput = AudioRouter.hasOutputStreams(deviceID)

            // Filter based on request
            if isInput, !hasInput {
                return nil
            }
            if isOutput, !hasOutput {
                return nil
            }

            return RawDeviceInfo(
                id: deviceID,
                name: name,
                uid: uid,
                hasInput: hasInput,
                hasOutput: hasOutput
            )
        }
    }

    // MARK: - Device Properties

    nonisolated private static func getDeviceName(_ deviceID: AudioDeviceID) -> String? {
        var propertyAddress = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceNameCFString,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )

        var name: Unmanaged<CFString>?
        var dataSize = UInt32(MemoryLayout<Unmanaged<CFString>>.size)

        let status = withUnsafeMutablePointer(to: &name) { pointer in
            AudioObjectGetPropertyData(
                deviceID,
                &propertyAddress,
                0,
                nil,
                &dataSize,
                pointer
            )
        }

        guard status == noErr, let unmanagedName = name else { return nil }
        return unmanagedName.takeRetainedValue() as String
    }

    nonisolated private static func getDeviceUID(_ deviceID: AudioDeviceID) -> String? {
        var propertyAddress = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceUID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )

        var uid: Unmanaged<CFString>?
        var dataSize = UInt32(MemoryLayout<Unmanaged<CFString>>.size)

        let status = withUnsafeMutablePointer(to: &uid) { pointer in
            AudioObjectGetPropertyData(
                deviceID,
                &propertyAddress,
                0,
                nil,
                &dataSize,
                pointer
            )
        }

        guard status == noErr, let unmanagedUID = uid else { return nil }
        return unmanagedUID.takeRetainedValue() as String
    }

    nonisolated private static func hasInputStreams(_ deviceID: AudioDeviceID) -> Bool {
        var propertyAddress = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreams,
            mScope: kAudioDevicePropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )

        var dataSize: UInt32 = 0
        let status = AudioObjectGetPropertyDataSize(
            deviceID,
            &propertyAddress,
            0,
            nil,
            &dataSize
        )

        return status == noErr && dataSize > 0
    }

    nonisolated private static func hasOutputStreams(_ deviceID: AudioDeviceID) -> Bool {
        var propertyAddress = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreams,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )

        var dataSize: UInt32 = 0
        let status = AudioObjectGetPropertyDataSize(
            deviceID,
            &propertyAddress,
            0,
            nil,
            &dataSize
        )

        return status == noErr && dataSize > 0
    }

    // MARK: - Device Selection

    func selectInputDevice(_ device: AudioDevice) {
        guard !isTestHost else { return }
        selectedInputDevice = device
        dlog("Selected input: \(device.name)", category: .routing)

        // Повідомляємо про зміну пристрою через NotificationCenter
        NotificationCenter.default.post(
            name: NSNotification.Name("AudioDeviceChanged"),
            object: nil,
            userInfo: ["inputDeviceID": device.id, "outputDeviceID": selectedOutputDevice?.id as Any]
        )

        updateStatus()
    }

    func selectOutputDevice(_ device: AudioDevice) {
        guard !isTestHost else { return }
        guard device.canBeProcessedOutput else {
            dlog("Device cannot be selected as the processed output", level: .warning, category: .routing)
            return
        }
        let wasRetryPending = metadataRetry.isPending
        metadataRetry.cancel()
        selectedOutputDevice = device
        preferredOutputUID = device.uid
        dlog("Selected output: \(device.name)", category: .routing)

        // Повідомляємо про зміну пристрою через NotificationCenter
        NotificationCenter.default.post(
            name: NSNotification.Name("AudioDeviceChanged"),
            object: nil,
            userInfo: ["inputDeviceID": selectedInputDevice?.id as Any, "outputDeviceID": device.id]
        )

        updateStatus()
        if isRoutingOwned || wasRetryPending {
            wakeRecovery.cancel()
            let switched = enableEQRouting(forceRestart: true, reason: .outputSelected)
            if wasRetryPending, switched || !metadataRetry.isPending {
                AudioEngine.shared.resolveDeferredEnable(succeeded: switched)
            }
        }
    }

    private func findBestPhysicalOutputDevice() -> AudioDevice? {
        AudioOutputSelectionPolicy.bestAvailable(in: outputDevices)
    }

    /// Output device the engine should feed. Prefers the device we actually want
    /// (survives a temporary fallback), then the one we were last routing
    /// through, and only auto-picks when both are really gone.
    private func preferredOutputDevice() -> AudioDevice? {
        AudioOutputSelectionPolicy.preferred(
            in: outputDevices, preferredUID: preferredOutputUID,
            selectedUID: selectedOutputDevice?.uid, activeUID: activeOutputUID
        )
    }

    private func diagnosticDeviceKind(_ device: AudioDevice?) -> String {
        guard let device else { return "unavailable" }
        let identifier = "\(device.name) \(device.uid)".lowercased()
        if identifier.contains(AppConstants.DeviceNames.blackHoleLowercase) { return "blackHole" }
        if identifier.contains("built-in") || identifier.contains("macbook") || identifier.contains("mac mini") {
            return "builtIn"
        }
        if identifier.contains("usb") { return "usbAudio" }
        return "externalAudio"
    }

    /// - Parameter forceRestart: rebuild the AudioUnits even when the engine looks
    ///   like it is already running on these device IDs. Needed after sleep and
    ///   after a replug, where the IDs can match while the units are already dead.
    @discardableResult
    func enableEQRouting(
        forceRestart: Bool = false,
        persistEnabledStateOnFailure: Bool = true,
        reason: RoutingRequestReason = .request,
        blackHoleSampleRate: Double? = nil,
        allowMetadataRetry: Bool = true,
        volumeHandoff: BackendVolumeHandoff? = nil,
        retryVirtualOutputID: AudioDeviceID? = nil,
        heldVirtualVolume: OutputVolumeState? = nil
    ) -> Bool {
        guard !isTestHost else { return false }
        let wasRoutingActive = isRoutingActive
        if wakeRecovery.isSuspended {
            guard reason == .request else {
                DiagnosticEventStore.shared.record(
                    "routing.enable.deferred", details: ["trigger": reason.rawValue, "reason": "wakePending"]
                )
                return false
            }
            wakeRecovery.cancel()
        }
        metadataRetry.cancel()
        let wasEQEnabled = CoreAudioEngine.shared.isEnabled
        let previouslyOwnedBlackHole = activeBackend == .blackHole
        let previousVirtualOutputID = previouslyOwnedBlackHole ? blackHoleOutputDevice()?.id : nil
        let deferredVirtualOutputID: AudioDeviceID? = if let retryVirtualOutputID {
            retryVirtualOutputID
        } else if backendPreference == .native, reason == .backendPreferenceChanged,
                  let previousVirtualOutputID, currentSystemOutputDevice()?.id == previousVirtualOutputID,
                  let output = preferredOutputDevice(), output.uid == activeOutputUID,
                  NativeVolumeControl.needsSoftwareVolume(output.id) {
            previousVirtualOutputID
        } else {
            nil
        }
        let handoffVolume = volumeHandoff?.volume
        let fallbackVirtualVolume: OutputVolumeState? = heldVirtualVolume ?? handoffVolume.flatMap {
            let scalar: Float = $0
                .level == 0 ? 0 : (deferredVirtualOutputID.flatMap { Self.outputVolumeState(for: $0)?.scalar } ?? 0)
            return $0.isMuted || $0.level == 0 ? OutputVolumeState(scalar: scalar, isMuted: $0.isMuted) : nil
        }
        let heldVirtualOutput = deferredVirtualOutputID.map { id in
            let live = Self.outputVolumeState(for: id)
            let volume = live.map {
                OutputVolumeState(scalar: $0.scalar, isMuted: $0.isMuted ?? fallbackVirtualVolume?.isMuted)
            } ?? fallbackVirtualVolume
            return (id: id, volume: volume)
        }
        var metadataRestorationRetryable = false
        var attemptedOutputUID: String?
        var rollbackDefaultOutputUID: String?
        let started = AudioRoutingRequestPolicy.start(
            reason: reason,
            persistEnabledStateOnFailure: persistEnabledStateOnFailure,
            operation: { persistFailure in
                self.startEQRouting(
                    forceRestart: forceRestart,
                    persistEnabledStateOnFailure: persistFailure,
                    reason: reason,
                    blackHoleSampleRate: blackHoleSampleRate,
                    allowMetadataRetry: allowMetadataRetry,
                    volumeHandoff: volumeHandoff,
                    deferredVirtualOutputID: deferredVirtualOutputID,
                    onAttemptedOutput: { attemptedOutputUID = $0 },
                    onRetryableMetadataFailure: { metadataRestorationRetryable = true },
                    onRollbackDefaultOutput: { rollbackDefaultOutputUID = $0 }
                )
            },
            cleanup: { persistFailure in
                if !(allowMetadataRetry && metadataRestorationRetryable),
                   self.isRoutingOwned || CoreAudioEngine.shared.isEnabled {
                    self.disableEQRouting(persistEnabledState: persistFailure)
                }
            },
            restoreSampleRates: {
                if previouslyOwnedBlackHole { CoreAudioEngine.shared.restoreDeviceSampleRates() }
            },
            preservedOutputIsCurrent: {
                if deferredVirtualOutputID != nil, allowMetadataRetry, metadataRestorationRetryable,
                   attemptedOutputUID?.isEmpty == false { return false }
                guard let virtualID = deferredVirtualOutputID ?? previousVirtualOutputID else { return false }
                return self.currentSystemOutputDeviceID().map { $0 == virtualID }
                    ?? (deferredVirtualOutputID != nil || previousVirtualOutputID != nil)
            },
            restoreOutput: {
                if self.restoreOriginalSystemOutputDevice() == nil {
                    DiagnosticEventStore.shared.record(
                        "routing.defaultOutput.restoreFailed",
                        details: ["reason": "preservedOutputCleanup"]
                    )
                }
            }
        )
        let effectivePersistFailure = reason == .request ? persistEnabledStateOnFailure : false
        if metadataRetry.scheduleRetryIfNeeded(
            started: started,
            allowRetry: allowMetadataRetry,
            retryableMetadataFailure: metadataRestorationRetryable,
            targetOutputUID: attemptedOutputUID,
            ignoredRollbackUID: rollbackDefaultOutputUID,
            persistEnabledStateOnFailure: effectivePersistFailure,
            wasEQEnabled: wasEQEnabled,
            isWakeSuspended: { [weak self] in self?.wakeRecovery.isSuspended ?? true },
            setEQEnabled: { CoreAudioEngine.shared.setEnabled($0) },
            canRetryTarget: { [weak self] targetUID in
                guard let self else { return false }
                let cachedMatch = self.outputDevices.contains(where: {
                    $0.uid == targetUID && $0.canBeProcessedOutput
                }) && self.preferredOutputDevice()?.uid == targetUID
                guard cachedMatch else { return false }
                return Self.getDevices(isOutput: true).contains { info in
                    info.uid == targetUID && AudioDevice(
                        id: info.id,
                        name: info.name,
                        uid: info.uid,
                        isInput: info.hasInput,
                        isOutput: info.hasOutput
                    ).canBeProcessedOutput
                }
            },
            retryAttempt: { [weak self] in
                guard let self else { return false }
                let retryHandoff: BackendVolumeHandoff? = if let targetUID = attemptedOutputUID {
                    BackendVolumeHandoff.resolveRetryHandoff(
                        outputUID: targetUID,
                        liveVirtual: deferredVirtualOutputID.flatMap { Self.outputVolumeState(for: $0) },
                        heldVirtual: heldVirtualOutput?.volume,
                        prior: volumeHandoff,
                        readDecibelVolume: {
                            deferredVirtualOutputID.flatMap { Self.readBlackHoleDecibelVolume($0) }
                        }
                    )
                } else {
                    volumeHandoff
                }
                return self.enableEQRouting(
                    forceRestart: true,
                    persistEnabledStateOnFailure: effectivePersistFailure,
                    reason: reason,
                    blackHoleSampleRate: blackHoleSampleRate,
                    allowMetadataRetry: false,
                    volumeHandoff: retryHandoff,
                    retryVirtualOutputID: deferredVirtualOutputID,
                    heldVirtualVolume: heldVirtualOutput?.volume
                )
            },
            heldVirtualOutput: heldVirtualOutput,
            heldVolumeHandoff: volumeHandoff,
            onCancel: { [weak self] in
                guard let self, let deferredVirtualOutputID,
                      currentSystemOutputDeviceID().map({ $0 == deferredVirtualOutputID }) ?? true else { return }
                if restoreOriginalSystemOutputDevice() == nil {
                    DiagnosticEventStore.shared.record(
                        "routing.defaultOutput.restoreFailed",
                        details: ["reason": "retryCancelCleanup"]
                    )
                }
            },
            onTargetUnavailable: { [weak self] in
                self?.routingStartFailed = true
                AudioEngine.shared.cancelDeferredEnableWithoutClearingIntent()
            },
            onRetryResult: { succeeded, _ in
                if succeeded || reason == .request {
                    AudioEngine.shared.resolveDeferredEnable(succeeded: succeeded)
                } else {
                    AudioEngine.shared.cancelDeferredEnableWithoutClearingIntent()
                }
            }
        ) {
            DiagnosticEventStore.shared.record(
                "routing.enable.retryScheduled",
                details: ["backend": "native", "trigger": reason.rawValue]
            )
        }
        if started {
            routingStartFailed = false
            if !wasRoutingActive || forceRestart { routingSessionID = UUID() }
        } else if metadataRetry.isPending {
            routingStartFailed = false
        } else {
            routingStartFailed = true
        }
        return started
    }

    private func startEQRouting(
        forceRestart: Bool,
        persistEnabledStateOnFailure: Bool,
        reason: RoutingRequestReason,
        blackHoleSampleRate: Double?,
        allowMetadataRetry: Bool,
        volumeHandoff: BackendVolumeHandoff?,
        deferredVirtualOutputID: AudioDeviceID?,
        onAttemptedOutput: (String) -> Void = { _ in },
        onRetryableMetadataFailure: () -> Void = {},
        onRollbackDefaultOutput: (String) -> Void = { _ in }
    ) -> Bool {
        guard let physicalOutput = preferredOutputDevice() else {
            DiagnosticEventStore.shared.record("routing.enable.failed", details: [
                "reason": "noPhysicalOutput", "trigger": reason.rawValue
            ])
            errorLog("No physical output device found!", category: .routing)
            return false
        }
        onAttemptedOutput(physicalOutput.uid)

        DiagnosticEventStore.shared.record(
            "routing.enable.request",
            details: [
                "backendPreference": backendPreference.rawValue,
                "forceRestart": "\(forceRestart)",
                "trigger": reason.rawValue,
                "outputKind": diagnosticDeviceKind(physicalOutput)
            ]
        )

        selectedOutputDevice = physicalOutput
        if preferredOutputUID == nil {
            preferredOutputUID = physicalOutput.uid
        }

        let engine = CoreAudioEngine.shared
        if !forceRestart,
           engine.isRunning,
           activeBackend != .none,
           engine.currentOutputDeviceID == physicalOutput.id {
            DiagnosticEventStore.shared.record("routing.enable.skipped", details: ["reason": "alreadyActive"])
            dlog("EQ routing already active, skipping restart", category: .routing)
            return true
        }

        let transferredVolume = volumeHandoff?.volume(for: physicalOutput.uid)
        let currentOutputID = currentSystemOutputDeviceID()
        let virtualOutputID = blackHoleOutputDevice()?.id
        let isUsingBlackHoleOutput = virtualOutputID != nil && currentOutputID == virtualOutputID
        let preservesBlackHoleOutput = activeBackend == .blackHole && backendPreference != .native &&
            reason == .sampleRateChanged && isUsingBlackHoleOutput
        let defersPhysicalOutput = (isUsingBlackHoleOutput && currentOutputID == deferredVirtualOutputID) ||
            (currentOutputID == nil && deferredVirtualOutputID != nil)
        var preservedBlackHoleVolume: OutputVolumeState?
        if volumeHandoff?.outputUID == physicalOutput.uid, let prepared = volumeHandoff?.preparedVirtualOutput,
           prepared.id == currentOutputID, prepared.id == virtualOutputID {
            preservedBlackHoleVolume = prepared.volume
        }
        if preservesBlackHoleOutput {
            preservedBlackHoleVolume = blackHoleOutputDevice().flatMap { Self.outputVolumeState(for: $0.id) }
            guard preservedBlackHoleVolume != nil else {
                DiagnosticEventStore.shared.record("routing.enable.failed", details: ["reason": "virtualVolumeRead"])
                disableEQRouting(persistEnabledState: persistEnabledStateOnFailure)
                return false
            }
        }
        guard stopActiveBackendForRestart(restoreSystemOutput: !(preservesBlackHoleOutput || defersPhysicalOutput))
        else {
            DiagnosticEventStore.shared.record("routing.enable.failed", details: ["reason": "engineStop"])
            return false
        }

        var nativeMetadataRetryable = false
        return AudioRoutingStartPolicy.start(
            preference: preservesBlackHoleOutput ? .blackHole : backendPreference,
            persistEnabledStateOnFailure: persistEnabledStateOnFailure,
            prepareNative: {
                guard engine.releaseDeviceResources() else {
                    DiagnosticEventStore.shared.record(
                        "routing.enable.failed", details: ["backend": "native", "reason": "blackHoleCleanup"]
                    )
                    self.disableEQRouting(persistEnabledState: persistEnabledStateOnFailure)
                    return false
                }
                switch engine.restoreDeviceSampleRatesResult(requiredDeviceUID: physicalOutput.uid) {
                case .failed:
                    DiagnosticEventStore.shared.record(
                        "routing.enable.failed", details: ["backend": "native", "reason": "blackHoleCleanup"]
                    )
                    self.disableEQRouting(persistEnabledState: persistEnabledStateOnFailure)
                    return false
                case .retryableMetadataFailure:
                    onRetryableMetadataFailure()
                    DiagnosticEventStore.shared.record(
                        "routing.enable.failed", details: ["backend": "native", "reason": "blackHoleCleanup"]
                    )
                    if allowMetadataRetry {
                        self.activeOutputUID = nil
                    } else {
                        self.disableEQRouting(persistEnabledState: persistEnabledStateOnFailure)
                    }
                    return false
                case .succeeded:
                    return true
                }
            },
            native: { persistFailure in self.startNativeRouting(
                output: physicalOutput,
                persistEnabledStateOnFailure: persistFailure,
                allowMetadataRetry: allowMetadataRetry,
                onRetryableMetadataFailure: {
                    nativeMetadataRetryable = true
                    onRetryableMetadataFailure()
                },
                onRollbackDefaultOutput: onRollbackDefaultOutput,
                transferredVolume: transferredVolume,
                defersPhysicalOutput: defersPhysicalOutput
            ) },
            shouldFallbackAfterNativeFailure: { !(allowMetadataRetry && nativeMetadataRetryable) },
            blackHole: { persistFailure in self.startBlackHoleRouting(
                output: physicalOutput,
                persistEnabledStateOnFailure: persistFailure && !(allowMetadataRetry && nativeMetadataRetryable),
                preferredSampleRate: blackHoleSampleRate,
                preservedVirtualVolume: preservedBlackHoleVolume,
                transferredVolume: transferredVolume,
                preservesPreUnityVolume: preservesBlackHoleOutput
            ) },
            onFallback: {
                DiagnosticEventStore.shared.record("routing.native.fallback", details: ["reason": "startFailed"])
            }
        )
    }

    private func startNativeRouting(
        output: AudioDevice,
        persistEnabledStateOnFailure: Bool,
        allowMetadataRetry: Bool = false,
        onRetryableMetadataFailure: () -> Void = {},
        onRollbackDefaultOutput: (String) -> Void = { _ in },
        transferredVolume: NativeVolumeState? = nil,
        defersPhysicalOutput: Bool = false
    ) -> Bool {
        guard #available(macOS 14.4, *) else {
            DiagnosticEventStore.shared.record("routing.enable.failed", details: ["reason": "nativeUnavailable"])
            return false
        }

        let previousDefaultOutput = currentSystemOutputDevice()
        if !defersPhysicalOutput, !setAsDefaultOutputDevice(output) {
            DiagnosticEventStore.shared.record(
                "routing.enable.failed",
                details: ["backend": "native", "reason": "defaultOutput"]
            )
            if persistEnabledStateOnFailure {
                UserDefaults.standard.set(false, forKey: "eqWasEnabled")
            }
            return false
        }
        let volume = NativeVolumeControl.shared
        let initialGain = volume.prepare(
            outputID: output.id,
            uid: output.uid,
            needsSoftwareVolume: NativeVolumeControl.needsSoftwareVolume(output.id),
            transferredVolume: transferredVolume
        )
        let bufferPreference = nativeBufferPreference
        let nativeEngine = ProcessTapEngine(initialOutputVolumeGain: initialGain, bufferPreference: bufferPreference)
        nativeEngine.onSampleRateChange = { [weak self] in
            self?.enableEQRouting(forceRestart: true, reason: .sampleRateChanged)
        }
        switch nativeEngine.start(outputDeviceID: output.id, prepareProcessing: { sampleRate, bufferFrames in
            CoreAudioEngine.shared.prepareProcessTap(
                sampleRate: sampleRate,
                outputDeviceID: output.id,
                bufferFrames: bufferFrames
            )
            AudioEngine.shared.reapplyCurrentFilters()
        }) {
        case let .success(info):
            if defersPhysicalOutput, !setAsDefaultOutputDevice(output) {
                nativeEngine.stop()
                volume.stop()
                processTapEngineStorage = nil
                nativeBufferApplication = nil
                CoreAudioEngine.shared.stop()
                DiagnosticEventStore.shared.record(
                    "routing.enable.failed",
                    details: ["backend": "native", "reason": "defaultOutput"]
                )
                return false
            }
            processTapEngineStorage = nativeEngine
            nativeBufferApplication = NativeBufferApplication(
                preference: bufferPreference,
                frames: info.runningBufferFrames
            )
            activeBackend = .native
            activeInputUID = nil
            activeOutputUID = output.uid
            CoreAudioEngine.shared.markProcessTapStarted()
            volume.activate(persistVolume: transferredVolume != nil) { [weak nativeEngine] gain in
                nativeEngine?.setOutputVolumeGain(gain)
            }
            DiagnosticEventStore.shared.record(
                "routing.enable.succeeded",
                details: [
                    "backend": "native",
                    "bufferFrames": "\(info.bufferFrames)",
                    "bufferPreference": "\(bufferPreference.rawValue)",
                    "outputKind": diagnosticDeviceKind(output),
                    "sampleRateHz": String(format: "%.0f", info.sampleRate)
                ]
            )
            dlog("EQ routing active: native Process Tap → \(output.name)", level: .info, category: .routing)
            return true
        case let .failure(error):
            volume.stop()
            processTapEngineStorage = nil
            nativeBufferApplication = nil
            CoreAudioEngine.shared.stop()
            guard !CoreAudioEngine.shared.isRunning else {
                DiagnosticEventStore.shared.record("routing.enable.failed", details: ["reason": "engineStop"])
                return false
            }
            if !(defersPhysicalOutput && allowMetadataRetry && error.isRetryableMetadataFailure) {
                let recovery = NativeRoutingFailureRecoveryPolicy.recovery(
                    previous: previousDefaultOutput,
                    attempted: output,
                    previousWasVirtual: previousDefaultOutput?.name.lowercased()
                        .contains(AppConstants.DeviceNames.blackHoleLowercase) == true
                )
                switch recovery {
                case .none:
                    break
                case let .restore(outputToRestore):
                    if setAsDefaultOutputDevice(outputToRestore) {
                        onRollbackDefaultOutput(outputToRestore.uid)
                    }
                case .recoverPhysicalOutput:
                    if let restoredUID = restoreOriginalSystemOutputDevice()?.uid {
                        onRollbackDefaultOutput(restoredUID)
                    }
                }
            }
            DiagnosticEventStore.shared.record(
                "routing.enable.failed",
                details: ["backend": "native", "reason": String(describing: error)]
            )
            if error.isRetryableMetadataFailure {
                onRetryableMetadataFailure()
            }
            if persistEnabledStateOnFailure, !(allowMetadataRetry && error.isRetryableMetadataFailure) {
                UserDefaults.standard.set(false, forKey: "eqWasEnabled")
            }
            return false
        }
    }

    private func startBlackHoleRouting(
        output physicalOutput: AudioDevice,
        persistEnabledStateOnFailure: Bool,
        preferredSampleRate: Double? = nil,
        preservedVirtualVolume: OutputVolumeState? = nil,
        transferredVolume: NativeVolumeState? = nil,
        preservesPreUnityVolume: Bool = false
    ) -> Bool {
        guard let blackHoleDevice = inputDevices
            .first(where: { $0.name.lowercased().contains(AppConstants.DeviceNames.blackHoleLowercase) }) else {
            DiagnosticEventStore.shared.record("routing.enable.failed", details: ["reason": "blackHoleMissing"])
            errorLog("BlackHole not found! Install from: \(AppConstants.URLs.blackHoleWebsite)", category: .routing)
            return false
        }

        activeInputUID = blackHoleDevice.uid
        activeOutputUID = physicalOutput.uid
        if !preservesPreUnityVolume || preUnityPhysicalOutputVolume?.uid != physicalOutput.uid {
            preUnityPhysicalOutputVolume = nil
        }
        saveCurrentSystemOutputDevice()

        let preparedVolume = preservedVirtualVolume == nil
            ? transferredVolume.flatMap { Self.applyBlackHoleVolume($0, to: blackHoleDevice.id) }
            : nil
        let virtualVolumeReady = if preservedVirtualVolume != nil {
            true
        } else if transferredVolume != nil {
            preparedVolume != nil
        } else {
            BlackHoleGainStaging.prepareVirtualOutput(
                physicalDevice: physicalOutput.id,
                virtualDevice: blackHoleDevice.id,
                read: Self.outputVolumeState,
                hasVolumeControl: Self.hasOutputVolumeProperty,
                write: { state, deviceID in
                    Self.applyOutputVolumeState(
                        state,
                        replacing: Self.outputVolumeState(for: deviceID),
                        to: deviceID
                    )
                }
            )
        }
        guard virtualVolumeReady else {
            activeInputUID = nil
            activeOutputUID = nil
            DiagnosticEventStore.shared.record(
                "routing.enable.failed",
                details: ["backend": "blackHole", "reason": "virtualVolume"]
            )
            return false
        }

        let engine = CoreAudioEngine.shared
        engine.stop()
        guard !engine.isRunning else {
            activeInputUID = nil
            activeOutputUID = nil
            DiagnosticEventStore.shared.record("routing.enable.failed", details: ["reason": "engineStop"])
            return false
        }
        if preservedVirtualVolume == nil, !setAsDefaultOutputDevice(blackHoleDevice) {
            activeInputUID = nil
            activeOutputUID = nil
            DiagnosticEventStore.shared.record(
                "routing.enable.failed",
                details: ["backend": "blackHole", "reason": "defaultOutput"]
            )
            return false
        }
        removeBlackHoleVolumeListeners()
        engine.setup(
            inputDevice: blackHoleDevice.id,
            outputDevice: physicalOutput.id,
            preferredSampleRate: preferredSampleRate
        )
        AudioEngine.shared.reapplyCurrentFilters()

        let expectedVolume = preparedVolume ?? preservedVirtualVolume
        if let expectedVolume {
            let volumeRestored = BlackHoleGainStaging.prepareVirtualOutput(
                physicalDevice: physicalOutput.id,
                virtualDevice: blackHoleDevice.id,
                preserving: expectedVolume,
                read: Self.outputVolumeState,
                hasVolumeControl: Self.hasOutputVolumeProperty,
                write: { state, deviceID in
                    Self.applyOutputVolumeState(
                        state,
                        replacing: Self.outputVolumeState(for: deviceID),
                        to: deviceID
                    )
                }
            )
            guard volumeRestored else {
                DiagnosticEventStore.shared.record("routing.enable.failed", details: ["reason": "virtualVolumeRestore"])
                activeBackend = .blackHole
                disableEQRouting(persistEnabledState: persistEnabledStateOnFailure)
                return false
            }
        }

        guard engine.start() else {
            DiagnosticEventStore.shared.record("routing.enable.failed", details: ["reason": "engineStart"])
            errorLog("Core Audio Engine failed to start; restoring system output", category: .routing)
            activeBackend = .blackHole
            disableEQRouting(persistEnabledState: persistEnabledStateOnFailure)
            return false
        }

        if !(preservesPreUnityVolume && preUnityPhysicalOutputVolume?.uid == physicalOutput.uid) {
            let capturedPreUnityPhysicalVolume = Self.outputVolumeState(for: physicalOutput.id)
            preUnityPhysicalOutputVolume = capturedPreUnityPhysicalVolume.map { (physicalOutput.uid, $0) }
        }
        let physicalUnityReady = BlackHoleGainStaging.setPhysicalOutputToUnity(
            physicalOutput.id,
            read: Self.outputVolumeState,
            hasVolumeControl: Self.hasOutputVolumeProperty,
            write: { state, deviceID in
                Self.applyOutputVolumeState(
                    state,
                    replacing: Self.outputVolumeState(for: deviceID),
                    to: deviceID
                )
            }
        )
        DiagnosticEventStore.shared.record(
            "routing.blackHoleGainStaging",
            details: [
                "physicalUnity": "\(physicalUnityReady)",
                "virtualVolume": "\(virtualVolumeReady)"
            ]
        )
        guard physicalUnityReady else {
            DiagnosticEventStore.shared.record(
                "routing.enable.failed",
                details: ["backend": "blackHole", "reason": "physicalUnity"]
            )
            activeBackend = .blackHole
            disableEQRouting(persistEnabledState: persistEnabledStateOnFailure)
            return false
        }

        activeBackend = .blackHole
        guard installBlackHoleVolumeListeners(
            deviceID: blackHoleDevice.id, expectedVolume: expectedVolume
        ) else {
            DiagnosticEventStore.shared.record("routing.enable.failed", details: ["reason": "volumeListeners"])
            disableEQRouting(persistEnabledState: persistEnabledStateOnFailure)
            return false
        }
        guard installBlackHoleSampleRateListeners(input: blackHoleDevice.id, output: physicalOutput.id) else {
            DiagnosticEventStore.shared.record("routing.enable.failed", details: ["reason": "sampleRateListeners"])
            disableEQRouting(persistEnabledState: persistEnabledStateOnFailure)
            return false
        }

        DiagnosticEventStore.shared.record(
            "routing.enable.succeeded",
            details: ["backend": "blackHole", "outputKind": diagnosticDeviceKind(physicalOutput)]
        )

        dlog(
            "EQ routing active: System → BlackHole → CoreAudio+EQ → \(physicalOutput.name) (~20-25ms latency)",
            level: .info,
            category: .routing
        )
        return true
    }

    private func stopActiveBackendForRestart(restoreSystemOutput: Bool = true) -> Bool {
        let previousBackend = activeBackend
        if #available(macOS 14.4, *), let nativeEngine = processTapEngineStorage as? ProcessTapEngine {
            nativeEngine.stop()
        }
        CoreAudioEngine.shared.stop()
        guard !CoreAudioEngine.shared.isRunning else { return false }
        removeBlackHoleVolumeListeners()
        NativeVolumeControl.shared.stop()
        processTapEngineStorage = nil
        nativeBufferApplication = nil
        if previousBackend == .blackHole, restoreSystemOutput {
            restoreOriginalSystemOutputDevice()
        }
        activeBackend = .none
        activeInputUID = nil
        activeOutputUID = nil
        return true
    }

    private func showSetupInstructions(blackHole: AudioDevice, scarlett: AudioDevice) {
        let alert = NSAlert()
        alert.messageText = LocalizationManager.shared.localized(.eqRoutingSetupRequired)
        alert.informativeText = String(
            format: LocalizationManager.shared.localized(.eqRoutingSetupInstructions),
            scarlett.name
        )
        alert.alertStyle = .informational
        alert.addButton(withTitle: LocalizationManager.shared.localized(.openAudioMIDISetupButton))
        alert.addButton(withTitle: LocalizationManager.shared.localized(.testAudioButton))
        alert.addButton(withTitle: LocalizationManager.shared.localized(.cancel))

        let response = alert.runModal()

        switch response {
        case .alertFirstButtonReturn:
            // Відкриваємо Audio MIDI Setup
            let audioMIDIURL = URL(fileURLWithPath: "/Applications/Utilities/Audio MIDI Setup.app")
            dlog("🔧 Opening Audio MIDI Setup at: \(audioMIDIURL.path)", category: .general)

            // Метод 1: NSWorkspace.shared.open
            let success = NSWorkspace.shared.open(audioMIDIURL)
            if success {
                dlog("✅ Audio MIDI Setup opened successfully", category: .general)
            } else {
                dlog("❌ NSWorkspace failed", category: .general)

                // Метод 2: Process з /usr/bin/open
                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
                process.arguments = ["-a", "Audio MIDI Setup"]

                do {
                    try process.run()
                    process.waitUntilExit()
                    if process.terminationStatus == 0 {
                        dlog("✅ Audio MIDI Setup opened via /usr/bin/open", category: .general)
                    } else {
                        dlog("❌ /usr/bin/open failed with status: \(process.terminationStatus)", category: .general)
                    }
                } catch {
                    dlog("❌ Process failed: \(error)", category: .general)

                    // Метод 3: Прямий шлях до .app
                    let directProcess = Process()
                    directProcess.executableURL = audioMIDIURL
                    do {
                        try directProcess.run()
                        dlog("✅ Audio MIDI Setup opened via direct execution", category: .general)
                    } catch {
                        dlog("❌ Direct execution failed: \(error)", category: .general)
                        dlog("💡 Please manually open: Applications → Utilities → Audio MIDI Setup", category: .general)
                    }
                }
            }

        case .alertSecondButtonReturn:
            // Тестуємо аудіо
            testAudioRouting()

        default:
            break
        }
    }

    func testAudioRouting() {
        guard !isTestHost else { return }
        dlog("🔊 Testing audio routing...", category: .general)

        Task { @MainActor in
            // Refresh device list
            dlog("🔄 Refreshing device list...", category: .general)
            await refreshDevices()
            guard !isTestHost else { return }

            // Find BlackHole and a physical output
            guard let blackHoleInput = inputDevices.first(where: { $0.name.lowercased().contains("blackhole") }) else {
                dlog("❌ BlackHole not found. Please install BlackHole 2ch.", category: .general)
                return
            }
            guard let physicalOutput = findBestPhysicalOutputDevice() else {
                dlog("❌ No physical output device found.", category: .general)
                return
            }

            // Route system output to BlackHole and start CoreAudioEngine
            guard setAsDefaultOutputDevice(blackHoleInput) else {
                errorLog("Cannot set BlackHole as default output for test routing", category: .routing)
                return
            }
            CoreAudioEngine.shared.setup(
                inputDevice: blackHoleInput.id,
                outputDevice: physicalOutput.id
            )
            AudioEngine.shared.reapplyCurrentFilters()
            guard CoreAudioEngine.shared.start() else {
                errorLog("Cannot start test routing", category: .routing)
                restoreOriginalSystemOutputDevice()
                return
            }

            dlog("🎛️ Test routing configured", category: .general)
            dlog("   Audio flows: System → BlackHole → CoreAudioEngine → \(physicalOutput.name)", category: .general)
        }
    }

    func disableEQRouting(persistEnabledState: Bool = true) {
        guard !isTestHost else { return }
        routingStartFailed = false
        routingSessionID = UUID()
        let hadPendingIntent = metadataRetry.isPending || wakeRecovery.isSuspended
        metadataRetry.cancel()
        if hadPendingIntent {
            AudioEngine.shared.cancelDeferredEnableWithoutClearingIntent()
        }
        let previousBackend = activeBackend
        DiagnosticEventStore.shared.record(
            "routing.disable.request",
            details: [
                "backend": previousBackend.rawValue,
                "persistEnabledState": "\(persistEnabledState)"
            ]
        )
        dlog(
            "Disabling EQ routing, restoring to: \(originalSystemOutputDevice?.name ?? "Unknown")",
            level: .info,
            category: .routing
        )

        // Drop any pending wake restart — routing is off on purpose now.
        wakeRecovery.cancel()
        removeBlackHoleVolumeListeners()
        NativeVolumeControl.shared.stop()
        if #available(macOS 14.4, *), let nativeEngine = processTapEngineStorage as? ProcessTapEngine {
            nativeEngine.stop()
        }
        processTapEngineStorage = nil
        nativeBufferApplication = nil
        activeInputUID = nil
        activeOutputUID = nil
        activeBackend = .none

        // Keep the enabled flag in sync even when this runs from an automatic
        // recovery path (device vanished) rather than the user's toggle —
        // otherwise the menu bar keeps claiming EQ is on after routing died.
        CoreAudioEngine.shared.setEnabled(false)
        if persistEnabledState {
            UserDefaults.standard.set(false, forKey: "eqWasEnabled")
        }

        // Stop CoreAudioEngine
        if CoreAudioEngine.shared.releaseDeviceResources() {
            CoreAudioEngine.shared.restoreDeviceSampleRates()
        }

        if previousBackend == .blackHole {
            restoreOriginalSystemOutputDevice()
        }
    }

    @discardableResult
    func setAsDefaultOutputDevice(_ device: AudioDevice, showAlertOnFailure: Bool = true) -> Bool {
        guard !isTestHost else { return false }
        defaultOutputRequestGeneration &+= 1
        let requestGeneration = defaultOutputRequestGeneration
        var propertyAddress = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )

        var deviceID = device.id
        let dataSize = UInt32(MemoryLayout<AudioDeviceID>.size)

        let status = AudioObjectSetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &propertyAddress,
            0,
            nil,
            dataSize,
            &deviceID
        )

        if status == noErr {
            DiagnosticEventStore.shared.record(
                "routing.defaultOutput.requested",
                details: ["outputKind": diagnosticDeviceKind(device), "result": "success"]
            )
            dlog("Set default output to: \(device.name)", category: .routing)

            // Verify the change actually happened
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                guard let self,
                      DefaultOutputVerificationPolicy.shouldVerify(
                          requestGeneration: requestGeneration,
                          currentGeneration: self.defaultOutputRequestGeneration
                      ) else { return }
                var checkAddress = AudioObjectPropertyAddress(
                    mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                    mScope: kAudioObjectPropertyScopeGlobal,
                    mElement: kAudioObjectPropertyElementMain
                )
                var currentDeviceID: AudioDeviceID = 0
                var size = UInt32(MemoryLayout<AudioDeviceID>.size)

                let readStatus = AudioObjectGetPropertyData(
                    AudioObjectID(kAudioObjectSystemObject),
                    &checkAddress,
                    0,
                    nil,
                    &size,
                    &currentDeviceID
                )
                if readStatus == noErr {
                    if currentDeviceID != device.id {
                        DiagnosticEventStore.shared.record(
                            "routing.defaultOutput.verified",
                            details: ["result": "mismatch"]
                        )
                        dlog(
                            "System output did NOT switch to \(device.name) (got \(currentDeviceID), expected \(device.id))",
                            level: .warning,
                            category: .routing
                        )
                        self.showManualSetupAlert(targetDevice: device.name)
                        if DefaultOutputVerificationPolicy.shouldRecoverStuckVirtualOutput(
                            activeBackend: self.activeBackend,
                            activeOutputUID: self.activeOutputUID,
                            targetUID: device.uid,
                            observedSystemOutputID: currentDeviceID,
                            virtualOutputID: self.blackHoleOutputDevice()?.id
                        ) {
                            self.recoverStuckVirtualDefaultOutput(target: device)
                        } else if DefaultOutputVerificationPolicy.shouldAbortUnroutedBlackHole(
                            activeBackend: self.activeBackend,
                            activeInputUID: self.activeInputUID,
                            targetUID: device.uid,
                            observedSystemOutputID: currentDeviceID,
                            virtualOutputID: self.blackHoleOutputDevice()?.id,
                            targetDeviceID: device.id
                        ) {
                            self.abortUnroutedBlackHole()
                        }
                    } else {
                        DiagnosticEventStore.shared.record(
                            "routing.defaultOutput.verified",
                            details: ["result": "success"]
                        )
                        dlog("Verified: System output is now \(device.name)", category: .routing)
                    }
                } else {
                    DiagnosticEventStore.shared.record(
                        "routing.defaultOutput.verified",
                        details: ["result": "readFailed", "status": "\(readStatus)"]
                    )
                    dlog(
                        "Failed to verify system output switch to \(device.name): \(readStatus)",
                        level: .warning,
                        category: .routing
                    )
                    if DefaultOutputVerificationPolicy.shouldAbortUnroutedBlackHole(
                        activeBackend: self.activeBackend,
                        activeInputUID: self.activeInputUID,
                        targetUID: device.uid,
                        observedSystemOutputID: nil,
                        virtualOutputID: self.blackHoleOutputDevice()?.id,
                        targetDeviceID: device.id
                    ) {
                        self.showManualSetupAlert(targetDevice: device.name)
                        self.abortUnroutedBlackHole()
                    }
                }
            }
        } else {
            DiagnosticEventStore.shared.record(
                "routing.defaultOutput.requested",
                details: ["outputKind": diagnosticDeviceKind(device), "result": "failed", "status": "\(status)"]
            )
            errorLog("Failed to set default output: \(status)", category: .routing)
            if showAlertOnFailure {
                self.showManualSetupAlert(targetDevice: device.name)
            }
            return false
        }
        return true
    }

    private func recoverStuckVirtualDefaultOutput(target: AudioDevice) {
        let virtualVolume = blackHoleOutputDevice().flatMap { Self.outputVolumeState(for: $0.id) }
        guard stopActiveBackendForRestart(restoreSystemOutput: false) else { return }
        if backendPreference == .automatic,
           startBlackHoleRouting(
               output: target,
               persistEnabledStateOnFailure: false,
               preservedVirtualVolume: virtualVolume
           ) {
            return
        }
        restoreOriginalSystemOutputDevice()
        AudioEngine.shared.cancelDeferredEnableWithoutClearingIntent()
    }

    private func abortUnroutedBlackHole() {
        let stagedPhysical = activeOutputUID.flatMap { uid in
            outputDevices.first(where: { $0.uid == uid })
        }
        let savedPreUnity = preUnityPhysicalOutputVolume
        let restoredUID = originalSystemOutputDevice?.uid
            ?? UserDefaults.standard.string(forKey: originalOutputUIDKey)
        disableEQRouting(persistEnabledState: false)
        preUnityPhysicalOutputVolume = nil
        if let stagedPhysical,
           stagedPhysical.uid != restoredUID {
            _ = restoreVolume(to: stagedPhysical, from: blackHoleOutputDevice(), fallback: savedPreUnity)
        }
        AudioEngine.shared.cancelDeferredEnableWithoutClearingIntent()
    }

    // MARK: - System Output Device Management

    private func saveCurrentSystemOutputDevice() {
        guard let device = currentSystemOutputDevice() else { return }

        // Never save BlackHole as the "original" output. If a previous session
        // crashed while routing, the system default is already BlackHole, and
        // saving it would make restore a no-op — leaving the user with no sound.
        if device.name.lowercased().contains(AppConstants.DeviceNames.blackHoleLowercase) {
            DiagnosticEventStore.shared.record("routing.originalOutput.recovered")
            dlog("System default is BlackHole; recovering original from persisted UID", category: .routing)
            if let savedUID = UserDefaults.standard.string(forKey: originalOutputUIDKey),
               let recovered = outputDevices.first(where: { $0.uid == savedUID }) {
                originalSystemOutputDevice = recovered
            }
            return
        }

        originalSystemOutputDevice = device
        UserDefaults.standard.set(device.uid, forKey: originalOutputUIDKey)
        DiagnosticEventStore.shared.record(
            "routing.originalOutput.saved",
            details: ["outputKind": diagnosticDeviceKind(device)]
        )
        dlog("Saved original system output: \(device.name)", category: .routing)
    }

    private func currentSystemOutputDeviceID() -> AudioDeviceID? {
        var propertyAddress = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )

        var deviceID: AudioDeviceID = 0
        var dataSize = UInt32(MemoryLayout<AudioDeviceID>.size)

        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &propertyAddress,
            0,
            nil,
            &dataSize,
            &deviceID
        )

        guard status == noErr else { return nil }
        return deviceID
    }

    private func currentSystemOutputDevice() -> AudioDevice? {
        guard let deviceID = currentSystemOutputDeviceID() else { return nil }
        return outputDevices.first(where: { $0.id == deviceID })
    }

    private func currentSystemInputDevice() -> AudioDevice? {
        var propertyAddress = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var deviceID: AudioDeviceID = 0
        var dataSize = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &propertyAddress,
            0,
            nil,
            &dataSize,
            &deviceID
        ) == noErr else { return nil }
        return inputDevices.first(where: { $0.id == deviceID })
    }

    @discardableResult
    func restoreOriginalSystemOutputDevice() -> AudioDevice? {
        guard !isTestHost else { return nil }
        defer { preUnityPhysicalOutputVolume = nil }
        // Only attempt a device that is actually enumerated right now — trying
        // one that just vanished (e.g. the USB DAC we're disabling EQ because
        // of) always fails and pops the "manual setup required" alert for a
        // routine unplug instead of a real problem.
        var candidates: [AudioDevice] = []
        if let originalDevice = originalSystemOutputDevice,
           let currentDevice = outputDevices.first(where: { $0.uid == originalDevice.uid }) {
            candidates.append(currentDevice)
        }
        if let savedUID = UserDefaults.standard.string(forKey: originalOutputUIDKey),
           let recovered = outputDevices.first(where: {
               $0.uid == savedUID &&
                   !$0.name.lowercased().contains(AppConstants.DeviceNames.blackHoleLowercase)
           }),
           !candidates.contains(where: { $0.uid == recovered.uid }) {
            candidates.append(recovered)
        }
        if let physical = findBestPhysicalOutputDevice(),
           !candidates.contains(where: { $0.uid == physical.uid }) {
            candidates.append(physical)
        }
        guard !candidates.isEmpty else {
            dlog(
                "No original system output device saved and no physical fallback found",
                level: .warning,
                category: .routing
            )
            return nil
        }
        for candidate in candidates {
            dlog("Restoring original system output: \(candidate.name)", category: .routing)
            if restoreSystemOutput(to: candidate, showAlertOnFailure: false) {
                return candidate
            }
        }
        if let first = candidates.first {
            showManualSetupAlert(targetDevice: first.name)
        }
        return nil
    }

    @discardableResult
    private func restoreSystemOutput(to device: AudioDevice, showAlertOnFailure: Bool = true) -> Bool {
        let fallback = preUnityPhysicalOutputVolume
        if restoreVolume(to: device, from: blackHoleOutputDevice(), fallback: fallback),
           fallback?.uid == device.uid {
            preUnityPhysicalOutputVolume = nil
        }
        return setAsDefaultOutputDevice(device, showAlertOnFailure: showAlertOnFailure)
    }

    @discardableResult
    private func restoreVolume(
        to device: AudioDevice,
        from blackHole: AudioDevice?,
        fallback: (uid: String, state: OutputVolumeState)?
    ) -> Bool {
        let fallbackState = fallback?.uid == device.uid ? fallback?.state : nil
        let restored = OutputVolumeFallbackRestore.restore(
            deviceID: device.id,
            virtualID: blackHole?.id,
            fallback: fallbackState,
            transfer: { [weak self] sourceID, destinationID in
                guard let self,
                      let source = outputDevices.first(where: { $0.id == sourceID }),
                      let destination = outputDevices.first(where: { $0.id == destinationID }) else {
                    return false
                }
                return transferOutputVolume(from: source, to: destination)
            },
            read: Self.outputVolumeState,
            write: { state, observed, deviceID in
                Self.applyOutputVolumeState(state, replacing: observed, to: deviceID)
            }
        )
        if !restored, blackHole != nil || fallbackState != nil {
            DiagnosticEventStore.shared.record(
                "routing.volumeRestore.failed",
                details: [
                    "outputKind": diagnosticDeviceKind(device),
                    "hadPreUnityFallback": "\(fallbackState != nil)"
                ]
            )
            dlog(
                "Failed to restore output volume for \(device.name)",
                level: .warning,
                category: .routing
            )
        }
        return restored
    }

    private func blackHoleOutputDevice() -> AudioDevice? {
        outputDevices.first {
            $0.name.lowercased().contains(AppConstants.DeviceNames.blackHoleLowercase)
        }
    }

    @discardableResult
    private func transferOutputVolume(from source: AudioDevice, to destination: AudioDevice) -> Bool {
        let fallback = destination.name.lowercased().contains(AppConstants.DeviceNames.blackHoleLowercase)
            ? OutputVolumeState(scalar: 1, isMuted: false)
            : nil
        let sourceState = Self.outputVolumeState(for: source.id)
        let state = sourceState ?? fallback
        let didTransfer = OutputVolumeTransfer.transfer(
            from: source.id,
            to: destination.id,
            read: Self.outputVolumeState,
            write: { state, deviceID in
                Self.applyOutputVolumeState(
                    state,
                    replacing: Self.outputVolumeState(for: deviceID),
                    to: deviceID
                )
            },
            fallback: fallback
        )
        var details = [
            "destinationKind": diagnosticDeviceKind(destination),
            "result": didTransfer ? "success" : "notApplied",
            "sourceKind": diagnosticDeviceKind(source),
            "sourceSoftwareVolume": sourceState == nil ? "unavailable" : "available",
            "usedMaximumFallback": "\(sourceState == nil && fallback != nil)"
        ]
        if let state {
            details["requestedScalar"] = String(format: "%.3f", state.scalar)
            details["requestedMute"] = state.isMuted.map { String($0) } ?? "unavailable"
        }
        DiagnosticEventStore.shared.record("routing.volumeTransfer", details: details)
        if didTransfer {
            dlog(
                "Copied output volume from \(source.name) to \(destination.name)",
                category: .routing
            )
        }
        return didTransfer
    }

    func diagnosticSummary() -> String {
        guard !isTestHost else { return "Test host routing is isolated" }
        let systemInput = currentSystemInputDevice()
        let systemOutput = currentSystemOutputDevice()
        let blackHole = blackHoleOutputDevice()
        let blackHoleVolume = blackHole.flatMap { Self.outputVolumeState(for: $0.id) }
        let blackHoleSettable = blackHole.map { Self.outputVolumeIsSettable(for: $0.id) } ?? false
        let physicalVolume = selectedOutputDevice.flatMap { Self.outputVolumeState(for: $0.id) }
        let physicalAlive = selectedOutputDevice.flatMap { Self.deviceIsAlive($0.id) }
        let selectedOutputPresent = selectedOutputDevice.map { selected in
            outputDevices.contains(where: { $0.uid == selected.uid && $0.id == selected.id })
        } ?? false
        let core = CoreAudioEngine.shared

        return """
        Routing active: \(isRoutingActive)
        Active backend: \(activeBackend.rawValue)
        Backend preference: \(backendPreference.rawValue)
        System input kind: \(diagnosticDeviceKind(systemInput))
        System output kind: \(diagnosticDeviceKind(systemOutput))
        Selected output kind: \(diagnosticDeviceKind(selectedOutputDevice))
        System output matches BlackHole: \(systemOutput?.id == blackHole?.id && blackHole != nil)
        Engine input matches BlackHole: \(core.currentInputDeviceID == blackHole?.id && blackHole != nil)
        Engine output matches selected device: \(core.currentOutputDeviceID == selectedOutputDevice?.id && selectedOutputDevice != nil)
        Selected output present: \(selectedOutputPresent)
        Selected output alive: \(physicalAlive.map { String($0) } ?? "unavailable")
        Selected output volume readable: \(physicalVolume != nil)
        Selected output scalar: \(physicalVolume.map { String(format: "%.3f", $0.scalar) } ?? "unavailable")
        Selected output muted: \(physicalVolume?.isMuted.map { String($0) } ?? "unavailable")
        BlackHole detected: \(blackHoleDetected)
        BlackHole volume readable: \(blackHoleVolume != nil)
        BlackHole volume settable: \(blackHoleSettable)
        BlackHole scalar: \(blackHoleVolume.map { String(format: "%.3f", $0.scalar) } ?? "unavailable")
        BlackHole muted: \(blackHoleVolume?.isMuted.map { String($0) } ?? "unavailable")
        """
    }

    private static func deviceIsAlive(_ deviceID: AudioDeviceID) -> Bool? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceIsAlive,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectHasProperty(deviceID, &address) else { return nil }
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &value) == noErr else { return nil }
        return value != 0
    }

    nonisolated private static func outputVolumeIsSettable(for deviceID: AudioDeviceID) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyVolumeScalar,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var isSettable: DarwinBoolean = false
        return AudioObjectHasProperty(deviceID, &address) &&
            AudioObjectIsPropertySettable(deviceID, &address, &isSettable) == noErr &&
            isSettable.boolValue
    }

    private static func readBlackHoleVolume(_ deviceID: AudioDeviceID) -> NativeVolumeState? {
        BlackHoleGainStaging.transferredNativeVolume(outputVolumeState(for: deviceID)) {
            readBlackHoleDecibels(deviceID)
        }
    }

    private static func readBlackHoleNativeHandoff(
        deviceID: AudioDeviceID,
        outputUID: String
    ) -> BackendVolumeHandoff? {
        let probe = outputVolumeReadProbe(for: deviceID)
        let live = probe.scalar.flatMap { OutputVolumeState(scalar: $0, isMuted: probe.isMuted) }
        return BlackHoleGainStaging.transferredNativeHandoff(
            outputUID: outputUID,
            live: live,
            liveMuted: probe.isMuted,
            readDecibels: { readBlackHoleDecibels(deviceID) }
        )
    }

    nonisolated private static func readBlackHoleDecibelVolume(_ deviceID: AudioDeviceID) -> NativeVolumeState? {
        guard let decibels = readBlackHoleDecibels(deviceID) else { return nil }
        return NativeVolumeState(decibels: decibels, isMuted: false)
    }

    private static func applyBlackHoleVolume(
        _ volume: NativeVolumeState, to deviceID: AudioDeviceID
    ) -> OutputVolumeState? {
        BlackHoleGainStaging.prepareTransferredVolume(
            volume,
            minimumDecibels: minimumBlackHoleVolumeDecibels(deviceID),
            read: { outputVolumeState(for: deviceID) },
            readDecibels: { readBlackHoleDecibels(deviceID) },
            writeDecibels: { value in
                var address = blackHoleDecibelAddress
                let size = UInt32(MemoryLayout<Float>.size)
                var decibels = value
                return AudioObjectSetPropertyData(deviceID, &address, 0, nil, size, &decibels) == noErr
            },
            write: { applyOutputVolumeState($0, replacing: $1, to: deviceID) }
        )
    }

    private static var blackHoleDecibelAddress: AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyVolumeDecibels,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
    }

    private static func minimumBlackHoleVolumeDecibels(_ deviceID: AudioDeviceID) -> Float? {
        var address = blackHoleDecibelAddress
        address.mSelector = kAudioDevicePropertyVolumeRangeDecibels
        var range = AudioValueRange()
        var size = UInt32(MemoryLayout<AudioValueRange>.size)
        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &range) == noErr,
              size == MemoryLayout<AudioValueRange>.size,
              range.mMinimum.isFinite, range.mMinimum <= 0 else { return nil }
        return Float(range.mMinimum)
    }

    private static func readBlackHoleDecibels(_ deviceID: AudioDeviceID) -> Float? {
        var address = blackHoleDecibelAddress
        var value: Float = 0
        var size = UInt32(MemoryLayout<Float>.size)
        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &value) == noErr,
              size == MemoryLayout<Float>.size, value.isFinite else { return nil }
        return value
    }

    nonisolated private static func hasOutputVolumeProperty(for deviceID: AudioDeviceID) -> Bool {
        var volumeAddress = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyVolumeScalar,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        return AudioObjectHasProperty(deviceID, &volumeAddress)
    }

    nonisolated private static func outputVolumeReadProbe(
        for deviceID: AudioDeviceID
    ) -> (scalar: Float?, isMuted: Bool?) {
        var scalar: Float?
        if hasOutputVolumeProperty(for: deviceID) {
            var volumeAddress = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyVolumeScalar,
                mScope: kAudioObjectPropertyScopeOutput,
                mElement: kAudioObjectPropertyElementMain
            )
            var rawScalar: Float = 0
            var volumeSize = UInt32(MemoryLayout<Float>.size)
            if AudioObjectGetPropertyData(
                deviceID,
                &volumeAddress,
                0,
                nil,
                &volumeSize,
                &rawScalar
            ) == noErr,
                volumeSize == MemoryLayout<Float>.size,
                rawScalar.isFinite {
                scalar = rawScalar
            }
        }

        var muteAddress = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyMute,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var muteValue: UInt32 = 0
        var muteSize = UInt32(MemoryLayout<UInt32>.size)
        let isMuted: Bool? = if AudioObjectHasProperty(deviceID, &muteAddress),
                                AudioObjectGetPropertyData(
                                    deviceID,
                                    &muteAddress,
                                    0,
                                    nil,
                                    &muteSize,
                                    &muteValue
                                ) == noErr,
                                muteSize == MemoryLayout<UInt32>.size {
            muteValue != 0
        } else {
            nil
        }

        return (scalar, isMuted)
    }

    nonisolated private static func readHeldVirtualVolume(
        for deviceID: AudioDeviceID,
        merging held: OutputVolumeState?
    ) -> OutputVolumeState? {
        let probe = outputVolumeReadProbe(for: deviceID)
        return BlackHoleGainStaging.mergedPartialVolume(scalar: probe.scalar, isMuted: probe.isMuted, held: held)
    }

    nonisolated private static func outputVolumeState(for deviceID: AudioDeviceID) -> OutputVolumeState? {
        let probe = outputVolumeReadProbe(for: deviceID)
        guard let scalar = probe.scalar else { return nil }
        return OutputVolumeState(scalar: scalar, isMuted: probe.isMuted)
    }

    nonisolated private static func applyOutputVolumeState(
        _ state: OutputVolumeState,
        replacing observed: OutputVolumeState? = nil,
        to deviceID: AudioDeviceID
    ) -> Bool {
        if BlackHoleVolumeChangePolicy.needsVolumeWrite(from: observed, to: state) {
            var volumeAddress = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyVolumeScalar,
                mScope: kAudioObjectPropertyScopeOutput,
                mElement: kAudioObjectPropertyElementMain
            )
            var canSetVolume: DarwinBoolean = false
            guard AudioObjectHasProperty(deviceID, &volumeAddress),
                  AudioObjectIsPropertySettable(deviceID, &volumeAddress, &canSetVolume) == noErr,
                  canSetVolume.boolValue else { return false }

            var scalar = state.scalar
            let volumeSize = UInt32(MemoryLayout<Float>.size)
            guard AudioObjectSetPropertyData(
                deviceID,
                &volumeAddress,
                0,
                nil,
                volumeSize,
                &scalar
            ) == noErr else { return false }
        }

        guard BlackHoleVolumeChangePolicy.needsMuteWrite(from: observed, to: state),
              let isMuted = state.isMuted else { return true }
        var muteAddress = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyMute,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var canSetMute: DarwinBoolean = false
        guard AudioObjectHasProperty(deviceID, &muteAddress) else { return true }
        guard AudioObjectIsPropertySettable(deviceID, &muteAddress, &canSetMute) == noErr,
              canSetMute.boolValue else { return false }

        var muteValue: UInt32 = isMuted ? 1 : 0
        let muteSize = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectSetPropertyData(
            deviceID,
            &muteAddress,
            0,
            nil,
            muteSize,
            &muteValue
        ) == noErr
    }

    private func installBlackHoleVolumeListeners(
        deviceID: AudioDeviceID, expectedVolume: OutputVolumeState? = nil
    ) -> Bool {
        removeBlackHoleVolumeListeners()
        let generation = blackHoleVolumeGeneration
        monitoredBlackHoleDeviceID = deviceID
        expectedBlackHoleOutputVolume = expectedVolume ?? Self.outputVolumeState(for: deviceID)
        guard expectedBlackHoleOutputVolume != nil else {
            removeBlackHoleVolumeListeners()
            return false
        }

        let selectors = [kAudioDevicePropertyVolumeScalar, kAudioDevicePropertyMute]
        let scopes = [kAudioObjectPropertyScopeInput, kAudioObjectPropertyScopeOutput]
        var monitorsOutputVolume = false

        for selector in selectors {
            for scope in scopes {
                var address = AudioObjectPropertyAddress(
                    mSelector: selector,
                    mScope: scope,
                    mElement: kAudioObjectPropertyElementMain
                )
                guard AudioObjectHasProperty(deviceID, &address) else { continue }

                let listener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
                    Task { @MainActor [weak self] in
                        guard let self, self.blackHoleVolumeGeneration == generation,
                              self.monitoredBlackHoleDeviceID == deviceID else { return }
                        self.handleBlackHoleVolumeChange(scope: scope)
                    }
                }
                let status = AudioObjectAddPropertyListenerBlock(deviceID, &address, DispatchQueue.main, listener)
                if status == noErr {
                    if selector == kAudioDevicePropertyVolumeScalar, scope == kAudioObjectPropertyScopeOutput {
                        monitorsOutputVolume = true
                    }
                    blackHoleVolumeListeners.append(
                        AudioPropertyListenerRegistration(deviceID: deviceID, address: address, block: listener)
                    )
                } else {
                    dlog(
                        "Could not monitor BlackHole volume property: \(status)",
                        level: .warning,
                        category: .routing
                    )
                    removeBlackHoleVolumeListeners()
                    return false
                }
            }
        }
        guard monitorsOutputVolume else {
            removeBlackHoleVolumeListeners()
            return false
        }
        if let expectedVolume {
            guard Self.applyOutputVolumeState(
                expectedVolume, replacing: Self.outputVolumeState(for: deviceID), to: deviceID
            ), let observed = Self.outputVolumeState(for: deviceID),
            BlackHoleGainStaging.matches(observed, expected: expectedVolume) else {
                removeBlackHoleVolumeListeners()
                return false
            }
            expectedBlackHoleOutputVolume = observed
            blackHoleInputVolumeEchoGuard.beginRecovery(at: DispatchTime.now().uptimeNanoseconds)
        }
        return true
    }

    private func installBlackHoleSampleRateListeners(input: AudioDeviceID, output: AudioDeviceID) -> Bool {
        removeBlackHoleSampleRateListeners()
        let generation = sampleRateRecovery.generation
        for deviceID in Set([input, output]) {
            var address = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyNominalSampleRate,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.handleBlackHoleSampleRateChange(deviceID: deviceID, generation: generation)
                }
            }
            let status = AudioObjectAddPropertyListenerBlock(deviceID, &address, DispatchQueue.main, block)
            guard status == noErr else {
                dlog("Could not monitor sample rate: \(status)", level: .error, category: .routing)
                removeBlackHoleSampleRateListeners()
                return false
            }
            blackHoleSampleRateListeners.append(
                AudioPropertyListenerRegistration(deviceID: deviceID, address: address, block: block)
            )
        }
        let engine = CoreAudioEngine.shared
        guard sampleRateRecovery.reconcile(
            rates: engine.deviceSampleRates(),
            currentRate: engine.processingSampleRate,
            restart: { self.handleBlackHoleSampleRateChange(deviceID: nil, generation: generation) }
        ) else {
            dlog("Could not verify monitored sample rates", level: .error, category: .routing)
            removeBlackHoleSampleRateListeners()
            return false
        }
        return true
    }

    private func handleBlackHoleSampleRateChange(deviceID: AudioDeviceID?, generation: UInt64) {
        guard !isTestHost else { return }
        sampleRateRecovery.schedule(generation: generation) { [weak self] in
            guard let self, self.activeBackend == .blackHole, CoreAudioEngine.shared.isRunning else { return }
            let engine = CoreAudioEngine.shared
            let rates = engine.deviceSampleRates()
            if rates?.matches(engine.processingSampleRate) == true { return }
            let changedRate = deviceID.flatMap { engine.getDeviceSampleRate($0) }
            let rate = rates?.recoveryRate(current: engine.processingSampleRate, changed: changedRate)
            self.enableEQRouting(forceRestart: true, reason: .sampleRateChanged, blackHoleSampleRate: rate)
        }
    }

    private func removeBlackHoleSampleRateListeners() {
        sampleRateRecovery.cancel()
        var failed: [AudioPropertyListenerRegistration] = []
        for registration in blackHoleSampleRateListeners {
            var address = registration.address
            let status = AudioObjectRemovePropertyListenerBlock(
                registration.deviceID, &address, DispatchQueue.main, registration.block
            )
            if status != noErr {
                dlog("Could not remove sample rate listener: \(status)", level: .warning, category: .routing)
                failed.append(registration)
            }
        }
        blackHoleSampleRateListeners = failed
    }

    private func removeBlackHoleVolumeListeners() {
        blackHoleVolumeGeneration &+= 1
        removeBlackHoleSampleRateListeners()
        blackHoleVolumeChangeTask?.cancel()
        blackHoleVolumeChangeTask = nil
        pendingBlackHoleVolumeChangeScopes.removeAll()
        expectedBlackHoleOutputVolume = nil
        blackHoleInputVolumeEchoGuard.reset()
        monitoredBlackHoleDeviceID = nil

        var failed: [AudioPropertyListenerRegistration] = []
        for registration in blackHoleVolumeListeners {
            var address = registration.address
            let status = AudioObjectRemovePropertyListenerBlock(
                registration.deviceID,
                &address,
                DispatchQueue.main,
                registration.block
            )
            if status != noErr {
                dlog("Could not remove BlackHole volume listener: \(status)", level: .warning, category: .routing)
                failed.append(registration)
            }
        }
        blackHoleVolumeListeners = failed
    }

    @MainActor
    private func handleBlackHoleVolumeChange(scope: AudioObjectPropertyScope) {
        guard !isTestHost else { return }
        guard isRoutingOwned, monitoredBlackHoleDeviceID != nil else { return }
        pendingBlackHoleVolumeChangeScopes.insert(scope)
        let generation = blackHoleVolumeGeneration
        blackHoleVolumeChangeTask?.cancel()
        blackHoleVolumeChangeTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: BlackHoleVolumeChangePolicy.coalescingDelayNanoseconds)
            guard !Task.isCancelled,
                  self.blackHoleVolumeGeneration == generation,
                  self.isRoutingOwned,
                  let deviceID = self.monitoredBlackHoleDeviceID else { return }

            let scopes = self.pendingBlackHoleVolumeChangeScopes
            self.pendingBlackHoleVolumeChangeScopes.removeAll()
            guard let observed = Self.outputVolumeState(for: deviceID) else { return }
            let time = DispatchTime.now().uptimeNanoseconds

            switch BlackHoleVolumeChangePolicy.action(
                for: scopes, observed: observed,
                rejectedInput: self.blackHoleInputVolumeEchoGuard.state(at: time),
                preservingMixedScopes: self.blackHoleInputVolumeEchoGuard.isRecovering(at: time)
            ) {
            case .acceptObserved:
                if observed != self.expectedBlackHoleOutputVolume {
                    self.blackHoleInputVolumeEchoGuard.acceptOutputChange()
                }
                self.expectedBlackHoleOutputVolume = observed
            case .restoreExpected:
                guard let expected = self.expectedBlackHoleOutputVolume,
                      observed != expected else { return }
                self.blackHoleInputVolumeEchoGuard.record(observed, at: time)
                let restored = Self.applyOutputVolumeState(expected, replacing: observed, to: deviceID) &&
                    Self.outputVolumeState(for: deviceID) == expected
                DiagnosticEventStore.shared.record(
                    "routing.blackHoleInputVolumeOverride",
                    details: [
                        "observedScalar": String(format: "%.3f", observed.scalar),
                        "restoredScalar": String(format: "%.3f", expected.scalar),
                        "result": restored ? "success" : "failed"
                    ]
                )
            case .ignore:
                break
            }
        }
    }

    // MARK: - BlackHole Detection

    private func detectBlackHole() {
        let wasDetected = blackHoleDetected
        blackHoleDetected = outputDevices.contains { device in
            device.name.lowercased().contains("blackhole")
        }

        // Only log when state changes
        if blackHoleDetected != wasDetected {
            DiagnosticEventStore.shared.record(
                "routing.blackHoleAvailability",
                details: ["available": "\(blackHoleDetected)"]
            )
            if blackHoleDetected {
                dlog("BlackHole detected", category: .routing)
            } else {
                dlog("BlackHole not found", level: .warning, category: .routing)
            }
        }
    }

    // MARK: - Status Update

    private func updateStatus() {
        let nativeAvailable = if #available(macOS 14.4, *) {
            true
        } else {
            false
        }

        if selectedOutputDevice != nil,
           backendPreference != .blackHole,
           nativeAvailable {
            statusMessage = "✅ Ready for native routing"
        } else if backendPreference != .native,
                  blackHoleDetected,
                  selectedInputDevice != nil,
                  selectedOutputDevice != nil {
            statusMessage = "✅ Ready for routing"
        } else if !blackHoleDetected {
            statusMessage = "⚠️ BlackHole not installed"
        } else if selectedInputDevice == nil {
            statusMessage = "⚠️ Select input device"
        } else if selectedOutputDevice == nil {
            statusMessage = "⚠️ Select output device"
        } else {
            statusMessage = "ℹ️ Configure routing"
        }
    }

    // MARK: - Device Change Listener

    func handleSystemEvent(_ event: SystemEvent) {
        guard !isTestHost else { return }
        if let eventHandler {
            eventHandler(event)
            return
        }
        switch event {
        case .devicesChanged:
            deviceChangeDebounceTask?.cancel()
            deviceChangeDebounceTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 500_000_000)
                guard !Task.isCancelled, let self else { return }
                await refreshDevices()
                guard !Task.isCancelled else { return }
                handleDeviceTopologyChange()
            }
        case .defaultOutputChanged:
            defaultOutputChangeTask?.cancel()
            defaultOutputChangeTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 250_000_000)
                guard !Task.isCancelled, let self else { return }
                await refreshDevices()
                guard !Task.isCancelled else { return }
                handleDefaultOutputChange()
            }
        case .willSleep:
            suspendRoutingForSleep()
        case .didWake:
            resumeRoutingAfterWake()
        }
    }

    private func setupDeviceChangeListener() {
        var propertyAddress = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )

        let listenerBlock: AudioObjectPropertyListenerBlock = { _, _ in
            Task { @MainActor in
                AudioRouter.shared.handleSystemEvent(.devicesChanged)
            }
        }

        AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &propertyAddress,
            DispatchQueue.main,
            listenerBlock
        )
    }

    private func setupDefaultOutputChangeListener() {
        var propertyAddress = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )

        AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &propertyAddress,
            DispatchQueue.main
        ) { _, _ in
            Task { @MainActor in
                AudioRouter.shared.handleSystemEvent(.defaultOutputChanged)
            }
        }
    }

    @MainActor
    private func handleDefaultOutputChange() {
        guard !isTestHost, !wakeRecovery.isSuspended else { return }
        if !isRoutingOwned {
            guard metadataRetry.isPending,
                  let targetUID = metadataRetry.targetOutputUID else { return }
            switch PendingMetadataRetryPolicy.defaultOutputAction(
                systemOutput: currentSystemOutputDevice(),
                outputDevices: outputDevices,
                targetOutputUID: targetUID,
                ignoredRollbackUID: metadataRetry.ignoredRollbackUID
            ) {
            case .ignore:
                return
            case .cancelRetry:
                metadataRetry.cancel()
                routingStartFailed = true
                AudioEngine.shared.cancelDeferredEnableWithoutClearingIntent()
                CoreAudioEngine.shared.restoreDeviceSampleRates()
                return
            case let .switchOutput(device):
                metadataRetry.cancel()
                wakeRecovery.cancel()
                originalSystemOutputDevice = device
                UserDefaults.standard.set(device.uid, forKey: originalOutputUIDKey)
                preferredOutputUID = device.uid
                selectedOutputDevice = device
                dlog("System output changed to \(device.name) — rebuilding EQ routing", category: .routing)
                let switched = enableEQRouting(forceRestart: true, reason: .systemOutputChanged)
                if switched || !metadataRetry.isPending {
                    AudioEngine.shared.resolveDeferredEnable(succeeded: switched)
                }
                return
            }
        }
        guard let device = currentSystemOutputDevice() else { return }

        guard case let .switchOutput(updatePreferredOutput, reason) = DefaultOutputChangePolicy.action(
            activeBackend: activeBackend,
            systemOutput: device,
            outputDevices: outputDevices,
            activeOutputUID: activeOutputUID,
            preferredOutputUID: preferredOutputUID,
            engineOutputDeviceID: CoreAudioEngine.shared.currentOutputDeviceID
        ) else { return }

        wakeRecovery.cancel()
        originalSystemOutputDevice = device
        UserDefaults.standard.set(device.uid, forKey: originalOutputUIDKey)
        if updatePreferredOutput {
            preferredOutputUID = device.uid
        }
        selectedOutputDevice = device
        dlog("System output changed to \(device.name) — rebuilding EQ routing", category: .routing)
        enableEQRouting(forceRestart: true, reason: reason)
    }

    /// Runs after every debounced device-list change. Catches the states that kill
    /// audio silently while routing is active: a device that vanished, a device
    /// that came back under a new AudioDeviceID (the units still point at the old
    /// one, which renders as permanent silence rather than an error), and — not
    /// gated on the engine currently running — a wake restart that failed to find
    /// its devices in time, so a later arrival still gets picked up.
    @MainActor
    private func handleDeviceTopologyChange() {
        guard !isTestHost, !wakeRecovery.isSuspended else { return }
        if activeBackend == .native {
            switch NativeTopologyChangePolicy.action(
                outputDevices: outputDevices,
                activeOutputUID: activeOutputUID,
                preferredOutputUID: preferredOutputUID,
                engineIsRunning: CoreAudioEngine.shared.isRunning,
                engineOutputDeviceID: CoreAudioEngine.shared.currentOutputDeviceID
            ) {
            case .none:
                break
            case let .restart(reason):
                if reason == .outputDisconnected {
                    activeOutputUID = nil
                }
                enableEQRouting(forceRestart: true, reason: reason)
            case .stopRouting:
                activeOutputUID = nil
                AudioRoutingRequestPolicy.stop(cleanup: disableEQRouting(persistEnabledState:))
            }
            return
        }

        guard let inputUID = activeInputUID,
              let outputUID = activeOutputUID else {
            if !isRoutingOwned {
                if metadataRetry.isPending,
                   let targetUID = metadataRetry.targetOutputUID,
                   PendingMetadataRetryPolicy.topologyAction(
                       outputDevices: outputDevices,
                       targetOutputUID: targetUID
                   ) == .cancelRetry {
                    metadataRetry.cancel()
                    routingStartFailed = true
                    AudioEngine.shared.cancelDeferredEnableWithoutClearingIntent()
                }
                CoreAudioEngine.shared.restoreDeviceSampleRates()
            }
            return
        }
        let engine = CoreAudioEngine.shared

        // BlackHole gone (driver uninstalled or reset) — nothing left to capture.
        guard let input = inputDevices.first(where: { $0.uid == inputUID }) else {
            dlog("BlackHole disappeared while routing — disabling EQ", level: .warning, category: .routing)
            AudioRoutingRequestPolicy.stop(cleanup: disableEQRouting(persistEnabledState:))
            return
        }

        // The device we actually want reappeared while we were on a fallback —
        // switch back to it rather than staying on the fallback forever.
        if let wantedUID = preferredOutputUID,
           wantedUID != outputUID,
           outputDevices.contains(where: { $0.uid == wantedUID }) {
            dlog("Preferred output reappeared — switching back", level: .info, category: .routing)
            enableEQRouting(forceRestart: true, reason: .preferredOutputReturned)
            return
        }

        guard let output = outputDevices.first(where: { $0.uid == outputUID }) else {
            // Output unplugged: forget it so preferredOutputDevice() auto-picks
            // whatever is left, then rebuild onto that device.
            activeOutputUID = nil
            guard let fallback = findBestPhysicalOutputDevice() else {
                dlog(
                    "Active output disappeared and no fallback exists — disabling EQ",
                    level: .warning,
                    category: .routing
                )
                AudioRoutingRequestPolicy.stop(cleanup: disableEQRouting(persistEnabledState:))
                return
            }
            dlog(
                "Active output disappeared — rebuilding onto \(fallback.name)",
                level: .warning,
                category: .routing
            )
            enableEQRouting(forceRestart: true, reason: .outputDisconnected)
            return
        }

        if !engine.isRunning || input.id != engine.currentInputDeviceID || output.id != engine.currentOutputDeviceID {
            dlog(
                "Rebuilding engine (running=\(engine.isRunning), " +
                    "in \(engine.currentInputDeviceID)→\(input.id), " +
                    "out \(engine.currentOutputDeviceID)→\(output.id))",
                level: .warning,
                category: .routing
            )
            enableEQRouting(forceRestart: true, reason: .deviceRecovery)
        }
    }

    // MARK: - Sleep / Wake

    private func setupSleepWakeObservers() {
        let center = NSWorkspace.shared.notificationCenter
        center.addObserver(
            self,
            selector: #selector(handleWillSleep),
            name: NSWorkspace.willSleepNotification,
            object: nil
        )
        center.addObserver(
            self,
            selector: #selector(handleDidWake),
            name: NSWorkspace.didWakeNotification,
            object: nil
        )
    }

    @objc
    private func handleWillSleep(_ notification: Notification) {
        handleSystemEvent(.willSleep)
    }

    private func suspendRoutingForSleep() {
        let wasRetryPending = metadataRetry.isPending
        metadataRetry.cancel()
        // A pending wake restart means a previous sleep is still being recovered
        // from (e.g. the lid closed again inside the 2.5s post-wake wait). Cancel
        // it and treat this as "was routing" too, or the intent to resume gets
        // silently dropped and wake never restores audio.
        guard wakeRecovery.suspend(isActive: CoreAudioEngine.shared.isRunning || wasRetryPending) else { return }

        deviceChangeDebounceTask?.cancel()
        deviceChangeDebounceTask = nil
        defaultOutputChangeTask?.cancel()
        defaultOutputChangeTask = nil

        DiagnosticEventStore.shared.record("routing.sleep")

        removeBlackHoleVolumeListeners()
        NativeVolumeControl.shared.stop()
        if #available(macOS 14.4, *), let nativeEngine = processTapEngineStorage as? ProcessTapEngine {
            nativeEngine.stop()
        }
        processTapEngineStorage = nil
        nativeBufferApplication = nil
        CoreAudioEngine.shared.stop()
        guard !CoreAudioEngine.shared.isRunning else {
            DiagnosticEventStore.shared.record("routing.sleep.failed", details: ["reason": "engineStop"])
            return
        }
        dlog("Sleep — engine stopped, routing will be restored on wake", level: .info, category: .routing)
    }

    @objc
    private func handleDidWake(_ notification: Notification) {
        handleSystemEvent(.didWake)
    }

    private func resumeRoutingAfterWake() {
        guard wakeRecovery.shouldResume else { return }
        DiagnosticEventStore.shared.record("routing.wake.scheduled")
        wakeRecovery.resume(wait: {
            try await Task.sleep(nanoseconds: 2_500_000_000)
        }, refresh: { [weak self] in
            await self?.refreshDevices()
        }, restart: { [weak self] in
            guard let self else { return }
            dlog("Wake — restoring EQ routing", level: .info, category: .routing)
            let restored = self.enableEQRouting(forceRestart: true, reason: .wake)
            if restored {
                AudioEngine.shared.resolveDeferredEnable(succeeded: true)
            } else if !self.metadataRetry.isPending {
                AudioEngine.shared.cancelDeferredEnableWithoutClearingIntent()
            }
        })
    }

    // MARK: - Manual Setup Alert

    private func showManualSetupAlert(targetDevice: String) {
        DispatchQueue.main.async {
            let alert = NSAlert()
            alert.messageText = LocalizationManager.shared.localized(.manualSetupRequired)
            alert.informativeText = String(
                format: LocalizationManager.shared.localized(.manualSetupInstructions),
                targetDevice,
                targetDevice,
                targetDevice,
                targetDevice
            )
            alert.alertStyle = .informational
            alert.addButton(withTitle: LocalizationManager.shared.localized(.openSystemSettings))
            alert.addButton(withTitle: LocalizationManager.shared.localized(.openAudioMIDISetupButton))
            alert.addButton(withTitle: "OK")

            let response = alert.runModal()

            switch response {
            case .alertFirstButtonReturn:
                // Open System Settings → Sound
                if let url = URL(string: "x-apple.systempreferences:com.apple.preference.sound") {
                    NSWorkspace.shared.open(url)
                }
            case .alertSecondButtonReturn:
                // Open Audio MIDI Setup
                self.openAudioMIDISetup()
            default:
                break
            }
        }
    }

    // MARK: - External Links

    func openBlackHoleDownload() {
        guard !isTestHost else { return }
        if let url = URL(string: AppConstants.URLs.blackHoleReleases) {
            NSWorkspace.shared.open(url)
        }
    }

    func openAudioMIDISetup() {
        guard !isTestHost else { return }
        let url = URL(fileURLWithPath: "/System/Applications/Utilities/Audio MIDI Setup.app")
        let configuration = NSWorkspace.OpenConfiguration()
        NSWorkspace.shared.openApplication(at: url, configuration: configuration) { _, error in
            if let error {
                dlog("❌ Failed to open Audio MIDI Setup: \(error.localizedDescription)", category: .general)
            }
        }
    }
}
