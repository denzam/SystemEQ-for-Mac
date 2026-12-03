//
//  QRCalibrationPilotSession.swift
//  SystemEQ for Mac
//
//  Explicit, file-based provisioning for an approved local QR pilot.
//  The registration secret never enters the app; a separate operator tool
//  creates one short-lived session and writes this file.
//

import CryptoKit
import Darwin
import Foundation
import Security

nonisolated enum QRCalibrationPilotSessionError: Error, Equatable, Sendable {
    case notApproved
    case missingConfiguration
    case invalidConfiguration
    case expired
}

nonisolated enum QRCalibrationPilotCloseOutcome: Equatable, Sendable {
    case closed
    case alreadyClosed
    case notConfigured
    case invalidMaterial
    case expired
    case timedOut
    case unauthorized
    case remoteUnavailable(Int)
    case failed(QRCalibrationPilotCloseFailure)

    var logDescription: String {
        switch self {
        case .closed: "closed"
        case .alreadyClosed: "already-closed"
        case .notConfigured: "not-configured"
        case .invalidMaterial: "invalid-material"
        case .expired: "expired"
        case .timedOut: "timed-out"
        case .unauthorized: "unauthorized"
        case let .remoteUnavailable(status): "http-\(status)"
        case let .failed(reason): "failed-\(reason.rawValue)"
        }
    }

    var isFailure: Bool {
        switch self {
        case .alreadyClosed,
             .closed: false
        case .expired,
             .failed,
             .invalidMaterial,
             .notConfigured,
             .remoteUnavailable,
             .timedOut,
             .unauthorized: true
        }
    }
}

nonisolated enum QRCalibrationPilotCloseFailure: String, Equatable, Sendable {
    case tls
    case network
    case tooLarge
    case response
}

nonisolated enum QRCalibrationPilotCloseTransportError: Error, Equatable, Sendable {
    case timedOut
    case responseTooLarge
    case tls
    case network
}

nonisolated struct QRCalibrationPilotCloseRequest: Sendable {
    let url: URL
    let bearer: String
    let origin: String
    let certificateSHA256: String?
}

nonisolated struct QRCalibrationPilotCloseResponse: Sendable {
    let statusCode: Int
    let body: Data
}

nonisolated protocol QRCalibrationPilotCloseTransport: Sendable {
    func send(
        _ request: QRCalibrationPilotCloseRequest
    ) async -> Result<QRCalibrationPilotCloseResponse, QRCalibrationPilotCloseTransportError>
}

// MARK: - Source

nonisolated struct QRCalibrationPilotSessionSource: QRCalibrationSessionSourcing, Sendable {
    static let maximumFileBytes = 16 * 1024
    static let maximumLifetime: TimeInterval = 600
    static let phonePath = "/stage3a/peer.html"

    let configURL: URL?
    let approvedOrigin: URL?

    static var defaultConfigURL: URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("SystemEQ", isDirectory: true)
            .appendingPathComponent("qr-pilot-session.json")
    }

    init(configURL: URL? = nil, approvedOrigin: URL? = nil) {
        self.configURL = configURL ?? Self.defaultConfigURL
        self.approvedOrigin = approvedOrigin
    }

    func acquireSession() async throws -> QRCalibrationSessionMaterial {
        guard let configURL else {
            throw QRCalibrationPilotSessionError.missingConfiguration
        }
        guard let approvedOrigin,
              let approved = Self.canonicalOrigin(approvedOrigin) else {
            throw QRCalibrationPilotSessionError.notApproved
        }
        let claimed = try Self.claim(configURL)
        do {
            let data = try Self.readClaimedFile(claimed)
            let material = try Self.decode(data, approvedOrigin: approved, now: Date())
            try? FileManager.default.removeItem(at: claimed)
            return material
        } catch let error as QRCalibrationPilotSessionError {
            Self.restore(claimed, to: configURL)
            throw error
        } catch {
            Self.restore(claimed, to: configURL)
            throw QRCalibrationPilotSessionError.invalidConfiguration
        }
    }

    // MARK: Atomic claim

    private static func claim(_ source: URL) throws -> URL {
        var status = stat()
        guard lstat(source.path, &status) == 0 else {
            throw QRCalibrationPilotSessionError.missingConfiguration
        }
        guard isPrivateRegularFile(status) else {
            throw QRCalibrationPilotSessionError.invalidConfiguration
        }
        let directory = source.deletingLastPathComponent()
        for _ in 0..<4 {
            let claimed = directory.appendingPathComponent(
                ".\(source.lastPathComponent).claim-\(UUID().uuidString)"
            )
            let result = source.path.withCString { from in
                claimed.path.withCString { to in
                    renamex_np(from, to, UInt32(RENAME_EXCL))
                }
            }
            if result == 0 {
                return claimed
            }
            if errno == EEXIST {
                continue
            }
            if errno == ENOENT {
                throw QRCalibrationPilotSessionError.missingConfiguration
            }
            throw QRCalibrationPilotSessionError.invalidConfiguration
        }
        throw QRCalibrationPilotSessionError.invalidConfiguration
    }

    private static func restore(_ claimed: URL, to source: URL) {
        let restored = claimed.path.withCString { from in
            source.path.withCString { to in
                renamex_np(from, to, UInt32(RENAME_EXCL))
            }
        }
        guard restored != 0 else {
            return
        }
        let rejected = source.deletingLastPathComponent().appendingPathComponent(
            "\(source.lastPathComponent).rejected-\(UUID().uuidString)"
        )
        _ = claimed.path.withCString { from in
            rejected.path.withCString { to in
                renamex_np(from, to, UInt32(RENAME_EXCL))
            }
        }
    }

    // MARK: Bounded file read

    private static func readClaimedFile(_ url: URL) throws -> Data {
        var status = stat()
        guard lstat(url.path, &status) == 0,
              isPrivateRegularFile(status),
              status.st_size > 0,
              status.st_size <= Int64(maximumFileBytes) else {
            throw QRCalibrationPilotSessionError.invalidConfiguration
        }
        let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else {
            throw QRCalibrationPilotSessionError.invalidConfiguration
        }
        defer { close(descriptor) }
        var opened = stat()
        guard fstat(descriptor, &opened) == 0,
              opened.st_dev == status.st_dev,
              opened.st_ino == status.st_ino,
              isPrivateRegularFile(opened) else {
            throw QRCalibrationPilotSessionError.invalidConfiguration
        }
        var data = Data()
        data.reserveCapacity(Int(opened.st_size))
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let count = buffer.withUnsafeMutableBytes { bytes in
                read(descriptor, bytes.baseAddress, bytes.count)
            }
            if count < 0 {
                if errno == EINTR {
                    continue
                }
                throw QRCalibrationPilotSessionError.invalidConfiguration
            }
            if count == 0 {
                break
            }
            data.append(contentsOf: buffer.prefix(count))
            if data.count > maximumFileBytes {
                throw QRCalibrationPilotSessionError.invalidConfiguration
            }
        }
        guard !data.isEmpty else {
            throw QRCalibrationPilotSessionError.invalidConfiguration
        }
        return data
    }

    private static func isPrivateRegularFile(_ status: stat) -> Bool {
        (status.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG) &&
            status.st_nlink == 1 &&
            status.st_uid == geteuid() &&
            (status.st_mode & 0o7777) == 0o600
    }

    // MARK: Validation

    private static func decode(
        _ data: Data,
        approvedOrigin: String,
        now: Date
    ) throws -> QRCalibrationSessionMaterial {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw QRCalibrationPilotSessionError.invalidConfiguration
        }
        let allowed: Set = [
            "relayOrigin", "relaySessionId", "macBearer", "phoneBearer",
            "phonePageURL", "sampleRate", "expiresAt", "networkScope",
            "relayCertificateSHA256",
        ]
        guard Set(object.keys).isSubset(of: allowed),
              let relayValue = object["relayOrigin"] as? String,
              let relayOrigin = URL(string: relayValue),
              canonicalOrigin(relayOrigin) == approvedOrigin,
              let sessionId = object["relaySessionId"] as? String,
              isToken(sessionId, length: 22),
              let macBearer = object["macBearer"] as? String,
              isToken(macBearer, length: 43),
              let phoneBearer = object["phoneBearer"] as? String,
              isToken(phoneBearer, length: 43),
              macBearer != phoneBearer,
              let phoneValue = object["phonePageURL"] as? String,
              let phoneURL = URL(string: phoneValue),
              originString(phoneURL) == approvedOrigin,
              phoneURL.path == phonePath,
              phoneURL.user == nil, phoneURL.password == nil,
              phoneURL.query == nil, phoneURL.fragment == nil,
              let sampleRate = object["sampleRate"] as? Int,
              sampleRate == 44100 || sampleRate == 48000,
              let expiresValue = object["expiresAt"] as? String,
              let expiresAt = ISO8601DateFormatter().date(from: expiresValue),
              expiresAt.timeIntervalSince(now) <= maximumLifetime,
              let scope = object["networkScope"] as? String,
              !scope.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              scope.utf8.count <= 64 else {
            throw QRCalibrationPilotSessionError.invalidConfiguration
        }
        guard expiresAt > now else {
            throw QRCalibrationPilotSessionError.expired
        }
        let pin: String?
        if let value = object["relayCertificateSHA256"], !(value is NSNull) {
            guard let string = value as? String,
                  string.count == 64,
                  string.allSatisfy(\.isHexDigit) else {
                throw QRCalibrationPilotSessionError.invalidConfiguration
            }
            pin = string.lowercased()
        } else {
            pin = nil
        }
        return QRCalibrationSessionMaterial(
            relayOrigin: relayOrigin,
            relaySessionId: sessionId,
            macBearer: macBearer,
            phoneBearer: phoneBearer,
            phonePageURL: phoneURL,
            sampleRate: sampleRate,
            expiresAt: expiresAt,
            networkScope: scope,
            relayCertificateSHA256: pin
        )
    }

    static func canonicalOrigin(_ url: URL) -> String? {
        guard url.path.isEmpty || url.path == "/" else {
            return nil
        }
        return originString(url)
    }

    static func originString(_ url: URL) -> String? {
        guard url.scheme?.lowercased() == "https",
              let host = url.host?.lowercased(),
              !host.isEmpty,
              url.user == nil, url.password == nil,
              url.query == nil, url.fragment == nil else {
            return nil
        }
        let port = url.port ?? 443
        guard port > 0, port <= 65535 else {
            return nil
        }
        var components = URLComponents()
        components.scheme = "https"
        components.host = host
        components.port = port == 443 ? nil : port
        return components.string
    }

    private static func isToken(_ value: String, length: Int) -> Bool {
        value.count == length && value.allSatisfy { character in
            character.isASCII && (character.isLetter || character.isNumber || character == "-" || character == "_")
        }
    }
}

// MARK: - Closer

nonisolated struct QRCalibrationPilotSessionCloser: QRCalibrationSessionClosing, Sendable {
    static let maximumResponseBytes = 8 * 1024

    let approvedOrigin: URL?
    let transport: any QRCalibrationPilotCloseTransport
    let onResult: (@Sendable (QRCalibrationPilotCloseOutcome) -> Void)?

    init(
        approvedOrigin: URL? = nil,
        transport: any QRCalibrationPilotCloseTransport = QRCalibrationPilotURLSessionTransport(),
        onResult: (@Sendable (QRCalibrationPilotCloseOutcome) -> Void)? = nil
    ) {
        self.approvedOrigin = approvedOrigin
        self.transport = transport
        self.onResult = onResult
    }

    func closeSession(_ material: QRCalibrationSessionMaterial) async {
        let outcome = await close(material)
        onResult?(outcome)
        Task { @MainActor in
            dlog(
                "QR pilot close: \(outcome.logDescription)",
                level: outcome.isFailure ? .warning : .info,
                category: .calibration
            )
        }
    }

    func close(_ material: QRCalibrationSessionMaterial) async -> QRCalibrationPilotCloseOutcome {
        guard let approvedOrigin,
              let approved = QRCalibrationPilotSessionSource.canonicalOrigin(approvedOrigin) else {
            return .notConfigured
        }
        guard Self.isValidMaterial(material, approvedOrigin: approved) else {
            return .invalidMaterial
        }
        guard material.expiresAt > Date() else {
            return .expired
        }
        guard let url = URL(string: "\(approved)/v1/sessions/\(material.relaySessionId)/close") else {
            return .invalidMaterial
        }
        let request = QRCalibrationPilotCloseRequest(
            url: url,
            bearer: material.macBearer,
            origin: approved,
            certificateSHA256: material.relayCertificateSHA256
        )
        switch await transport.send(request) {
        case let .success(response):
            switch response.statusCode {
            case 200:
                guard let object = try? JSONSerialization.jsonObject(with: response.body) as? [String: Any],
                      object["closed"] as? Bool == true else {
                    return .failed(.response)
                }
                return object["idempotent"] as? Bool == true ? .alreadyClosed : .closed
            case 401,
                 403:
                return .unauthorized
            case 410:
                return .alreadyClosed
            default:
                return .remoteUnavailable(response.statusCode)
            }
        case let .failure(error):
            switch error {
            case .timedOut: return .timedOut
            case .responseTooLarge: return .failed(.tooLarge)
            case .tls: return .failed(.tls)
            case .network: return .failed(.network)
            }
        }
    }

    private static func isValidMaterial(
        _ material: QRCalibrationSessionMaterial,
        approvedOrigin: String
    ) -> Bool {
        guard QRCalibrationPilotSessionSource.canonicalOrigin(material.relayOrigin) == approvedOrigin,
              QRCalibrationPilotSessionSource.originString(material.phonePageURL) == approvedOrigin,
              material.phonePageURL.path == QRCalibrationPilotSessionSource.phonePath,
              material.phonePageURL.user == nil,
              material.phonePageURL.password == nil,
              material.phonePageURL.query == nil,
              material.phonePageURL.fragment == nil,
              material.macBearer != material.phoneBearer,
              material.sampleRate == 44100 || material.sampleRate == 48000,
              !material.networkScope.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              material.networkScope.utf8.count <= 64 else {
            return false
        }
        return isToken(material.relaySessionId, length: 22) &&
            isToken(material.macBearer, length: 43) &&
            isToken(material.phoneBearer, length: 43)
    }

    private static func isToken(_ value: String, length: Int) -> Bool {
        value.count == length && value.allSatisfy { character in
            character.isASCII && (character.isLetter || character.isNumber || character == "-" || character == "_")
        }
    }
}

// MARK: - URLSession transport

nonisolated struct QRCalibrationPilotURLSessionTransport: QRCalibrationPilotCloseTransport {
    let timeout: TimeInterval
    let maximumResponseBytes: Int

    init(timeout: TimeInterval = 5, maximumResponseBytes: Int = QRCalibrationPilotSessionCloser.maximumResponseBytes) {
        self.timeout = timeout
        self.maximumResponseBytes = maximumResponseBytes
    }

    func send(
        _ request: QRCalibrationPilotCloseRequest
    ) async -> Result<QRCalibrationPilotCloseResponse, QRCalibrationPilotCloseTransportError> {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = timeout
        configuration.timeoutIntervalForResource = timeout + 3
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.waitsForConnectivity = false
        let delegate = QRCalibrationPilotURLSessionDelegate(pin: request.certificateSHA256)
        let session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        var urlRequest = URLRequest(
            url: request.url,
            cachePolicy: .reloadIgnoringLocalCacheData,
            timeoutInterval: timeout
        )
        urlRequest.httpMethod = "POST"
        urlRequest.httpBody = Data()
        urlRequest.setValue("Bearer \(request.bearer)", forHTTPHeaderField: "Authorization")
        urlRequest.setValue("mac", forHTTPHeaderField: "X-Pairing-Role")
        urlRequest.setValue(request.origin, forHTTPHeaderField: "Origin")
        urlRequest.setValue("application/json", forHTTPHeaderField: "Accept")
        urlRequest.setValue("no-store", forHTTPHeaderField: "Cache-Control")
        do {
            let (bytes, response) = try await session.bytes(for: urlRequest)
            guard let http = response as? HTTPURLResponse else {
                return .failure(.network)
            }
            if let rawLength = http.value(forHTTPHeaderField: "Content-Length"),
               let length = Int(rawLength),
               length > maximumResponseBytes {
                return .failure(.responseTooLarge)
            }
            var body = Data()
            body.reserveCapacity(256)
            for try await byte in bytes {
                body.append(byte)
                if body.count > maximumResponseBytes {
                    return .failure(.responseTooLarge)
                }
            }
            return .success(QRCalibrationPilotCloseResponse(statusCode: http.statusCode, body: body))
        } catch let error as URLError where error.code == .timedOut {
            return .failure(.timedOut)
        } catch let error as URLError {
            switch error.code {
            case .clientCertificateRejected,
                 .clientCertificateRequired,
                 .secureConnectionFailed,
                 .serverCertificateHasBadDate,
                 .serverCertificateHasUnknownRoot,
                 .serverCertificateNotYetValid,
                 .serverCertificateUntrusted:
                return .failure(.tls)
            default:
                return .failure(.network)
            }
        } catch {
            return .failure(.network)
        }
    }
}

private final class QRCalibrationPilotURLSessionDelegate: NSObject, URLSessionDelegate, URLSessionTaskDelegate {
    private let pin: String?

    init(pin: String?) {
        self.pin = pin
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }

    func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        handle(challenge, completionHandler: completionHandler)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        handle(challenge, completionHandler: completionHandler)
    }

    private func handle(
        _ challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trust = challenge.protectionSpace.serverTrust else {
            completionHandler(.performDefaultHandling, nil)
            return
        }
        guard let pin else {
            completionHandler(.performDefaultHandling, nil)
            return
        }
        guard let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate],
              let certificate = chain.first else {
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }
        let digest = SHA256.hash(data: SecCertificateCopyData(certificate) as Data)
            .map { String(format: "%02x", $0) }
            .joined()
        if digest == pin {
            completionHandler(.useCredential, URLCredential(trust: trust))
        } else {
            completionHandler(.cancelAuthenticationChallenge, nil)
        }
    }
}
