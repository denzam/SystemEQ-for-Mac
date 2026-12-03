import CryptoKit
import Foundation

nonisolated enum QRMeasurementReceiverError: Error, Equatable, Sendable {
    case invalidConfiguration
    case notApproved
    case sessionExpired
    case sessionClosed
    case unexpectedMeasurement
    case unexpectedPhase
    case unsupportedSampleRate
    case transportUnavailable
    case invalidWAV
    case invalidSize
    case hashMismatch
    case duplicateResult
    case invalidRecordingStart
    case duplicateRecordingStart
    case cancelled
    case analysisFailed
}

nonisolated enum QRMeasurementPhase: Equatable, Sendable {
    case idle
    case awaitingReady
    case ready
    case awaitingRecordingStart
    case sweeping
    case analyzing
    case completed
    case failed
    case closed
}

nonisolated struct QRMeasurementSession: Equatable, Sendable {
    let pairingId: String
    let measurementId: String
    let expiresAt: Date
}

actor QRMeasurementReceiver {
    typealias Analyzer = @Sendable (Data) throws -> PhoneMicAnalysisResult
    typealias Playback = @Sendable (Int) -> Void

    private static let maxBytes = 4 * 1024 * 1024
    private static let maxDataBytes = maxBytes - 44
    private static let maxFrames = 2 * 1024 * 1024
    private static let minDuration = 1.5
    private static let maxDuration = 30.0

    private let analyzer: Analyzer
    private let playback: Playback
    private let clock: @Sendable () -> Date
    private var phase: QRMeasurementPhase = .idle
    private var session: QRMeasurementSession?
    private var recordingSampleRate: Int?
    private var recordingToken: String?
    private var generation: UInt64 = 0
    private var analysisTask: Task<PhoneMicAnalysisResult, Error>?

    init(
        analyzer: @escaping Analyzer = { try PhoneMicRoomAnalyzer.analyzeRecording($0) },
        playback: @escaping Playback = { _ in },
        clock: @escaping @Sendable () -> Date = Date.init
    ) {
        self.analyzer = analyzer
        self.playback = playback
        self.clock = clock
    }

    var currentPhase: QRMeasurementPhase {
        phase
    }

    var currentSession: QRMeasurementSession? {
        session
    }

    @discardableResult
    func begin(
        pairingId: String,
        measurementId: String,
        expiresAt: Date,
        userApproved: Bool
    ) throws -> QRMeasurementSession {
        guard !pairingId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !measurementId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw QRMeasurementReceiverError.invalidConfiguration
        }
        guard userApproved else {
            invalidate()
            throw QRMeasurementReceiverError.notApproved
        }
        guard expiresAt > clock() else {
            invalidate()
            throw QRMeasurementReceiverError.sessionExpired
        }
        invalidate()
        let newSession = QRMeasurementSession(
            pairingId: pairingId,
            measurementId: measurementId,
            expiresAt: expiresAt
        )
        session = newSession
        recordingSampleRate = nil
        phase = .awaitingReady
        return newSession
    }

    func phoneReady(
        pairingId: String,
        measurementId: String,
        sampleRate: Int
    ) throws {
        try assertActive(pairingId: pairingId, measurementId: measurementId)
        guard phase == .awaitingReady else {
            throw QRMeasurementReceiverError.unexpectedPhase
        }
        guard sampleRate == 44100 || sampleRate == 48000 else {
            throw QRMeasurementReceiverError.unsupportedSampleRate
        }
        recordingSampleRate = sampleRate
        phase = .ready
    }

    @discardableResult
    func permitSweep(
        pairingId: String,
        measurementId: String,
        transportConfirmed: Bool
    ) throws -> String {
        try assertActive(pairingId: pairingId, measurementId: measurementId)
        guard phase == .ready else {
            throw QRMeasurementReceiverError.unexpectedPhase
        }
        guard transportConfirmed else {
            throw QRMeasurementReceiverError.transportUnavailable
        }
        guard recordingSampleRate != nil else {
            throw QRMeasurementReceiverError.unexpectedPhase
        }
        let token = Self.makeToken()
        recordingToken = token
        phase = .awaitingRecordingStart
        return token
    }

    @discardableResult
    func confirmRecordingStarted(
        pairingId: String,
        measurementId: String,
        token: String,
        deadline: Date,
        transportConfirmed: Bool
    ) throws -> Bool {
        try assertActive(pairingId: pairingId, measurementId: measurementId)
        guard transportConfirmed else {
            throw QRMeasurementReceiverError.transportUnavailable
        }
        guard deadline > clock() else {
            invalidate()
            throw QRMeasurementReceiverError.sessionExpired
        }
        if phase == .sweeping || phase == .analyzing || phase == .completed {
            throw QRMeasurementReceiverError.duplicateRecordingStart
        }
        guard phase == .awaitingRecordingStart else {
            throw QRMeasurementReceiverError.unexpectedPhase
        }
        guard let expected = recordingToken,
              Self.tokensMatch(expected, token),
              let sampleRate = recordingSampleRate else {
            throw QRMeasurementReceiverError.invalidRecordingStart
        }
        recordingToken = nil
        phase = .sweeping
        playback(sampleRate)
        return true
    }

    func acceptResult(
        pairingId: String,
        measurementId: String,
        wavData: Data,
        expectedSampleRate: Int,
        expectedSHA256: String,
        transportConfirmed: Bool
    ) async throws -> PhoneMicAnalysisResult {
        guard !Task.isCancelled else {
            throw QRMeasurementReceiverError.cancelled
        }
        try assertActive(pairingId: pairingId, measurementId: measurementId)
        if phase == .completed || analysisTask != nil {
            throw QRMeasurementReceiverError.duplicateResult
        }
        guard phase == .sweeping else {
            throw QRMeasurementReceiverError.unexpectedPhase
        }
        guard transportConfirmed else {
            throw QRMeasurementReceiverError.transportUnavailable
        }
        guard expectedSampleRate == 44100 || expectedSampleRate == 48000,
              expectedSampleRate == recordingSampleRate else {
            throw QRMeasurementReceiverError.unsupportedSampleRate
        }
        let actualSampleRate = try validatePayload(
            wavData,
            expectedSampleRate: expectedSampleRate,
            expectedSHA256: expectedSHA256
        )
        guard actualSampleRate == recordingSampleRate else {
            throw QRMeasurementReceiverError.unsupportedSampleRate
        }
        guard let activeSession = session else {
            throw QRMeasurementReceiverError.sessionClosed
        }
        let startGeneration = generation
        let activeMeasurementId = activeSession.measurementId
        phase = .analyzing
        let analyzer = self.analyzer
        let task = Task.detached(priority: .userInitiated) {
            try analyzer(wavData)
        }
        analysisTask = task
        let analysis: PhoneMicAnalysisResult
        do {
            analysis = try await withTaskCancellationHandler {
                try await task.value
            } onCancel: {
                task.cancel()
            }
        } catch {
            guard generation == startGeneration,
                  phase == .analyzing,
                  session?.measurementId == activeMeasurementId else {
                throw QRMeasurementReceiverError.cancelled
            }
            let cancelled = Task.isCancelled || task.isCancelled
            invalidate()
            if cancelled {
                throw QRMeasurementReceiverError.cancelled
            }
            phase = .failed
            throw QRMeasurementReceiverError.analysisFailed
        }
        guard generation == startGeneration,
              phase == .analyzing,
              session?.measurementId == activeMeasurementId else {
            throw QRMeasurementReceiverError.cancelled
        }
        guard !Task.isCancelled, !task.isCancelled else {
            invalidate()
            throw QRMeasurementReceiverError.cancelled
        }
        analysisTask = nil
        guard clock() < (session?.expiresAt ?? .distantPast) else {
            invalidate()
            throw QRMeasurementReceiverError.sessionExpired
        }
        phase = .completed
        return analysis
    }

    func close() {
        guard session != nil || analysisTask != nil || phase != .closed else {
            return
        }
        invalidate()
    }

    private func assertActive(pairingId: String, measurementId: String) throws {
        guard let session else {
            throw QRMeasurementReceiverError.notApproved
        }
        guard session.pairingId == pairingId, session.measurementId == measurementId else {
            throw QRMeasurementReceiverError.unexpectedMeasurement
        }
        try assertLive()
    }

    private func assertLive() throws {
        guard let session else {
            throw QRMeasurementReceiverError.notApproved
        }
        guard phase != .closed else {
            throw QRMeasurementReceiverError.sessionClosed
        }
        guard clock() < session.expiresAt else {
            invalidate()
            throw QRMeasurementReceiverError.sessionExpired
        }
    }

    private func invalidate() {
        analysisTask?.cancel()
        analysisTask = nil
        session = nil
        recordingSampleRate = nil
        recordingToken = nil
        generation &+= 1
        phase = .closed
    }

    private static func makeToken() -> String {
        var generator = SystemRandomNumberGenerator()
        let bytes = (0..<16).map { _ in UInt8.random(in: 0...255, using: &generator) }
        return Data(bytes).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private static func tokensMatch(_ expected: String, _ actual: String) -> Bool {
        let expectedBytes = Array(expected.utf8)
        let actualBytes = Array(actual.utf8)
        guard expectedBytes.count == 22, actualBytes.count == 22 else {
            return false
        }
        var difference: UInt8 = 0
        for index in 0..<expectedBytes.count {
            difference |= expectedBytes[index] ^ actualBytes[index]
        }
        return difference == 0
    }

    private func validatePayload(
        _ data: Data,
        expectedSampleRate: Int,
        expectedSHA256: String
    ) throws -> Int {
        guard data.count >= 44, data.count <= Self.maxBytes else {
            throw QRMeasurementReceiverError.invalidSize
        }
        let ascii: (Int, Int) -> String = { offset, length in
            String(bytes: data[data.startIndex + offset..<data.startIndex + offset + length], encoding: .utf8) ?? ""
        }
        func uint16(_ offset: Int) -> UInt16 {
            UInt16(data[data.startIndex + offset]) |
                (UInt16(data[data.startIndex + offset + 1]) << 8)
        }
        func uint32(_ offset: Int) -> UInt32 {
            UInt32(data[data.startIndex + offset]) |
                (UInt32(data[data.startIndex + offset + 1]) << 8) |
                (UInt32(data[data.startIndex + offset + 2]) << 16) |
                (UInt32(data[data.startIndex + offset + 3]) << 24)
        }
        guard ascii(0, 4) == "RIFF",
              ascii(8, 4) == "WAVE",
              ascii(12, 4) == "fmt ",
              uint32(4) == UInt32(data.count - 8),
              uint32(16) == 16,
              uint16(20) == 1,
              uint16(22) == 1,
              uint16(34) == 16,
              ascii(36, 4) == "data" else {
            throw QRMeasurementReceiverError.invalidWAV
        }
        let sampleRate = Int(uint32(24))
        guard sampleRate == 44100 || sampleRate == 48000,
              sampleRate == expectedSampleRate,
              uint32(28) == UInt32(sampleRate * 2),
              uint16(32) == 2 else {
            throw QRMeasurementReceiverError.unsupportedSampleRate
        }
        let dataBytes = Int(uint32(40))
        guard dataBytes == data.count - 44,
              dataBytes > 0,
              dataBytes % 2 == 0,
              dataBytes <= Self.maxDataBytes else {
            throw QRMeasurementReceiverError.invalidSize
        }
        let frames = dataBytes / 2
        guard frames <= Self.maxFrames else {
            throw QRMeasurementReceiverError.invalidSize
        }
        let duration = Double(frames) / Double(sampleRate)
        guard duration >= Self.minDuration, duration <= Self.maxDuration else {
            throw QRMeasurementReceiverError.invalidWAV
        }
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        guard digest == expectedSHA256.lowercased() else {
            throw QRMeasurementReceiverError.hashMismatch
        }
        return sampleRate
    }
}
