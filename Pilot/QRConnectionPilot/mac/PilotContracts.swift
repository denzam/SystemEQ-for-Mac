import Foundation

// Minimal production contracts needed by the standalone pilot app.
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
