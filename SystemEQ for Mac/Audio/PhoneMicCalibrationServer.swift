//
//  PhoneMicCalibrationServer.swift
//  SystemEQ for Mac
//
import AppKit
import AVFoundation
import Combine
import CoreImage
import Darwin
import Foundation
import Network
import Security

@MainActor
public final class PhoneMicCalibrationServer: ObservableObject {
    @Published public private(set) var isRunning = false
    @Published public private(set) var phoneConnected = false
    @Published public private(set) var measurementCount = 0
    @Published public private(set) var qrImage: NSImage?
    @Published public private(set) var certificateProfileURL: URL?
    @Published public private(set) var latestResult: PhoneMicAnalysisResult?
    @Published public private(set) var averageResult: PhoneMicAverageResult?
    @Published public var statusMessage: String?
    @Published public var hasError = false

    private var httpsListener: NWListener?
    private var profileDirectory: URL?
    private var sessionToken: String?
    private var sessionExpiry: DispatchWorkItem?
    private var connections: [ObjectIdentifier: (connection: NWConnection, deadline: DispatchWorkItem)] = [:]
    private var audioPlayer: AVAudioPlayer?
    private var playWorkItem: DispatchWorkItem?
    private var isPlayingTestTone = false
    private var results: [PhoneMicAnalysisResult] = []
    private var testSignalWAV: Data = .init()
    private var onMeasurement: ((PhoneMicAverageResult) -> Bool)?

    private static let maxUploadBytes = 4 * 1024 * 1024
    private static let maxHeaderBytes = 16 * 1024
    private static let maxConnections = 4
    private static let connectionTimeout: TimeInterval = 20
    private static let sessionDuration: TimeInterval = 10 * 60
    private static let preferredHTTPSPort: UInt16 = 8443

    public init() {}

    deinit {
        httpsListener?.cancel()
        Self.removeProfileDirectory(profileDirectory)
        playWorkItem?.cancel()
        sessionExpiry?.cancel()
        for (connection, deadline) in connections.values {
            deadline.cancel()
            connection.cancel()
        }
    }

    // MARK: - Lifecycle

    public func start(onMeasurement: @escaping (PhoneMicAverageResult) -> Bool) {
        stop()
        hasError = false
        statusMessage = nil

        guard FeatureRegistry.shared.isEnabled(.phoneMicCalibration) else {
            hasError = true
            statusMessage = LocalizationManager.shared.localized(.featureDisabled)
            return
        }

        guard let lanIP = Self.detectLANIPv4() else {
            hasError = true
            statusMessage = LocalizationManager.shared.localized(.phoneMicNoNetwork)
            return
        }

        do {
            let token = try Self.generateSessionToken()
            let httpsURL = "https://\(lanIP):\(Self.preferredHTTPSPort)/#\(token)"
            guard let qr = Self.generateQRImage(for: httpsURL) else {
                throw NSError(domain: "PhoneMicServer", code: 4, userInfo: [
                    NSLocalizedDescriptionKey: "Failed to generate the pairing QR code.",
                ])
            }
            let expiry = Date().addingTimeInterval(Self.sessionDuration)
            let credentials = try Self.makeSessionCredentials(lanIP: lanIP, expiresAt: expiry)
            let directory = try Self.makePrivateDirectory()
            profileDirectory = directory
            let profileURL = directory.appendingPathComponent(credentials.name).appendingPathExtension("mobileconfig")
            try credentials.profile.write(to: profileURL, options: .atomic)
            testSignalWAV = PhoneMicRoomAnalyzer.encodeWAV(
                samples: PhoneMicRoomAnalyzer.generateTestSignalSamples()
            )

            let tlsOptions = NWProtocolTLS.Options()
            if let secIdentity = sec_identity_create(credentials.identity) {
                sec_protocol_options_set_local_identity(tlsOptions.securityProtocolOptions, secIdentity)
            } else {
                throw NSError(domain: "PhoneMicServer", code: 1, userInfo: [
                    NSLocalizedDescriptionKey: "Failed to create TLS identity.",
                ])
            }

            let tlsListener = try NWListener(using: Self.listenerParameters(
                address: lanIP, port: Self.preferredHTTPSPort, tls: tlsOptions
            ))
            tlsListener.newConnectionHandler = { [weak self] conn in
                MainActor.assumeIsolated {
                    guard let self, self.sessionToken == token else {
                        conn.cancel()
                        return
                    }
                    self.handleConnection(conn)
                }
            }
            tlsListener.stateUpdateHandler = { [weak self] state in
                MainActor.assumeIsolated {
                    guard let self, self.sessionToken == token else { return }
                    switch state {
                    case .ready:
                        self.certificateProfileURL = profileURL
                        self.qrImage = qr
                        self.statusMessage = LocalizationManager.shared.localized(.phoneMicStatusWaiting)
                    case let .failed(error),
                         let .waiting(error):
                        dlog("❌ Phone mic HTTPS listener unavailable: \(error)", category: .calibration)
                        self.hasError = true
                        self.statusMessage = error.localizedDescription
                        self.stop()
                    default:
                        break
                    }
                }
            }
            httpsListener = tlsListener
            sessionToken = token
            self.onMeasurement = onMeasurement
            resetMeasurements()
            isRunning = true

            let expiryWork = DispatchWorkItem { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, self.sessionToken == token else { return }
                    self.stop()
                }
            }
            sessionExpiry = expiryWork
            let remaining = max(0, expiry.timeIntervalSinceNow)
            DispatchQueue.main.asyncAfter(wallDeadline: .now() + remaining, execute: expiryWork)
            tlsListener.start(queue: .main)
        } catch {
            dlog("❌ Failed to start phone mic calibration server: \(error)", category: .calibration)
            hasError = true
            statusMessage = error.localizedDescription
            stop()
        }
    }

    public func stop() {
        sessionToken = nil
        sessionExpiry?.cancel()
        sessionExpiry = nil
        playWorkItem?.cancel()
        playWorkItem = nil
        httpsListener?.cancel()
        httpsListener = nil
        certificateProfileURL = nil
        Self.removeProfileDirectory(profileDirectory)
        profileDirectory = nil
        for (connection, deadline) in connections.values {
            deadline.cancel()
            connection.cancel()
        }
        connections.removeAll()
        audioPlayer?.stop()
        audioPlayer = nil
        isPlayingTestTone = false
        isRunning = false
        phoneConnected = false
        qrImage = nil
        testSignalWAV = .init()
        onMeasurement = nil
        if !hasError {
            statusMessage = nil
        }
    }

    public func resetMeasurements() {
        results.removeAll()
        latestResult = nil
        averageResult = nil
        measurementCount = 0
    }

    // MARK: - HTTP Connection Handling

    private func handleConnection(_ connection: NWConnection) {
        guard connections.count < Self.maxConnections else {
            connection.cancel()
            return
        }

        let id = ObjectIdentifier(connection)
        let deadline = DispatchWorkItem { [weak self, weak connection] in
            MainActor.assumeIsolated {
                guard let connection else { return }
                self?.closeConnection(connection)
            }
        }
        connections[id] = (connection, deadline)
        connection.stateUpdateHandler = { [weak self, weak connection] state in
            MainActor.assumeIsolated {
                guard let self, let connection else { return }
                switch state {
                case .cancelled,
                     .failed:
                    self.closeConnection(connection)
                default:
                    break
                }
            }
        }
        connection.start(queue: .main)
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.connectionTimeout, execute: deadline)
        receiveHTTPRequest(on: connection, buffer: Data())
    }

    private func closeConnection(_ connection: NWConnection) {
        guard let entry = connections.removeValue(forKey: ObjectIdentifier(connection)) else { return }
        entry.deadline.cancel()
        connection.stateUpdateHandler = nil
        connection.cancel()
    }

    private func receiveHTTPRequest(on connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            MainActor.assumeIsolated {
                guard let self, self.connections[ObjectIdentifier(connection)] != nil,
                      let token = self.sessionToken else { return }
                if let error {
                    dlog("⚠️ Phone mic socket receive error: \(error)", category: .calibration)
                    self.closeConnection(connection)
                    return
                }

                var updated = buffer
                if let data {
                    updated.append(data)
                }
                self.processRequest(updated, on: connection, token: token, isComplete: isComplete)
            }
        }
    }

    private func processRequest(
        _ request: Data,
        on connection: NWConnection,
        token: String,
        isComplete: Bool
    ) {
        guard let boundary = request.range(of: Data("\r\n\r\n".utf8)) else {
            if request.count > Self.maxHeaderBytes {
                rejectRequest(
                    on: connection,
                    status: "431 Request Header Fields Too Large",
                    message: "Headers are too large."
                )
            } else if isComplete {
                closeConnection(connection)
            } else {
                receiveHTTPRequest(on: connection, buffer: request)
            }
            return
        }
        guard boundary.upperBound <= Self.maxHeaderBytes else {
            rejectRequest(
                on: connection,
                status: "431 Request Header Fields Too Large",
                message: "Headers are too large."
            )
            return
        }
        guard let header = String(bytes: request[..<boundary.lowerBound], encoding: .utf8) else {
            rejectRequest(on: connection, status: "400 Bad Request", message: "Invalid request headers.")
            return
        }
        let lines = header.components(separatedBy: "\r\n")
        let parts = lines.first?.split(separator: " ", omittingEmptySubsequences: false) ?? []
        guard parts.count == 3, !parts[0].isEmpty, parts[1].hasPrefix("/"),
              parts[2] == "HTTP/1.1" || parts[2] == "HTTP/1.0",
              let contentLength = Self.parseContentLength(from: lines.dropFirst())
        else {
            rejectRequest(on: connection, status: "400 Bad Request", message: "Invalid request headers.")
            return
        }

        let method = parts[0]
        let path = parts[1]
        if path.hasPrefix("/api/"), !Self.isAuthorized(headers: lines.dropFirst(), token: token) {
            rejectRequest(on: connection, status: "401 Unauthorized", message: "Scan the current QR code to connect.")
            return
        }
        let maxBody = method == "POST" && path == "/api/upload" ? Self.maxUploadBytes : 0
        guard contentLength <= maxBody else {
            rejectRequest(
                on: connection,
                status: "413 Payload Too Large",
                message: "Request body exceeds the allowed size."
            )
            return
        }
        let bodyLength = request.count - boundary.upperBound
        if bodyLength == contentLength {
            routeRequest(
                method: method,
                path: path,
                body: request.subdata(in: boundary.upperBound..<request.count),
                on: connection
            )
        } else if bodyLength > contentLength || isComplete {
            rejectRequest(on: connection, status: "400 Bad Request", message: "Invalid request body.")
        } else {
            receiveHTTPRequest(on: connection, buffer: request)
        }
    }

    private func rejectRequest(on connection: NWConnection, status: String, message: String) {
        sendJSON(on: connection, status: status, object: ["ok": false, "error": message])
    }

    private func routeRequest(
        method: Substring,
        path: Substring,
        body: Data,
        on connection: NWConnection
    ) {
        if method == "GET", path == "/" {
            sendResponse(
                on: connection,
                status: "200 OK",
                contentType: "text/html; charset=utf-8",
                body: Data(Self.phoneHTML.utf8)
            )
            return
        }

        if method == "GET", path == "/api/ping" {
            phoneConnected = true
            sendResponse(
                on: connection,
                status: "200 OK",
                contentType: "application/json; charset=utf-8",
                body: Data("{\"ok\":true}".utf8)
            )
            return
        }

        if method == "POST", path == "/api/play" {
            phoneConnected = true
            playTestSweep(on: connection)
            return
        }

        if method == "POST", path == "/api/upload" {
            phoneConnected = true
            handleUpload(wavData: body, on: connection)
            return
        }

        sendResponse(
            on: connection,
            status: "404 Not Found",
            contentType: "application/json; charset=utf-8",
            body: Data("{\"ok\":false,\"error\":\"Not found\"}".utf8)
        )
    }

    private func playTestSweep(on connection: NWConnection) {
        guard let token = sessionToken else {
            closeConnection(connection)
            return
        }
        guard !isPlayingTestTone else {
            sendJSON(on: connection, status: "409 Conflict", object: [
                "ok": false,
                "error": "Test signal is already playing.",
            ])
            return
        }

        do {
            let player = try AVAudioPlayer(data: testSignalWAV)
            player.prepareToPlay()
            isPlayingTestTone = true
            audioPlayer = player
            let duration = player.duration
            guard player.play() else {
                isPlayingTestTone = false
                audioPlayer = nil
                sendJSON(on: connection, status: "500 Internal Server Error", object: [
                    "ok": false,
                    "error": "Failed to start audio playback.",
                ])
                return
            }

            playWorkItem?.cancel()
            let workItem = DispatchWorkItem { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, self.sessionToken == token else { return }
                    self.isPlayingTestTone = false
                    self.playWorkItem = nil
                    self.audioPlayer = nil
                    guard self.connections[ObjectIdentifier(connection)] != nil else { return }
                    self.sendJSON(on: connection, status: "200 OK", object: [
                        "ok": true,
                        "message": "Test signal played.",
                    ])
                }
            }
            playWorkItem = workItem
            DispatchQueue.main.asyncAfter(deadline: .now() + duration + 0.15, execute: workItem)
        } catch {
            isPlayingTestTone = false
            dlog("❌ AVAudioPlayer failed: \(error)", category: .calibration)
            sendJSON(on: connection, status: "500 Internal Server Error", object: [
                "ok": false,
                "error": error.localizedDescription,
            ])
        }
    }

    private func handleUpload(wavData: Data, on connection: NWConnection) {
        guard !wavData.isEmpty else {
            sendJSON(on: connection, status: "400 Bad Request", object: [
                "ok": false,
                "error": "Empty audio upload.",
            ])
            return
        }

        do {
            let result = try PhoneMicRoomAnalyzer.analyzeRecording(wavData)
            results.append(result)
            latestResult = result
            measurementCount = results.count
            let avg = PhoneMicRoomAnalyzer.averageMeasurements(results)
            averageResult = avg
            if PhoneMicRoomAnalyzer.isTrustedForCorrection(result), let avg {
                _ = onMeasurement?(avg)
            }

            let responsePayload: [String: Any] = try [
                "ok": true,
                "measurement_index": results.count,
                "latest": Self.encodeToJSONObject(result),
                "average": Self.encodeToJSONObject(avg),
            ]
            sendJSON(on: connection, status: "200 OK", object: responsePayload)
        } catch {
            dlog("⚠️ Phone mic recording rejected: \(error.localizedDescription)", category: .calibration)
            sendJSON(on: connection, status: "400 Bad Request", object: [
                "ok": false,
                "error": error.localizedDescription,
            ])
        }
    }

    private func sendJSON(on connection: NWConnection, status: String, object: [String: Any]) {
        let body = (try? JSONSerialization.data(withJSONObject: object, options: []))
            ?? Data("{\"ok\":false,\"error\":\"Serialization error\"}".utf8)
        sendResponse(on: connection, status: status, contentType: "application/json; charset=utf-8", body: body)
    }

    private func sendResponse(on connection: NWConnection, status: String, contentType: String, body: Data) {
        let headers = "HTTP/1.1 \(status)\r\n"
            + "Content-Type: \(contentType)\r\n"
            + "Content-Length: \(body.count)\r\n"
            + "Cache-Control: no-store\r\n"
            + "Referrer-Policy: no-referrer\r\n"
            + "Content-Security-Policy: frame-ancestors 'none'; connect-src 'self'\r\n"
            + "Connection: close\r\n\r\n"
        var payload = Data(headers.utf8)
        payload.append(body)
        send(payload, on: connection)
    }

    private func send(_ payload: Data, on connection: NWConnection) {
        connection.send(content: payload, completion: .contentProcessed { [weak self] _ in
            MainActor.assumeIsolated {
                self?.closeConnection(connection)
            }
        })
    }

    // MARK: - Static Utilities

    static func parseContentLength(from headers: ArraySlice<String>) -> Int? {
        var length: Int?
        for header in headers {
            guard let separator = header.firstIndex(of: ":"), separator != header.startIndex,
                  !header[..<separator].contains(where: \.isWhitespace) else { return nil }
            switch header[..<separator].lowercased() {
            case "transfer-encoding":
                return nil
            case "content-length":
                let raw = header[header.index(after: separator)...].trimmingCharacters(in: .whitespaces)
                guard length == nil, !raw.isEmpty,
                      raw.utf8.allSatisfy({ (48...57).contains($0) }),
                      let parsed = Int(raw) else { return nil }
                length = parsed
            default:
                break
            }
        }
        return length ?? 0
    }

    static func isAuthorized(headers: ArraySlice<String>, token: String) -> Bool {
        let prefix = "authorization:"
        let matches = headers.filter { $0.prefix(prefix.count).lowercased() == prefix }
        guard matches.count == 1, let header = matches.first else { return false }
        let value = header.dropFirst(prefix.count).trimmingCharacters(in: .whitespaces)
        let expected = "Bearer \(token)"
        guard value.utf8.count == expected.utf8.count, !token.isEmpty else { return false }
        return zip(value.utf8, expected.utf8).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0
    }

    static func generateSessionToken() throws -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        guard status == errSecSuccess else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
        }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    static func listenerParameters(address: String, port: UInt16, tls: NWProtocolTLS.Options?) -> NWParameters {
        let parameters = NWParameters(tls: tls, tcp: NWProtocolTCP.Options())
        parameters.acceptLocalOnly = true
        parameters.requiredLocalEndpoint = .hostPort(host: .init(address), port: .init(integerLiteral: port))
        return parameters
    }

    private static func encodeToJSONObject(_ value: some Encodable) throws -> Any {
        let data = try JSONEncoder().encode(value)
        return try JSONSerialization.jsonObject(with: data, options: [])
    }

    public static func detectLANIPv4() -> String? {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let firstAddr = ifaddr else { return nil }
        defer { freeifaddrs(firstAddr) }

        var fallbackIP: String?
        var ptr: UnsafeMutablePointer<ifaddrs>? = firstAddr
        while let current = ptr {
            let interface = current.pointee
            let flags = Int32(interface.ifa_flags)
            let isUp = (flags & (IFF_UP | IFF_RUNNING)) == (IFF_UP | IFF_RUNNING)
            let isLoopback = (flags & IFF_LOOPBACK) != 0
            let name = String(cString: interface.ifa_name)
            if isUp, !isLoopback, name.hasPrefix("en"), let addr = interface.ifa_addr,
               addr.pointee.sa_family == UInt8(AF_INET) {
                var hostname = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                if getnameinfo(
                    addr,
                    socklen_t(addr.pointee.sa_len),
                    &hostname,
                    socklen_t(hostname.count),
                    nil,
                    0,
                    NI_NUMERICHOST
                ) == 0 {
                    let ip = String(cString: hostname)
                    if name == "en0" {
                        return ip
                    }
                    if fallbackIP == nil {
                        fallbackIP = ip
                    }
                }
            }
            ptr = interface.ifa_next
        }
        return fallbackIP
    }

    public static func generateQRImage(for text: String) -> NSImage? {
        guard let data = text.data(using: .utf8),
              let filter = CIFilter(name: "CIQRCodeGenerator") else { return nil }
        filter.setValue(data, forKey: "inputMessage")
        filter.setValue("M", forKey: "inputCorrectionLevel")
        guard let output = filter.outputImage else { return nil }
        let scaled = output.transformed(by: CGAffineTransform(scaleX: 8, y: 8))
        let rep = NSCIImageRep(ciImage: scaled)
        let image = NSImage(size: rep.size)
        image.addRepresentation(rep)
        return image
    }

    static func makeSessionCredentials(
        lanIP: String,
        expiresAt: Date
    ) throws -> (identity: SecIdentity, name: String, profile: Data) {
        guard IPv4Address(lanIP) != nil else {
            throw NSError(domain: "PhoneMicServer", code: 5, userInfo: [
                NSLocalizedDescriptionKey: "Invalid calibration network address.",
            ])
        }

        let directory = try makePrivateDirectory()
        let credentials = Result { try makeSessionCredentials(in: directory, lanIP: lanIP, expiresAt: expiresAt) }
        try FileManager.default.removeItem(at: directory)
        return try credentials.get()
    }

    private static func makeSessionCredentials(
        in directory: URL, lanIP: String, expiresAt: Date
    ) throws -> (identity: SecIdentity, name: String, profile: Data) {
        let sessionID = UUID()
        let name = "SystemEQ Room Calibration \(sessionID.uuidString.prefix(8))"
        let caConfig = directory.appendingPathComponent("ca.cnf")
        let caKey = directory.appendingPathComponent("ca.key")
        let caCert = directory.appendingPathComponent("ca.pem")
        let caDER = directory.appendingPathComponent("ca.cer")
        let leafConfig = directory.appendingPathComponent("leaf.cnf")
        let leafKey = directory.appendingPathComponent("leaf.key")
        let leafKeyDER = directory.appendingPathComponent("leaf-key.der")
        let leafCSR = directory.appendingPathComponent("leaf.csr")
        let leafCert = directory.appendingPathComponent("leaf.cer")

        try """
        [req]
        distinguished_name = subject
        x509_extensions = constraints
        prompt = no
        [subject]
        CN = \(name)
        [constraints]
        basicConstraints = critical,CA:TRUE,pathlen:0
        keyUsage = critical,keyCertSign,cRLSign
        subjectKeyIdentifier = hash
        """.write(to: caConfig, atomically: true, encoding: .utf8)

        try """
        basicConstraints = critical,CA:FALSE
        keyUsage = critical,digitalSignature,keyEncipherment
        extendedKeyUsage = serverAuth
        subjectKeyIdentifier = hash
        authorityKeyIdentifier = keyid,issuer
        subjectAltName = IP:\(lanIP)
        """.write(to: leafConfig, atomically: true, encoding: .utf8)

        try runOpenSSL([
            "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-sha256",
            "-keyout", caKey.path, "-out", caCert.path,
            "-days", "1", "-config", caConfig.path,
        ])
        try runOpenSSL([
            "req", "-new", "-newkey", "rsa:2048", "-nodes", "-sha256",
            "-keyout", leafKey.path, "-out", leafCSR.path,
            "-subj", "/CN=\(lanIP)",
        ])
        try runOpenSSL([
            "x509", "-req", "-in", leafCSR.path, "-CA", caCert.path, "-CAkey", caKey.path,
            "-set_serial", "0x" + sessionID.uuidString.replacingOccurrences(of: "-", with: ""),
            "-outform", "DER", "-out", leafCert.path, "-days", "1", "-sha256", "-extfile", leafConfig.path,
        ])
        try runOpenSSL(["x509", "-in", caCert.path, "-outform", "DER", "-out", caDER.path])
        try runOpenSSL(["rsa", "-in", leafKey.path, "-outform", "DER", "-out", leafKeyDER.path])

        let certificateData = try Data(contentsOf: leafCert)
        let keyData = try Data(contentsOf: leafKeyDER)
        let attributes: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeRSA,
            kSecAttrKeyClass as String: kSecAttrKeyClassPrivate,
        ]
        guard let certificate = SecCertificateCreateWithData(nil, certificateData as CFData),
              let key = SecKeyCreateWithData(keyData as CFData, attributes as CFDictionary, nil),
              let identity = SecIdentityCreate(nil, certificate, key)
        else {
            throw NSError(domain: "PhoneMicServer", code: 6, userInfo: [
                NSLocalizedDescriptionKey: "Failed to assemble the temporary TLS identity.",
            ])
        }

        let root = try Data(contentsOf: caDER)
        let identifier = "com.denzam.SystemEQ.room-calibration." + sessionID.uuidString.lowercased()
        let certificatePayload: [String: Any] = [
            "PayloadType": "com.apple.security.root",
            "PayloadVersion": 1,
            "PayloadIdentifier": identifier + ".root",
            "PayloadUUID": UUID().uuidString,
            "PayloadDisplayName": name,
            "PayloadCertificateFileName": name + ".cer",
            "PayloadContent": root,
        ]
        let profile: [String: Any] = [
            "PayloadType": "Configuration",
            "PayloadVersion": 1,
            "PayloadIdentifier": identifier,
            "PayloadUUID": sessionID.uuidString,
            "PayloadDisplayName": name,
            "PayloadOrganization": "SystemEQ",
            "PayloadRemovalDisallowed": false,
            "TargetDeviceType": 1,
            "RemovalDate": expiresAt,
            "PayloadContent": [certificatePayload],
        ]
        return try (identity, name, PropertyListSerialization.data(fromPropertyList: profile, format: .xml, options: 0))
    }

    private static func makePrivateDirectory() throws -> URL {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("systemeq-room-calibration-XXXXXX")
            .path
        var template = Array(path.utf8CString)
        guard mkdtemp(&template) != nil else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        return URL(fileURLWithPath: String(cString: template), isDirectory: true)
    }

    nonisolated private static func removeProfileDirectory(_ directory: URL?) {
        guard let directory else { return }
        do {
            try FileManager.default.removeItem(at: directory)
        } catch {
            Task { @MainActor in
                dlog("Phone mic temporary profile cleanup failed: \(error)", category: .calibration)
            }
        }
    }

    private static func runOpenSSL(_ arguments: [String]) throws {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")
        proc.arguments = arguments
        let stderrPipe = Pipe()
        proc.standardError = stderrPipe
        try proc.run()
        let errData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        if proc.terminationStatus != 0 {
            let errText = String(data: errData, encoding: .utf8) ?? ""
            throw NSError(domain: "OpenSSL", code: Int(proc.terminationStatus), userInfo: [
                NSLocalizedDescriptionKey: "openssl failed (\(proc.terminationStatus)): \(errText)",
            ])
        }
    }

    // MARK: - Mobile HTML Pages

    private static let phoneHTML = """
    <!doctype html>
    <html lang="uk">
    <head>
      <meta charset="utf-8" />
      <meta name="viewport" content="width=device-width, initial-scale=1, viewport-fit=cover" />
      <title>SystemEQ — Мікрофон телефону</title>
      <style>
        * { box-sizing: border-box; -webkit-tap-highlight-color: transparent; }
        html, body { margin: 0; padding: 0; background: #101216; color: #f4f6f8; font-family: -apple-system, BlinkMacSystemFont, sans-serif; overflow-x: hidden; }
        body { padding: max(16px, env(safe-area-inset-top)) 16px max(24px, env(safe-area-inset-bottom)); }
        .card { max-width: 520px; margin: 0 auto; background: #1b2028; border-radius: 18px; padding: 20px; box-shadow: 0 8px 30px rgba(0,0,0,.35); }
        h1 { font-size: 22px; margin: 0 0 8px; line-height: 1.25; }
        p { color: #b7c0cc; font-size: 15px; line-height: 1.45; margin: 0 0 14px; }
        button { width: 100%; min-height: 52px; padding: 14px 16px; border: 0; border-radius: 14px; font-size: 17px; font-weight: 600; cursor: pointer; margin-top: 10px; touch-action: manipulation; }
        .primary { background: #3b82f6; color: #fff; }
        .secondary { background: #2a313d; color: #e5e7eb; }
        .primary:disabled { opacity: 0.45; cursor: not-allowed; }
        .meter-wrap { height: 14px; background: #11151b; border-radius: 999px; overflow: hidden; margin: 14px 0; }
        .meter-bar { height: 100%; width: 0%; background: linear-gradient(90deg, #22c55e, #eab308, #ef4444); transition: width 60ms linear; }
        .status { margin-top: 14px; padding: 12px; border-radius: 10px; background: #13171e; font-size: 14px; white-space: pre-wrap; }
        .warn { color: #fbbf24; }
        .ok { color: #4ade80; }
        .err { color: #f87171; }
      </style>
    </head>
    <body>
      <div class="card">
        <h1>Мікрофон для калібрування</h1>
        <p>Покладіть або зафіксуйте телефон там, де ви слухаєте музику. Намагайтеся зберігати тишу під час заміру.</p>
        <button id="btnEnable" class="secondary">1. Увімкнути мікрофон</button>
        <div class="meter-wrap"><div id="meterBar" class="meter-bar"></div></div>
        <button id="btnMeasure" class="primary" disabled>2. Запустити замір (~5 сек)</button>
        <div id="status" class="status">Очікування доступу до мікрофона...</div>
      </div>

    <script>
    (() => {
      const btnEnable = document.getElementById("btnEnable");
      const btnMeasure = document.getElementById("btnMeasure");
      const meterBar = document.getElementById("meterBar");
      const statusEl = document.getElementById("status");

      let audioCtx = null;
      let stream = null;
      let recordingChunks = [];
      let isRecording = false;
      let currentSampleRate = 48000;

      function setStatus(msg, cls = "") {
        statusEl.textContent = msg;
        statusEl.className = "status " + cls;
      }

      const token = window.location.hash.slice(1);
      if (!/^[0-9a-f]{64}$/.test(token)) {
        btnEnable.disabled = true;
        setStatus("Відскануйте актуальний QR-код на Mac.", "err");
        return;
      }

      function stopMicrophone() {
        isRecording = false;
        recordingChunks = [];
        if (stream) stream.getTracks().forEach((track) => track.stop());
        if (audioCtx && audioCtx.state !== "closed") audioCtx.close();
        stream = null;
        audioCtx = null;
        btnMeasure.disabled = true;
      }

      window.addEventListener("pagehide", stopMicrophone);

      async function request(path, options = {}) {
        const response = await fetch(path, {
          ...options,
          headers: { ...options.headers, Authorization: "Bearer " + token },
          credentials: "omit",
          redirect: "error"
        });
        if (response.status === 401) {
          stopMicrophone();
          throw new Error("Сеанс завершився. Відскануйте актуальний QR-код на Mac.");
        }
        return response;
      }

      function encodeWav(samples, sampleRate) {
        const buffer = new ArrayBuffer(44 + samples.length * 2);
        const view = new DataView(buffer);
        const writeStr = (off, str) => { for (let i = 0; i < str.length; i++) view.setUint8(off + i, str.charCodeAt(i)); };
        writeStr(0, "RIFF");
        view.setUint32(4, 36 + samples.length * 2, true);
        writeStr(8, "WAVE");
        writeStr(12, "fmt ");
        view.setUint32(16, 16, true);
        view.setUint16(20, 1, true);
        view.setUint16(22, 1, true);
        view.setUint32(24, sampleRate, true);
        view.setUint32(28, sampleRate * 2, true);
        view.setUint16(32, 2, true);
        view.setUint16(34, 16, true);
        writeStr(36, "data");
        view.setUint32(40, samples.length * 2, true);
        let offset = 44;
        for (let i = 0; i < samples.length; i++) {
          const s = Math.max(-1, Math.min(1, samples[i]));
          view.setInt16(offset, s < 0 ? s * 0x8000 : s * 0x7fff, true);
          offset += 2;
        }
        return new Blob([buffer], { type: "audio/wav" });
      }

      btnEnable.addEventListener("click", async () => {
        btnEnable.disabled = true;
        try {
          if (!navigator.mediaDevices || !navigator.mediaDevices.getUserMedia) {
            throw new Error("Браузер заблокував мікрофон. Перевірте, чи сторінка відкрита через HTTPS.");
          }
          stream = await navigator.mediaDevices.getUserMedia({
            audio: {
              echoCancellation: false,
              noiseSuppression: false,
              autoGainControl: false,
              channelCount: 1
            }
          });
          const AudioContextCls = window.AudioContext || window.webkitAudioContext;
          audioCtx = new AudioContextCls();
          await audioCtx.resume();
          currentSampleRate = audioCtx.sampleRate;

          const source = audioCtx.createMediaStreamSource(stream);
          const processor = audioCtx.createScriptProcessor(2048, 1, 1);
          const silentGain = audioCtx.createGain();
          silentGain.gain.value = 0.0;

          processor.onaudioprocess = (ev) => {
            const input = ev.inputBuffer.getChannelData(0);
            let peak = 0;
            for (let i = 0; i < input.length; i++) {
              const a = Math.abs(input[i]);
              if (a > peak) peak = a;
            }
            meterBar.style.width = Math.min(100, Math.round(peak * 180)) + "%";
            if (isRecording) {
              recordingChunks.push(new Float32Array(input));
            }
          };

          source.connect(processor);
          processor.connect(silentGain);
          silentGain.connect(audioCtx.destination);

          const pingResp = await request("/api/ping");
          if (!pingResp.ok) {
            throw new Error("Mac не відповів (код " + pingResp.status + ").");
          }
          btnMeasure.disabled = false;
          setStatus("Мікрофон готовий (" + currentSampleRate + " Гц). Натисніть «Запустити замір».", "ok");
        } catch (err) {
          stopMicrophone();
          btnEnable.disabled = false;
          setStatus("Не вдалося ввімкнути мікрофон: " + err.message, "err");
        }
      });

      btnMeasure.addEventListener("click", async () => {
        if (!audioCtx || isRecording) return;
        btnMeasure.disabled = true;
        try {
          if (audioCtx.state !== "running") {
            await audioCtx.resume();
          }
          if (audioCtx.state !== "running") {
            throw new Error("Браузер призупинив аудіо. Натисніть кнопку ще раз.");
          }
          recordingChunks = [];
          isRecording = true;
          setStatus("Запис почався... Зараз Mac відтворить тестовий сигнал.", "");

          await new Promise((r) => setTimeout(r, 300));
          const playResp = await request("/api/play", { method: "POST" });
          const playJson = await playResp.json();
          if (!playResp.ok || !playJson.ok) {
            throw new Error(playJson.error || "Не вдалося відтворити сигнал на Mac.");
          }
          await new Promise((r) => setTimeout(r, 600));
          isRecording = false;

          const totalLen = recordingChunks.reduce((acc, c) => acc + c.length, 0);
          const merged = new Float32Array(totalLen);
          let pos = 0;
          for (const chunk of recordingChunks) {
            merged.set(chunk, pos);
            pos += chunk.length;
          }

          setStatus("Аналізуємо запис на Mac...", "");
          const wavBlob = encodeWav(merged, currentSampleRate);
          const upResp = await request("/api/upload", {
            method: "POST",
            headers: { "Content-Type": "audio/wav" },
            body: wavBlob
          });
          const upJson = await upResp.json();
          if (!upResp.ok || !upJson.ok) {
            throw new Error(upJson.error || "Помилка аналізу.");
          }

          const latest = upJson.latest;
          let msg = "Замір #" + upJson.measurement_index + " готовий!\\n";
          msg += "Сигнал/шум: " + latest.snr_db.toFixed(1) + " дБ\\n";
          if (latest.warnings && latest.warnings.length) {
            msg += "Увага: " + latest.warnings.join(" ") + "\\n";
          }
          if (latest.suggestions && latest.suggestions.length) {
            msg += "Знайдені гудіння кімнати:\\n";
            for (const s of latest.suggestions) {
              msg += "• " + s.frequency_hz + " Гц (+" + s.excess_db.toFixed(1) + " дБ) -> прибрати " + s.recommended_gain_db.toFixed(1) + " дБ\\n";
            }
          } else {
            msg += "Виражених кімнатних резонансів не виявлено.";
          }
          setStatus(msg, latest.warnings.length ? "warn" : "ok");
        } catch (err) {
          isRecording = false;
          setStatus("Помилка заміру: " + err.message, "err");
        } finally {
          btnMeasure.disabled = !audioCtx;
        }
      });
    })();
    </script>
    </body>
    </html>
    """
}
