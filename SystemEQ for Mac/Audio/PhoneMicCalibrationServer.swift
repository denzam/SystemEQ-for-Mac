//
//  PhoneMicCalibrationServer.swift
//  SystemEQ for Mac
//
//  Self-contained native Swift HTTP/HTTPS server, Root CA manager, QR generator,
//  and AVAudioPlayer playback for phone-mic room calibration.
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
    @Published public private(set) var httpsURLString: String?
    @Published public private(set) var httpSetupURLString: String?
    @Published public private(set) var latestResult: PhoneMicAnalysisResult?
    @Published public private(set) var averageResult: PhoneMicAverageResult?
    @Published public var statusMessage: String?
    @Published public var hasError = false

    private var httpsListener: NWListener?
    private var httpListener: NWListener?
    private var audioPlayer: AVAudioPlayer?
    private var playWorkItem: DispatchWorkItem?
    private var isPlayingTestTone = false
    private var results: [PhoneMicAnalysisResult] = []
    private var testSignalWAV: Data = .init()
    private var caDERData: Data = .init()
    private var onMeasurement: ((PhoneMicAverageResult) -> Bool)?

    private static let maxUploadBytes = 20 * 1024 * 1024
    private static let preferredHTTPSPort: UInt16 = 8443
    private static let preferredHTTPPort: UInt16 = 8444

    public init() {}

    deinit {
        httpsListener?.cancel()
        httpListener?.cancel()
    }

    // MARK: - Lifecycle

    public func start(onMeasurement: @escaping (PhoneMicAverageResult) -> Bool) {
        stop()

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
            let caFiles = try Self.ensureLocalRootCA()
            caDERData = try Data(contentsOf: caFiles.caDER)
            let identity = try Self.createLeafIdentity(
                lanIP: lanIP,
                caCert: caFiles.caCertPEM,
                caKey: caFiles.caKeyPEM
            )
            testSignalWAV = PhoneMicRoomAnalyzer.encodeWAV(
                samples: PhoneMicRoomAnalyzer.generateTestSignalSamples()
            )

            let tlsOptions = NWProtocolTLS.Options()
            if let secIdentity = sec_identity_create(identity) {
                sec_protocol_options_set_local_identity(tlsOptions.securityProtocolOptions, secIdentity)
            } else {
                throw NSError(domain: "PhoneMicServer", code: 1, userInfo: [
                    NSLocalizedDescriptionKey: "Failed to create TLS identity.",
                ])
            }

            let httpsParams = NWParameters(tls: tlsOptions, tcp: NWProtocolTCP.Options())
            let httpParams = NWParameters(tls: nil, tcp: NWProtocolTCP.Options())

            let tlsPort = NWEndpoint.Port(rawValue: Self.preferredHTTPSPort) ?? .https
            let plainPort = NWEndpoint.Port(rawValue: Self.preferredHTTPPort) ?? .http

            let tlsListener = try NWListener(using: httpsParams, on: tlsPort)
            let plainListener = try NWListener(using: httpParams, on: plainPort)

            tlsListener.newConnectionHandler = { [weak self] conn in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        self?.handleConnection(conn, isTLS: true)
                    }
                }
            }
            plainListener.newConnectionHandler = { [weak self] conn in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        self?.handleConnection(conn, isTLS: false)
                    }
                }
            }

            tlsListener.stateUpdateHandler = { [weak self] state in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        if case let .failed(err) = state {
                            dlog("❌ Phone mic HTTPS listener failed: \(err)", category: .calibration)
                            self?.hasError = true
                            self?.statusMessage = err.localizedDescription
                            self?.stop()
                        }
                    }
                }
            }
            plainListener.stateUpdateHandler = { [weak self] state in
                if case let .failed(err) = state {
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated {
                            dlog("⚠️ Phone mic HTTP helper listener failed: \(err)", category: .calibration)
                            self?.httpSetupURLString = nil
                        }
                    }
                }
            }

            tlsListener.start(queue: .main)
            plainListener.start(queue: .main)

            httpsListener = tlsListener
            httpListener = plainListener
            self.onMeasurement = onMeasurement
            results.removeAll()
            latestResult = nil
            averageResult = nil
            measurementCount = 0
            phoneConnected = false
            hasError = false

            let httpsURL = "https://\(lanIP):\(Self.preferredHTTPSPort)/"
            let httpURL = "http://\(lanIP):\(Self.preferredHTTPPort)/"
            httpsURLString = httpsURL
            httpSetupURLString = httpURL
            qrImage = Self.generateQRImage(for: httpsURL)
            isRunning = true
            statusMessage = LocalizationManager.shared.localized(.phoneMicStatusWaiting)
            dlog("📱 Phone mic calibration server started at \(httpsURL)", category: .calibration)
        } catch {
            dlog("❌ Failed to start phone mic calibration server: \(error)", category: .calibration)
            hasError = true
            statusMessage = error.localizedDescription
            stop()
        }
    }

    public func stop() {
        playWorkItem?.cancel()
        playWorkItem = nil
        httpsListener?.cancel()
        httpsListener = nil
        httpListener?.cancel()
        httpListener = nil
        audioPlayer?.stop()
        audioPlayer = nil
        isPlayingTestTone = false
        isRunning = false
        onMeasurement = nil
    }

    public func resetMeasurements() {
        results.removeAll()
        latestResult = nil
        averageResult = nil
        measurementCount = 0
    }

    // MARK: - HTTP Connection Handling

    private func handleConnection(_ connection: NWConnection, isTLS: Bool) {
        connection.start(queue: .main)
        receiveHTTPRequest(on: connection, buffer: Data(), isTLS: isTLS)
    }

    private func receiveHTTPRequest(on connection: NWConnection, buffer: Data, isTLS: Bool) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else {
                        connection.cancel()
                        return
                    }
                    if let error {
                        dlog("⚠️ Phone mic socket receive error: \(error)", category: .calibration)
                        connection.cancel()
                        return
                    }

                    var updated = buffer
                    if let data {
                        updated.append(data)
                    }

                    if updated.count > Self.maxUploadBytes + 16384 {
                        self.sendResponse(
                            on: connection,
                            status: "413 Payload Too Large",
                            contentType: "application/json; charset=utf-8",
                            body: Data("{\"ok\":false,\"error\":\"Payload exceeds 20 MB limit\"}".utf8)
                        )
                        return
                    }

                    if let headerRange = updated.range(of: Data("\r\n\r\n".utf8)) {
                        let headerData = updated.subdata(in: 0..<headerRange.lowerBound)
                        let headerStr = String(data: headerData, encoding: .isoLatin1) ?? ""
                        guard let contentLength = Self.parseContentLength(from: headerStr),
                              contentLength <= Self.maxUploadBytes else {
                            self.sendResponse(
                                on: connection,
                                status: "400 Bad Request",
                                contentType: "application/json; charset=utf-8",
                                body: Data("{\"ok\":false,\"error\":\"Invalid Content-Length\"}".utf8)
                            )
                            return
                        }
                        let bodyStart = headerRange.upperBound
                        let bodyLength = updated.count - bodyStart

                        if bodyLength >= contentLength {
                            let body = updated.subdata(in: bodyStart..<(bodyStart + contentLength))
                            self.routeRequest(header: headerStr, body: body, on: connection, isTLS: isTLS)
                            return
                        }
                    }

                    if isComplete {
                        connection.cancel()
                    } else {
                        self.receiveHTTPRequest(on: connection, buffer: updated, isTLS: isTLS)
                    }
                }
            }
        }
    }

    private func routeRequest(header: String, body: Data, on connection: NWConnection, isTLS: Bool) {
        let firstLine = header.components(separatedBy: "\r\n").first ?? ""
        let parts = firstLine.split(separator: " ")
        let method = parts.count >= 1 ? String(parts[0]) : "GET"
        let rawPath = parts.count >= 2 ? String(parts[1]) : "/"
        let path = rawPath.split(separator: "?").first.map(String.init) ?? "/"

        if !isTLS {
            if method == "GET", path == "/ca.cer" {
                sendCertificateResponse(on: connection)
                return
            }
            let targetHTTPS = httpsURLString ?? "https://127.0.0.1:\(Self.preferredHTTPSPort)/"
            let html = Self.launcherHTML(httpsURL: targetHTTPS)
            sendResponse(
                on: connection,
                status: "200 OK",
                contentType: "text/html; charset=utf-8",
                body: Data(html.utf8)
            )
            return
        }

        if method == "GET", path == "/" {
            phoneConnected = true
            sendResponse(
                on: connection,
                status: "200 OK",
                contentType: "text/html; charset=utf-8",
                body: Data(Self.phoneHTML.utf8)
            )
            return
        }

        if method == "GET", path == "/ca.cer" {
            sendCertificateResponse(on: connection)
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
                sendJSON(on: connection, status: "500 Internal Server Error", object: [
                    "ok": false,
                    "error": "Failed to start audio playback.",
                ])
                return
            }

            playWorkItem?.cancel()
            let workItem = DispatchWorkItem { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, self.isRunning else { return }
                    self.isPlayingTestTone = false
                    self.playWorkItem = nil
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
            if let avg {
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

    private func sendCertificateResponse(on connection: NWConnection) {
        let headers = "HTTP/1.1 200 OK\r\n"
            + "Content-Type: application/x-x509-ca-cert\r\n"
            + "Content-Disposition: attachment; filename=\"SystemEQ-RoomCal-CA.cer\"\r\n"
            + "Content-Length: \(caDERData.count)\r\n"
            + "Cache-Control: no-store\r\n"
            + "Connection: close\r\n\r\n"
        var payload = Data(headers.utf8)
        payload.append(caDERData)
        connection.send(content: payload, completion: .contentProcessed { _ in
            connection.cancel()
        })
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
            + "Connection: close\r\n\r\n"
        var payload = Data(headers.utf8)
        payload.append(body)
        connection.send(content: payload, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }

    // MARK: - Static Utilities

    static func parseContentLength(from header: String) -> Int? {
        for line in header.components(separatedBy: "\r\n") {
            if line.lowercased().hasPrefix("content-length:") {
                let raw = line.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces)
                guard let parsed = Int(raw), parsed >= 0 else { return nil }
                return parsed
            }
        }
        return 0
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
            let isUp = (flags & IFF_UP) != 0
            let isLoopback = (flags & IFF_LOOPBACK) != 0
            if isUp, !isLoopback, let addr = interface.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET) {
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
                    let name = String(cString: interface.ifa_name)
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

    private static func ensureLocalRootCA() throws -> (caCertPEM: URL, caKeyPEM: URL, caDER: URL) {
        let appSupport = try FileManager.default.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )
        let caDir = appSupport.appendingPathComponent("SystemEQ/MicCalibrationCA", isDirectory: true)
        try FileManager.default.createDirectory(at: caDir, withIntermediateDirectories: true)
        try setPermissions(0o700, on: caDir)

        let caCert = caDir.appendingPathComponent("ca_cert.pem")
        let caKey = caDir.appendingPathComponent("ca_key.pem")
        let caDER = caDir.appendingPathComponent("ca_cert.der")

        if !FileManager.default.fileExists(atPath: caCert.path) || !FileManager.default.fileExists(atPath: caKey.path) {
            let extPath = caDir.appendingPathComponent("ca_ext.cnf")
            try """
            [req]
            distinguished_name = req_distinguished_name
            x509_extensions = v3_ca
            prompt = no
            [req_distinguished_name]
            CN = SystemEQ Local Room Calibration CA
            [v3_ca]
            basicConstraints = critical,CA:TRUE
            keyUsage = critical,keyCertSign,cRLSign
            subjectKeyIdentifier = hash
            authorityKeyIdentifier = keyid:always,issuer
            """.write(to: extPath, atomically: true, encoding: .utf8)

            try runOpenSSL([
                "req", "-x509", "-newkey", "rsa:2048", "-nodes",
                "-keyout", caKey.path, "-out", caCert.path,
                "-days", "3650", "-config", extPath.path,
            ])
        }

        // The CA private key must never be group/world readable, including after upgrades.
        try setPermissions(0o600, on: caKey)
        try setPermissions(0o644, on: caCert)

        if !FileManager.default.fileExists(atPath: caDER.path) {
            try runOpenSSL(["x509", "-in", caCert.path, "-outform", "DER", "-out", caDER.path])
        }

        return (caCert, caKey, caDER)
    }

    private static func setPermissions(_ mode: Int, on url: URL) throws {
        try FileManager.default.setAttributes(
            [.posixPermissions: NSNumber(value: mode)],
            ofItemAtPath: url.path
        )
    }

    private static func createLeafIdentity(lanIP: String, caCert: URL, caKey: URL) throws -> SecIdentity {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("systemeq_tls_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        try setPermissions(0o700, on: tmpDir)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let keyPath = tmpDir.appendingPathComponent("server.key")
        let csrPath = tmpDir.appendingPathComponent("server.csr")
        let extPath = tmpDir.appendingPathComponent("server_ext.cnf")
        let crtPath = tmpDir.appendingPathComponent("server.crt")
        let p12Path = tmpDir.appendingPathComponent("server.p12")

        try """
        basicConstraints = CA:FALSE
        keyUsage = critical,digitalSignature,keyEncipherment
        extendedKeyUsage = serverAuth
        subjectKeyIdentifier = hash
        authorityKeyIdentifier = keyid,issuer
        subjectAltName = DNS:localhost,IP:127.0.0.1,IP:\(lanIP)
        """.write(to: extPath, atomically: true, encoding: .utf8)

        try runOpenSSL([
            "req", "-new", "-newkey", "rsa:2048", "-nodes",
            "-keyout", keyPath.path, "-out", csrPath.path,
            "-subj", "/CN=\(lanIP)",
        ])
        try setPermissions(0o600, on: keyPath)

        try runOpenSSL([
            "x509", "-req", "-in", csrPath.path,
            "-CA", caCert.path, "-CAkey", caKey.path, "-CAcreateserial",
            "-out", crtPath.path, "-days", "30", "-extfile", extPath.path,
        ])

        let passphrase = "systemeq-local"
        try runOpenSSL([
            "pkcs12", "-export",
            "-in", crtPath.path, "-inkey", keyPath.path,
            "-out", p12Path.path, "-passout", "pass:\(passphrase)",
        ])
        try setPermissions(0o600, on: p12Path)

        let p12Data = try Data(contentsOf: p12Path)
        var items: CFArray?
        let status = SecPKCS12Import(
            p12Data as CFData,
            [kSecImportExportPassphrase as String: passphrase] as CFDictionary,
            &items
        )
        guard status == errSecSuccess else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status), userInfo: [
                NSLocalizedDescriptionKey: "SecPKCS12Import failed (\(status)).",
            ])
        }
        return try identity(fromPKCS12Items: items)
    }

    nonisolated static func identity(fromPKCS12Items items: CFArray?) throws -> SecIdentity {
        guard let array = items as? [[String: Any]],
              let first = array.first,
              let identityAny = first[kSecImportItemIdentity as String] else {
            throw NSError(domain: "PhoneMicServer", code: 3, userInfo: [
                NSLocalizedDescriptionKey: "SecPKCS12Import returned no identity.",
            ])
        }
        let identityRef = identityAny as CFTypeRef
        guard CFGetTypeID(identityRef) == SecIdentityGetTypeID() else {
            throw NSError(domain: "PhoneMicServer", code: 2, userInfo: [
                NSLocalizedDescriptionKey: "SecPKCS12Import did not return a SecIdentity.",
            ])
        }
        // The CFTypeID check above guarantees this is a SecIdentity, not an arbitrary CF object.
        // swiftlint:disable:next force_cast
        return identityAny as! SecIdentity
    }

    private static func runOpenSSL(_ arguments: [String]) throws {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")
        proc.arguments = arguments
        let stderrPipe = Pipe()
        proc.standardError = stderrPipe
        try proc.run()
        proc.waitUntilExit()
        if proc.terminationStatus != 0 {
            let errData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
            let errText = String(data: errData, encoding: .utf8) ?? ""
            throw NSError(domain: "OpenSSL", code: Int(proc.terminationStatus), userInfo: [
                NSLocalizedDescriptionKey: "openssl failed (\(proc.terminationStatus)): \(errText)",
            ])
        }
    }

    // MARK: - Mobile HTML Pages

    private static func launcherHTML(httpsURL: String) -> String {
        """
        <!doctype html><html lang="uk"><head><meta charset="utf-8"/>
        <meta name="viewport" content="width=device-width,initial-scale=1,viewport-fit=cover"/>
        <title>SystemEQ — Підключення телефону</title>
        <style>
        *{box-sizing:border-box;-webkit-tap-highlight-color:transparent;}
        body{margin:0;padding:20px 16px 32px;font-family:-apple-system,BlinkMacSystemFont,sans-serif;background:#101216;color:#f4f6f8;}
        .card{max-width:480px;margin:0 auto;background:#1b2028;border-radius:18px;padding:20px;box-shadow:0 8px 30px rgba(0,0,0,.35);}
        h2{margin:0 0 8px;font-size:22px;line-height:1.25;}
        .sub{color:#b7c0cc;font-size:15px;line-height:1.45;margin:0 0 16px;}
        .step{background:#13171e;border-radius:14px;padding:14px;margin-bottom:14px;}
        .step-title{font-weight:700;font-size:15px;margin-bottom:6px;color:#f4f6f8;}
        .hint{color:#b7c0cc;font-size:14px;line-height:1.45;margin:0 0 12px;}
        .btn{display:block;width:100%;text-align:center;padding:15px 16px;background:#3b82f6;color:#fff;text-decoration:none;border-radius:12px;font-size:17px;font-weight:600;touch-action:manipulation;}
        .btn.secondary{background:#2a313d;color:#e5e7eb;}
        </style></head><body><div class="card">
        <h2>Зв’язок з Mac працює</h2>
        <p class="sub">Одноразове налаштування довіри для Safari на iPhone.</p>
        <div class="step">
        <div class="step-title">Крок 1 (один раз для iPhone Safari)</div>
        <p class="hint">Завантажте локальний сертифікат, встановіть у <b>Налаштування → Профіль завантажено</b> і ввімкніть довіру в <b>Загальні → Про пристрій → Довіра сертифікатам</b>.</p>
        <a class="btn secondary" href="/ca.cer">1. Завантажити сертифікат довіри</a>
        </div>
        <div class="step">
        <div class="step-title">Крок 2. Запуск заміру</div>
        <p class="hint">Після встановлення довіри перейдіть на захищену сторінку мікрофона.</p>
        <a class="btn" href="\(httpsURL)">2. Відкрити мікрофон (HTTPS)</a>
        </div>
        </div></body></html>
        """
    }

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
        try {
          if (!navigator.mediaDevices || !navigator.mediaDevices.getUserMedia) {
            setStatus("Браузер заблокував мікрофон. Переконайтесь, що відкрили сторінку по HTTPS.", "err");
            return;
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

          btnMeasure.disabled = false;
          btnEnable.disabled = true;
          setStatus("Мікрофон готовий (" + currentSampleRate + " Гц). Натисніть «Запустити замір».", "ok");
          const pingResp = await fetch("/api/ping");
          if (!pingResp.ok) {
            setStatus("Мікрофон готовий, але Mac не відповів (код " + pingResp.status + ").", "warn");
          }
        } catch (err) {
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
          const playResp = await fetch("/api/play", { method: "POST" });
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
          const upResp = await fetch("/api/upload", {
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
          btnMeasure.disabled = false;
        }
      });
    })();
    </script>
    </body>
    </html>
    """
}
