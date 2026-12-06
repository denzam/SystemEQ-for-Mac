import AppKit
import CryptoKit
import Darwin
import Foundation
import Security
import WebKit

private struct HostEnvironment {
    let relayOrigin: URL
    let pin: String
    let pilot: String
    let phoneHTML: String
    let resultPath: String

    static func load() throws -> HostEnvironment {
        let environment = ProcessInfo.processInfo.environment
        func value(_ key: String) throws -> String {
            guard let value = environment[key], !value.isEmpty else {
                throw HostError.missingEnvironment(key)
            }
            return value
        }
        guard let relay = URL(string: try value("QR_FIXTURE_RELAY_ORIGIN")),
              relay.scheme == "https",
              relay.host != nil else {
            throw HostError.invalidEnvironment("QR_FIXTURE_RELAY_ORIGIN")
        }
        let pin = try value("QR_FIXTURE_RELAY_PIN")
        guard pin.count == 64, pin.allSatisfy(\.isHexDigit) else {
            throw HostError.invalidEnvironment("QR_FIXTURE_RELAY_PIN")
        }
        let phonePath = try value("QR_FIXTURE_PHONE_HTML")
        let phoneHTML = try String(contentsOfFile: phonePath, encoding: .utf8)
        return HostEnvironment(
            relayOrigin: relay,
            pin: pin.lowercased(),
            pilot: try value("QR_FIXTURE_PILOT_SECRET"),
            phoneHTML: phoneHTML,
            resultPath: try value("QR_FIXTURE_HOST_RESULT")
        )
    }
}

private enum HostError: Error, CustomStringConvertible {
    case missingEnvironment(String)
    case invalidEnvironment(String)
    case invalidArguments
    case timeout
    case relay(String)
    case phoneNotReady
    case unexpected(String)

    var description: String {
        switch self {
        case let .missingEnvironment(key): "missing environment \(key)"
        case let .invalidEnvironment(key): "invalid environment \(key)"
        case .invalidArguments: "invalid arguments"
        case .timeout: "timeout"
        case let .relay(reason): "relay \(reason)"
        case .phoneNotReady: "phone not ready"
        case let .unexpected(reason): "unexpected \(reason)"
        }
    }
}

private final class FixtureRelayClient: NSObject, URLSessionDelegate, @unchecked Sendable {
    private let host: String
    private let port: Int
    private let pin: String
    private var session: URLSession!

    init(origin: URL, pin: String) {
        host = origin.host ?? ""
        port = origin.port ?? 443
        self.pin = pin.lowercased()
        super.init()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 10
        configuration.timeoutIntervalForResource = 15
        session = URLSession(
            configuration: configuration,
            delegate: self,
            delegateQueue: nil
        )
    }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        try await session.data(for: request)
    }

    func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              challenge.protectionSpace.host == host,
              challenge.protectionSpace.port == port,
              let trust = challenge.protectionSpace.serverTrust,
              let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate],
              let certificate = chain.first else {
            completionHandler(.performDefaultHandling, nil)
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

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0

    func increment() {
        lock.lock()
        value += 1
        lock.unlock()
    }

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}

private final class ScriptMessageRelay: NSObject, WKScriptMessageHandler {
    private let receive: @MainActor ([String: Any]) -> Void

    init(receive: @escaping @MainActor ([String: Any]) -> Void) {
        self.receive = receive
    }

    func userContentController(
        _ userContentController: WKUserContentController,
        didReceive message: WKScriptMessage
    ) {
        let body = message.body as? [String: Any] ?? [:]
        Task { @MainActor in
            receive(body)
        }
    }
}

private final class PhoneNavigation: NSObject, WKNavigationDelegate {
    let trustedURL: URL
    let relayHost: String
    let relayPort: Int
    let pin: String

    init(trustedURL: URL, relayHost: String, relayPort: Int, pin: String) {
        self.trustedURL = trustedURL
        self.relayHost = relayHost
        self.relayPort = relayPort
        self.pin = pin
    }

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
    ) {
        guard navigationAction.targetFrame?.isMainFrame == true,
              let url = navigationAction.request.url,
              url.scheme?.lowercased() == "https",
              url.host?.caseInsensitiveCompare(trustedURL.host ?? "") == .orderedSame,
              (url.port ?? 443) == (trustedURL.port ?? 443),
              url.path == trustedURL.path,
              url.user == nil,
              url.password == nil,
              url.query == nil || url.query == "role=phone" else {
            decisionHandler(.cancel)
            return
        }
        decisionHandler(.allow)
    }

    func webView(
        _ webView: WKWebView,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              challenge.protectionSpace.host == relayHost,
              challenge.protectionSpace.port == relayPort,
              let trust = challenge.protectionSpace.serverTrust,
              let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate],
              let certificate = chain.first else {
            completionHandler(.performDefaultHandling, nil)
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

private struct PairSnapshot: Sendable {
    let pairId: String?
    let state: String?
    let nominated: Bool
    let protocolName: String?
    let localType: String?
    let remoteType: String?
    let localPort: Int
    let remotePort: Int
    let localFoundation: String?
    let remoteFoundation: String?
    let localAddress: String?
    let remoteAddress: String?
    let localCandidateId: String?
    let remoteCandidateId: String?
    let localSdpCandidates: String?
    let remoteSdpCandidates: String?
    let dtlsState: String?
    let transportCount: Int
    let selectedTransportCount: Int
    let relayCandidates: Int
    let problem: String?

    init(dictionary: [String: Any]?) {
        let value = dictionary ?? [:]
        pairId = value["pairId"] as? String
        state = value["state"] as? String
        nominated = (value["nominated"] as? NSNumber)?.boolValue ?? false
        protocolName = value["protocol"] as? String
        localType = value["localType"] as? String
        remoteType = value["remoteType"] as? String
        localPort = (value["localPort"] as? NSNumber)?.intValue ?? -1
        remotePort = (value["remotePort"] as? NSNumber)?.intValue ?? -1
        localFoundation = value["localFoundation"] as? String
        remoteFoundation = value["remoteFoundation"] as? String
        localAddress = value["localAddress"] as? String
        remoteAddress = value["remoteAddress"] as? String
        localCandidateId = value["localCandidateId"] as? String
        remoteCandidateId = value["remoteCandidateId"] as? String
        localSdpCandidates = Self.jsonString(value["localSdpCandidates"])
        remoteSdpCandidates = Self.jsonString(value["remoteSdpCandidates"])
        dtlsState = value["dtlsState"] as? String
        transportCount = (value["transportCount"] as? NSNumber)?.intValue ?? -1
        selectedTransportCount = (value["selectedTransportCount"] as? NSNumber)?.intValue ?? -1
        relayCandidates = (value["relayCandidates"] as? NSNumber)?.intValue ?? -1
        problem = value["problem"] as? String
    }

    init(problem: String) {
        pairId = nil
        state = nil
        nominated = false
        protocolName = nil
        localType = nil
        remoteType = nil
        localPort = -1
        remotePort = -1
        localFoundation = nil
        remoteFoundation = nil
        localAddress = nil
        remoteAddress = nil
        localCandidateId = nil
        remoteCandidateId = nil
        localSdpCandidates = nil
        remoteSdpCandidates = nil
        dtlsState = nil
        transportCount = -1
        selectedTransportCount = -1
        relayCandidates = -1
        self.problem = problem
    }

    private static func jsonString(_ value: Any?) -> String? {
        guard let value,
              JSONSerialization.isValidJSONObject(value),
              let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]) else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }

    var sdpCandidateAddresses: [String] {
        var addresses: [String] = []
        for json in [localSdpCandidates, remoteSdpCandidates] {
            guard let json,
                  let data = json.data(using: .utf8),
                  let candidates = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
                continue
            }
            for candidate in candidates {
                if let address = candidate["address"] as? String, !addresses.contains(address) {
                    addresses.append(address)
                }
            }
        }
        return addresses
    }

    var isSelectedDirect: Bool {
        problem == nil &&
            pairId != nil &&
            state == "succeeded" &&
            nominated &&
            protocolName == "udp" &&
            ["host", "prflx"].contains(localType ?? "") &&
            ["host", "prflx"].contains(remoteType ?? "") &&
            dtlsState == "connected" &&
            transportCount == 1 &&
            selectedTransportCount == 1 &&
            relayCandidates == 0
    }

    var dictionary: [String: Any] {
        [
            "pairId": pairId ?? "missing",
            "state": state ?? "missing",
            "nominated": nominated,
            "protocol": protocolName ?? "missing",
            "localType": localType ?? "missing",
            "remoteType": remoteType ?? "missing",
            "localPort": localPort,
            "remotePort": remotePort,
            "localFoundation": localFoundation ?? "missing",
            "remoteFoundation": remoteFoundation ?? "missing",
            "localAddress": localAddress ?? "missing",
            "remoteAddress": remoteAddress ?? "missing",
            "localCandidateId": localCandidateId ?? "missing",
            "remoteCandidateId": remoteCandidateId ?? "missing",
            "localSdpCandidates": localSdpCandidates ?? "missing",
            "remoteSdpCandidates": remoteSdpCandidates ?? "missing",
            "dtlsState": dtlsState ?? "missing",
            "transportCount": transportCount,
            "selectedTransportCount": selectedTransportCount,
            "relayCandidates": relayCandidates,
            "selectedDirect": isSelectedDirect,
            "problem": problem ?? "none",
        ]
    }
}

private actor FixtureSessionSource: QRCalibrationSessionSourcing {
    private let relayOrigin: URL
    private let pilot: String
    private let pin: String
    private let rate: Int
    private let phonePageURL: URL
    private let client: FixtureRelayClient
    private var expiredNext = false

    init(
        relayOrigin: URL,
        pilot: String,
        pin: String,
        rate: Int,
        phonePageURL: URL,
        client: FixtureRelayClient
    ) {
        self.relayOrigin = relayOrigin
        self.pilot = pilot
        self.pin = pin
        self.rate = rate
        self.phonePageURL = phonePageURL
        self.client = client
    }

    func setExpiredNext(_ value: Bool) {
        expiredNext = value
    }

    func acquireSession() async throws -> QRCalibrationSessionMaterial {
        var request = URLRequest(url: relayOrigin
            .appendingPathComponent("v1")
            .appendingPathComponent("sessions"))
        request.httpMethod = "POST"
        request.setValue(pilot, forHTTPHeaderField: "X-Pilot-Secret")
        request.timeoutInterval = 10
        let (data, response) = try await client.data(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 201,
              let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let sessionId = object["sessionId"] as? String,
              sessionId.count == 22,
              let expiresAt = (object["expiresAt"] as? NSNumber)?.doubleValue,
              let capabilities = object["capabilities"] as? [String: Any],
              let macBearer = capabilities["mac"] as? String,
              macBearer.count == 43,
              let phoneBearer = capabilities["phone"] as? String,
              phoneBearer.count == 43 else {
            throw HostError.relay("session-create")
        }
        let relayExpiry = Date(timeIntervalSince1970: expiresAt / 1000)
        let expiry = expiredNext ? Date().addingTimeInterval(-1) : min(relayExpiry, Date().addingTimeInterval(120))
        expiredNext = false
        return QRCalibrationSessionMaterial(
            relayOrigin: relayOrigin,
            relaySessionId: sessionId,
            macBearer: macBearer,
            phoneBearer: phoneBearer,
            phonePageURL: phonePageURL,
            sampleRate: rate,
            expiresAt: expiry,
            networkScope: "fixture-loopback",
            relayCertificateSHA256: pin
        )
    }
}

private actor FixtureSessionCloser: QRCalibrationSessionClosing {
    private let relayOrigin: URL
    private let pilot: String
    private let client: FixtureRelayClient
    private var closedIds: Set<String> = []
    private var closedCount = 0
    private var duplicateCount = 0
    private var failures: [String] = []

    init(relayOrigin: URL, pilot: String, client: FixtureRelayClient) {
        self.relayOrigin = relayOrigin
        self.pilot = pilot
        self.client = client
    }

    func closeSession(_ material: QRCalibrationSessionMaterial) async {
        if !closedIds.insert(material.relaySessionId).inserted {
            duplicateCount += 1
        }
        closedCount += 1
        var request = URLRequest(url: relayOrigin
            .appendingPathComponent("v1")
            .appendingPathComponent("sessions")
            .appendingPathComponent(material.relaySessionId)
            .appendingPathComponent("reset"))
        request.httpMethod = "POST"
        request.setValue(pilot, forHTTPHeaderField: "X-Pilot-Secret")
        request.timeoutInterval = 10
        do {
            let (_, response) = try await client.data(for: request)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                failures.append("reset-status")
                return
            }
        } catch {
            failures.append("reset-error")
        }
    }

    func counts() -> (closed: Int, duplicates: Int, failures: Int) {
        (closedCount, duplicateCount, failures.count)
    }
}

@MainActor
private final class FixtureRouteVerifier: QRCalibrationRouteVerifying {
    private weak var host: Host?
    private let expectedOrigin: String
    private let expectedPin: String
    private let phonePageURL: URL
    private let denyAtSweep: Bool

    init(
        host: Host,
        expectedOrigin: String,
        expectedPin: String,
        phonePageURL: URL,
        denyAtSweep: Bool
    ) {
        self.host = host
        self.expectedOrigin = expectedOrigin
        self.expectedPin = expectedPin
        self.phonePageURL = phonePageURL
        self.denyAtSweep = denyAtSweep
    }

    nonisolated func preflight(
        _ material: QRCalibrationSessionMaterial
    ) async -> QRCalibrationRouteDecision {
        await preflightOnMain(material)
    }

    nonisolated func verify(
        _ material: QRCalibrationSessionMaterial,
        evidence: QRTransportEvidence
    ) async -> QRCalibrationRouteDecision {
        await verifyOnMain(material, evidence: evidence)
    }

    private func preflightOnMain(
        _ material: QRCalibrationSessionMaterial
    ) -> QRCalibrationRouteDecision {
        guard QRWebKitPage.canonicalOrigin(material.relayOrigin) == expectedOrigin,
              material.networkScope == "fixture-loopback",
              material.relayCertificateSHA256 == expectedPin,
              material.phonePageURL == phonePageURL else {
            return .denied("fixture-preflight")
        }
        return .allowed
    }

    private func verifyOnMain(
        _ material: QRCalibrationSessionMaterial,
        evidence: QRTransportEvidence
    ) async -> QRCalibrationRouteDecision {
        guard let host else {
            return .denied("fixture-host-missing")
        }
        var mac = await host.probeMacPair()
        var phone = await host.probePhonePair()
        let deadline = Date().addingTimeInterval(2)
        while !(mac.isSelectedDirect && phone.isSelectedDirect), Date() < deadline {
            try? await Task.sleep(nanoseconds: 50_000_000)
            mac = await host.probeMacPair()
            phone = await host.probePhonePair()
        }
        host.recordRouteProbe(evidence: evidence, mac: mac, phone: phone)
        if denyAtSweep {
            return .denied("fixture-route-denied")
        }
        guard mac.isSelectedDirect, phone.isSelectedDirect else {
            return .denied("fixture-pair-not-selected-direct")
        }
        guard evidence.pairState == "succeeded",
              evidence.nominated,
              evidence.protocolName == "udp",
              ["host", "prflx"].contains(evidence.localType),
              ["host", "prflx"].contains(evidence.remoteType),
              evidence.relayCandidates == 0,
              evidence.transportCount == 1,
              evidence.selectedTransportCount == 1,
              evidence.dtlsState == "connected" else {
            return .denied("fixture-evidence-not-direct")
        }
        let endpointProof = host.verifyLoopbackEndpoints(mac: mac, phone: phone)
        host.recordEndpointProof(endpointProof)
        guard endpointProof["verified"] as? Bool == true else {
            return .denied("fixture-endpoints-not-same-host")
        }
        guard QRWebKitPage.canonicalOrigin(material.relayOrigin) == expectedOrigin,
              material.relayCertificateSHA256 == expectedPin else {
            return .denied("fixture-material-mismatch")
        }
        return .allowed
    }
}

@MainActor
private final class Host {
    private let environment: HostEnvironment
    private let mode: String
    private let rate: Int
    private let phonePageURL: URL
    private let relayClient: FixtureRelayClient
    private let source: FixtureSessionSource
    private let closer: FixtureSessionCloser
    private let analyzerCounter = Counter()
    private lazy var verifier = FixtureRouteVerifier(
        host: self,
        expectedOrigin: QRWebKitPage.canonicalOrigin(environment.relayOrigin) ?? environment.relayOrigin.absoluteString,
        expectedPin: environment.pin,
        phonePageURL: phonePageURL,
        denyAtSweep: isDeniedRouteMode
    )
    private lazy var coordinator: QRCalibrationSessionCoordinator = {
        QRCalibrationSessionCoordinator(
            source: source,
            closer: closer,
            routeVerifier: verifier,
            bridgeFactory: { [weak self] receiver in
                let bridge = QRWebKitBridgeController(receiver: receiver)
                self?.sessionBridge = bridge
                return bridge
            },
            analyzer: { [analyzerCounter] data in
                analyzerCounter.increment()
                return try PhoneMicRoomAnalyzer.analyzeRecording(data)
            },
            playback: { [weak self] rate in
                self?.recordPlayback(rate)
            },
            acquisitionTimeout: 10,
            sweepAuthorizationTimeout: 5
        )
    }()

    private var sessionBridge: QRWebKitBridgeController?
    private var phoneView: WKWebView?
    private var phoneNavigation: PhoneNavigation?
    private var macWindow: NSWindow?
    private var phoneWindow: NSWindow?
    private var macTimelineRelay: ScriptMessageRelay?
    private var phoneTimelineRelay: ScriptMessageRelay?
    private var finished = false
    private var terminalReached = false
    private var terminalError: QRCalibrationSessionError?
    private var result: PhoneMicAnalysisResult?
    private var playbackRates: [Int] = []
    private var analyzerCalls = 0
    private var closerBaseline = 0
    private var timeline: [[String: Any]] = []
    private var routeProbes: [[String: Any]] = []
    private var endpointProofs: [[String: Any]] = []
    private var sessions: [[String: Any]] = []
    private var stateSequence: [String] = []
    private var startedPhone = false
    private var grantStarted = false
    private var injectionStarted = false
    private var cancelStarted = false
    private var macTimelineHandlerAdded = false
    private var macTimelineInstalled = false
    private var currentSessionIndex = 0
    private var staleResult: QRCalibrationBridge.ResultHandler?
    private var staleError: QRCalibrationBridge.ErrorHandler?
    private var staleTransport: (@MainActor (QRTransportEvidence) -> Void)?
    private var staleInjected = false
    private var completedResults: [PhoneMicAnalysisResult] = []
    private var lastRecordingToken: String?
    private var staleRecordingInjected = false
    private var duplicateRecordingInjected = false
    private var recordingCancelTriggered = false
    private var sessionTimelineStart = 0
    private var productionEntryEvidence: [String: Any] = [:]
    private var startedPhoneCapture = false

    init(environment: HostEnvironment, mode: String, rate: Int) {
        self.environment = environment
        self.mode = mode
        self.rate = rate
        let realPage = mode.hasPrefix("phone-page-")
        let pageURL = realPage
            ? environment.relayOrigin
                .appendingPathComponent("stage3a")
                .appendingPathComponent("peer.html")
            : URL(string: "https://phone.test/stage3a/peer.html")!
        self.phonePageURL = pageURL
        let client = FixtureRelayClient(origin: environment.relayOrigin, pin: environment.pin)
        relayClient = client
        source = FixtureSessionSource(
            relayOrigin: environment.relayOrigin,
            pilot: environment.pilot,
            pin: environment.pin,
            rate: rate,
            phonePageURL: pageURL,
            client: client
        )
        closer = FixtureSessionCloser(
            relayOrigin: environment.relayOrigin,
            pilot: environment.pilot,
            client: client
        )
    }

    private var isDeniedRouteMode: Bool {
        mode == "route-denied"
    }

    private var usesRealPhonePage: Bool {
        mode.hasPrefix("phone-page-")
    }

    private var isPositiveMode: Bool {
        ["measure", "repeat", "repeat-expired", "repeat-late-signal",
         "repeat-stale-recording", "delayed-recording-start",
         "missing-recording-start", "wrong-recording-start",
         "duplicate-recording-start", "cancel-recording-start",
         "transport-loss-recording-start", "cancel-handshake",
         "consent-denied", "route-denied", "transport-loss",
         "duplicate-phone-ready", "extra-message", "early-result",
         "phone-page-48000", "phone-page-44100", "phone-page-denied",
         "phone-page-empty", "phone-page-ended", "phone-page-cancel",
         "phone-page-rate", "phone-page-production-entry",
         "phone-page-production-e2e", "phone-page-connection-only"].contains(mode)
    }

    func run() async {
        do {
            guard isPositiveMode else {
                throw HostError.invalidArguments
            }
            installTimeout()
            coordinator.onStateChange = { [weak self] state in
                self?.handle(state)
            }
            recordTimeline("native", "run-start")
            switch mode {
            case "measure":
                try await runSessions([false])
            case "repeat":
                try await runSessions([false, false])
            case "repeat-expired":
                try await runSessions([false, true, false])
            case "repeat-late-signal":
                try await runSessions([false, false])
            case "repeat-stale-recording":
                try await runSessions([false, false, false])
            case "delayed-recording-start", "missing-recording-start",
                 "wrong-recording-start", "duplicate-recording-start",
                 "cancel-recording-start", "transport-loss-recording-start":
                try await runSessions([false])
            case "cancel-handshake":
                try await runCancelHandshake()
            case "consent-denied":
                try await runConsentDenied()
            case "route-denied", "transport-loss":
                try await runSessions([false])
            case "duplicate-phone-ready", "extra-message", "early-result":
                try await runSessions([false])
            case "phone-page-48000", "phone-page-44100":
                try await runSessions([false])
            case "phone-page-denied", "phone-page-cancel", "phone-page-rate":
                try await runNoReadyPage(delay: 1.0)
            case "phone-page-empty":
                try await runNoReadyPage(delay: 6.0)
            case "phone-page-ended":
                try await runSessions([false])
            case "phone-page-production-entry":
                try await runProductionEntryCheck()
            case "phone-page-production-e2e":
                try await runSessions([false])
            case "phone-page-connection-only":
                try await runConnectionOnly()
            default:
                throw HostError.invalidArguments
            }
            try verifyExpectations()
            await finish(status: "pass")
        } catch {
            await finish(status: "fail", error: String(describing: error))
        }
    }

    private func runSessions(_ expired: [Bool]) async throws {
        for (index, isExpired) in expired.enumerated() {
            currentSessionIndex = index
            await resetSessionState()
            await source.setExpiredNext(isExpired)
            recordTimeline("native", "session-start", detail: "\(index)")
            let startError = await coordinator.start()
            if let startError {
                recordTimeline("native", "start-error", detail: String(describing: startError))
            }
            if isExpired {
                terminalReached = true
                terminalError = startError ?? terminalError
            } else {
                try await waitForTerminal()
            }
            await coordinator.close()
            await coordinator.close()
            let summary = await sessionSummary(index: index, expired: isExpired)
            sessions.append(summary)
            guard summary["pass"] as? Bool == true else {
                throw HostError.unexpected("session-\(index)")
            }
            recordTimeline("native", "session-end", detail: "\(index)")
        }
    }

    private func runCancelHandshake() async throws {
        currentSessionIndex = 0
        await resetSessionState()
        recordTimeline("native", "session-start", detail: "0")
        let startError = await coordinator.start()
        if let startError {
            throw HostError.unexpected("start-error \(startError)")
        }
        try await waitForState { state in
            if case .waitingForPhone = state {
                return true
            }
            if case .cancelled = state {
                return true
            }
            return false
        }
        recordTimeline("native", "cancel-requested")
        await coordinator.cancel()
        await coordinator.cancel()
        let summary = await sessionSummary(index: 0, expired: false)
        sessions.append(summary)
        guard summary["pass"] as? Bool == true else {
            throw HostError.unexpected("cancel-session")
        }
    }

    private func runProductionEntryCheck() async throws {
        currentSessionIndex = 0
        await resetSessionState()
        recordTimeline("native", "session-start", detail: "0")
        let startError = await coordinator.start()
        if let startError {
            throw HostError.unexpected("start-error \(startError)")
        }
        try await waitForState { state in
            if case .phoneConnected = state { return true }
            return false
        }
        try await Task.sleep(nanoseconds: 300_000_000)
        if let view = phoneView,
           let value = try? await view.callAsyncJavaScript(
               """
               const context = new AudioContext({sampleRate: 48000});
               await context.audioWorklet.addModule("/phone/capture-input-worklet.js");
               await context.close();
               return {
                 hash: location.hash,
                 origin: location.origin,
                 path: location.pathname,
                 secure: isSecureContext,
                 worklet: true,
                 resources: performance.getEntriesByType("resource").map(entry => new URL(entry.name).pathname)
               };
               """,
               arguments: [:],
               in: nil,
               contentWorld: .page
           ) {
            productionEntryEvidence = (value as? [String: Any]) ?? [:]
        }
        var request = URLRequest(url: phonePageURL)
        request.httpMethod = "GET"
        if let (_, response) = try? await relayClient.data(for: request),
           let http = response as? HTTPURLResponse {
            productionEntryEvidence["headers"] = [
                "csp": http.value(forHTTPHeaderField: "Content-Security-Policy") ?? "",
                "referrer": http.value(forHTTPHeaderField: "Referrer-Policy") ?? "",
                "cache": http.value(forHTTPHeaderField: "Cache-Control") ?? "",
            ]
        }
        var fixtureRequest = URLRequest(
            url: environment.relayOrigin.appendingPathComponent("phone/fixture/fixture-entry.mjs")
        )
        fixtureRequest.httpMethod = "GET"
        if let (_, response) = try? await relayClient.data(for: fixtureRequest),
           let http = response as? HTTPURLResponse {
            productionEntryEvidence["fixtureStatus"] = http.statusCode
        }
        recordTimeline("native", "production-entry-checked")
        await coordinator.cancel()
        await coordinator.cancel()
        let summary = await sessionSummary(index: 0, expired: false)
        sessions.append(summary)
        guard summary["pass"] as? Bool == true else {
            throw HostError.unexpected("production-entry")
        }
    }

    private func runConnectionOnly() async throws {
        currentSessionIndex = 0
        await resetSessionState()
        recordTimeline("native", "session-start", detail: "0")
        let startError = await coordinator.start()
        if let startError {
            throw HostError.unexpected("start-error \(startError)")
        }
        try await waitForState { state in
            if case .phoneConnected = state { return true }
            return false
        }
        try await Task.sleep(nanoseconds: 300_000_000)
        let mac = await probeMacPair()
        let phone = await probePhonePair()
        var mdns: [String: [String]] = [:]
        for snapshot in [mac, phone] {
            for candidate in snapshot.sdpCandidateAddresses where candidate.hasSuffix(".local") {
                mdns[candidate] = Self.numericAddresses(candidate)
            }
        }
        routeProbes.append([
            "mac": mac.dictionary,
            "phone": phone.dictionary,
            "mdnsResolutions": mdns,
            "macInterfaces": Self.interfaceAddresses(),
            "connectionOnly": true,
        ])
        recordTimeline("native", "connection-only-route-read")
        await coordinator.cancel()
        await coordinator.cancel()
        let summary = await sessionSummary(index: 0, expired: false)
        sessions.append(summary)
        guard summary["pass"] as? Bool == true else {
            throw HostError.unexpected("connection-only")
        }
    }

    private func runNoReadyPage(delay: TimeInterval) async throws {
        currentSessionIndex = 0
        await resetSessionState()
        recordTimeline("native", "session-start", detail: "0")
        let startError = await coordinator.start()
        if let startError {
            throw HostError.unexpected("start-error \(startError)")
        }
        try await waitForState { state in
            if case .phoneConnected = state { return true }
            if case .waitingForPhone = state { return true }
            if case .cancelled = state { return true }
            return false
        }
        try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
        recordTimeline("native", "cancel-after-capture-failure")
        await coordinator.cancel()
        await coordinator.cancel()
        let summary = await sessionSummary(index: 0, expired: false)
        sessions.append(summary)
        guard summary["pass"] as? Bool == true else {
            throw HostError.unexpected("phone-page-no-ready")
        }
    }

    private func runConsentDenied() async throws {
        currentSessionIndex = 0
        await resetSessionState()
        recordTimeline("native", "session-start", detail: "0")
        let startError = await coordinator.start()
        if let startError {
            throw HostError.unexpected("start-error \(startError)")
        }
        try await waitForState { state in
            state == .awaitingSweepPermission || state == .cancelled
        }
        recordTimeline("native", "consent-denied")
        await coordinator.cancel()
        await coordinator.cancel()
        let summary = await sessionSummary(index: 0, expired: false)
        sessions.append(summary)
        guard summary["pass"] as? Bool == true else {
            throw HostError.unexpected("consent-denied-session")
        }
    }

    private func resetSessionState() async {
        let currentCloser = await closer.counts()
        terminalReached = false
        terminalError = nil
        result = nil
        playbackRates = []
        analyzerCalls = analyzerCounter.count
        closerBaseline = currentCloser.closed
        routeProbes = []
        endpointProofs = []
        stateSequence = []
        productionEntryEvidence = [:]
        startedPhoneCapture = false
        sessionTimelineStart = timeline.count
        startedPhone = false
        grantStarted = false
        injectionStarted = false
        cancelStarted = false
        staleInjected = false
        staleRecordingInjected = false
        duplicateRecordingInjected = false
        recordingCancelTriggered = false
        macTimelineHandlerAdded = false
        macTimelineInstalled = false
        sessionBridge = nil
        phoneView?.stopLoading()
        phoneView?.configuration.userContentController.removeAllUserScripts()
        phoneView?.navigationDelegate = nil
        phoneWindow?.orderOut(nil)
        phoneWindow = nil
        phoneView = nil
        phoneNavigation = nil
        phoneTimelineRelay = nil
    }

    private func handle(_ state: QRCalibrationSessionState) {
        stateSequence.append(state.redactedDescription)
        recordTimeline("native", "state-\(state.redactedDescription)")
        switch state {
        case let .waitingForPhone(url):
            installMacTimeline()
            if mode == "cancel-handshake" {
                if !cancelStarted {
                    cancelStarted = true
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        recordTimeline("native", "cancel-requested")
                        await coordinator.cancel()
                    }
                }
            } else if !startedPhone {
                startedPhone = true
                startPhone(url)
            }
        case .phoneConnected:
            installMacTimeline()
            if mode == "phone-page-production-e2e", !startedPhoneCapture {
                startedPhoneCapture = true
                Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: 300_000_000)
                    self?.phoneView?.evaluateJavaScript("document.getElementById('start')?.click()") { _, _ in }
                    self?.recordTimeline("native", "production-capture-clicked")
                }
            }
        case .awaitingSweepPermission:
            installMacTimeline()
            recordTimeline("native", "awaiting-sweep-permission")
            if mode == "repeat-late-signal" {
                handleRepeatLateSignal()
            }
            if mode == "duplicate-phone-ready" || mode == "extra-message" || mode == "early-result" {
                injectFailureMessageIfNeeded()
            } else if mode != "cancel-handshake", mode != "consent-denied" {
                requestGrantIfNeeded()
            }
        case let .completed(value):
            result = value
            completedResults.append(value)
            terminalReached = true
            recordTimeline("native", "completed")
        case let .failed(error):
            terminalError = error
            terminalReached = true
            recordTimeline("native", "failed", detail: String(describing: error))
        case .cancelled:
            terminalReached = true
            recordTimeline("native", "cancelled")
        case .awaitingSweepStart:
            if mode == "repeat-stale-recording", currentSessionIndex == 1 {
                Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: 100_000_000)
                    self?.injectStaleRecordingIfNeeded()
                }
            }
        case .idle, .preparing, .sweeping:
            break
        }
    }

    private func handleRepeatLateSignal() {
        if currentSessionIndex == 0 {
            staleResult = sessionBridge?.onResult
            staleError = sessionBridge?.onError
            staleTransport = sessionBridge?.onTransportEvidence
            recordTimeline("native", "stale-callbacks-captured")
            return
        }
        guard !staleInjected else { return }
        staleInjected = true
        recordTimeline("native", "stale-signals-injected")
        staleTransport?(QRTransportEvidence(
            measurementId: String(repeating: "A", count: 22),
            generation: 1,
            pairId: "stale-pair",
            pairState: "succeeded",
            nominated: true,
            protocolName: "udp",
            localType: "host",
            remoteType: "host",
            relayCandidates: 0,
            transportCount: 1,
            selectedTransportCount: 1,
            dtlsState: "connected"
        ))
        staleError?(.transportLost)
        if let first = completedResults.first {
            staleResult?(first)
        }
    }

    private func injectDuplicateRecordingIfNeeded() {
        guard !duplicateRecordingInjected else { return }
        duplicateRecordingInjected = true
        guard let token = lastRecordingToken, let view = sessionBridge?.webView else {
            return
        }
        recordTimeline("native", "duplicate-recording-start-injected")
        let script = """
        (function(){
          const bootstrap = window.__systemeqQRBootstrap;
          if (!bootstrap || !window.webkit?.messageHandlers?.systemeqQR) return false;
          window.webkit.messageHandlers.systemeqQR.postMessage({
            type: "recording-started",
            measurementId: bootstrap.measurementId,
            token: "\(token)",
            exp: Date.now() + 1000,
            generation: bootstrap.generation
          });
          return true;
        })()
        """
        view.evaluateJavaScript(script) { [weak self] _, error in
            if let error {
                Task { @MainActor [weak self] in
                    self?.recordTimeline("native", "duplicate-inject-error", detail: String(describing: error))
                }
            }
        }
    }

    private func injectStaleRecordingIfNeeded() {
        guard !staleRecordingInjected else { return }
        staleRecordingInjected = true
        guard let token = lastRecordingToken, let view = sessionBridge?.webView else {
            terminalError = .invalidState
            terminalReached = true
            return
        }
        recordTimeline("native", "stale-recording-start-injected")
        let script = """
        (function(){
          const bootstrap = window.__systemeqQRBootstrap;
          if (!bootstrap || !window.webkit?.messageHandlers?.systemeqQR) return false;
          window.webkit.messageHandlers.systemeqQR.postMessage({
            type: "recording-started",
            measurementId: bootstrap.measurementId,
            token: "\(token)",
            exp: Date.now() + 1000,
            generation: bootstrap.generation
          });
          return true;
        })()
        """
        view.evaluateJavaScript(script) { [weak self] value, error in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if error != nil || (value as? Bool) != true {
                    terminalError = .invalidState
                    terminalReached = true
                }
            }
        }
    }

    private func requestGrantIfNeeded() {
        guard !grantStarted else { return }
        grantStarted = true
        recordTimeline("native", "grant-request")
        Task { @MainActor [weak self] in
            guard let self else { return }
            let error = await coordinator.grantSweepPermission()
            if let error {
                recordTimeline("native", "grant-error", detail: String(describing: error))
            }
        }
    }

    private func injectFailureMessageIfNeeded() {
        guard !injectionStarted else { return }
        injectionStarted = true
        installMacTimeline()
        guard let view = sessionBridge?.webView else {
            terminalError = .invalidState
            terminalReached = true
            return
        }
        view.evaluateJavaScript("window.__systemeqQRBootstrap ? window.__systemeqQRBootstrap.measurementId : null") { [weak self] value, _ in
            Task { @MainActor [weak self] in
                guard let self, let measurementId = value as? String, measurementId.count == 22 else {
                    self?.terminalError = .invalidState
                    self?.terminalReached = true
                    return
                }
                let message: [String: Any] = switch mode {
                case "duplicate-phone-ready":
                    ["type": "phone-ready", "measurementId": measurementId, "sampleRate": rate]
                case "early-result":
                    [
                        "type": "result",
                        "measurementId": measurementId,
                        "sampleRate": rate,
                        "sha256": String(repeating: "0", count: 64),
                        "wavBase64": Data(repeating: 0, count: 44).base64EncodedString(),
                    ]
                default:
                    ["type": "unexpected"]
                }
                guard let data = try? JSONSerialization.data(withJSONObject: message, options: [.sortedKeys]),
                      let json = String(data: data, encoding: .utf8) else {
                    self.terminalError = .invalidState
                    self.terminalReached = true
                    return
                }
                self.recordTimeline("native", "inject-\(self.mode)")
                view.evaluateJavaScript("window.webkit.messageHandlers.systemeqQR.postMessage(\(json)); true;") { _, error in
                    if let error {
                        Task { @MainActor [weak self] in
                            self?.recordTimeline("native", "inject-error", detail: String(describing: error))
                        }
                    }
                }
            }
        }
    }

    fileprivate func probeMacPair() async -> PairSnapshot {
        guard let view = sessionBridge?.webView else {
            return PairSnapshot(problem: "mac-view-missing")
        }
        return await selectedPair(from: view, probe: "window.__systemeqQRPage.inspectSelectedPair")
    }

    fileprivate func probePhonePair() async -> PairSnapshot {
        guard let view = phoneView else {
            return PairSnapshot(problem: "phone-view-missing")
        }
        let probe: String
        if ["phone-page-production-entry", "phone-page-production-e2e", "phone-page-connection-only"].contains(mode) {
            probe = "window.__qrPhonePage.inspectSelectedPair"
        } else if usesRealPhonePage {
            probe = "window.__qrPhoneFixture.inspectSelectedPair"
        } else {
            probe = "window.__qrFixture.inspectSelectedPair"
        }
        return await selectedPair(from: view, probe: probe)
    }

    private func selectedPair(from view: WKWebView, probe: String) async -> PairSnapshot {
        let script = """
        if (!\(probe) || typeof \(probe) !== "function") {
          return {problem: "probe-missing"};
        }
        const result = await \(probe)();
        if (!result || typeof result !== "object") {
          return {problem: "probe-result"};
        }
        const pair = result.pair || {};
        const selection = result.selection || {};
        if (!pair.id) {
          return {
            problem: selection.source || "selected-pair-missing",
            transportCount: selection.transportCount,
            selectedTransportCount: selection.selectedTransportCount,
            relayCandidates: result.relayCandidates
          };
        }
        return {
          pairId: pair.id || null,
          state: pair.state || null,
          nominated: pair.nominated === true,
          protocol: pair.protocol || null,
          localType: pair.localType || null,
          remoteType: pair.remoteType || null,
          localPort: pair.localPort || -1,
          remotePort: pair.remotePort || -1,
          localFoundation: pair.localFoundation || null,
          remoteFoundation: pair.remoteFoundation || null,
          localAddress: pair.localAddress || null,
          remoteAddress: pair.remoteAddress || null,
          localCandidateId: pair.localCandidateId || null,
          remoteCandidateId: pair.remoteCandidateId || null,
          localSdpCandidates: pair.localSdpCandidates || null,
          remoteSdpCandidates: pair.remoteSdpCandidates || null,
          dtlsState: selection.dtlsState || null,
          transportCount: selection.transportCount,
          selectedTransportCount: selection.selectedTransportCount,
          relayCandidates: result.relayCandidates
        };
        """
        do {
            let value = try await view.callAsyncJavaScript(
                script,
                arguments: [:],
                in: nil,
                contentWorld: .page
            )
            return PairSnapshot(dictionary: value as? [String: Any])
        } catch {
            return PairSnapshot(problem: "probe-error")
        }
    }

    func recordRouteProbe(
        evidence: QRTransportEvidence,
        mac: PairSnapshot,
        phone: PairSnapshot
    ) {
        var mdns: [String: [String]] = [:]
        for snapshot in [mac, phone] {
            for candidate in snapshot.sdpCandidateAddresses where candidate.hasSuffix(".local") {
                mdns[candidate] = Self.numericAddresses(candidate)
            }
        }
        routeProbes.append([
            "mac": mac.dictionary,
            "phone": phone.dictionary,
            "mdnsResolutions": mdns,
            "macInterfaces": Self.interfaceAddresses(),
            "evidence": [
                "pairId": evidence.pairId,
                "pairState": evidence.pairState,
                "nominated": evidence.nominated,
                "protocol": evidence.protocolName,
                "localType": evidence.localType,
                "remoteType": evidence.remoteType,
                "relayCandidates": evidence.relayCandidates,
                "transportCount": evidence.transportCount,
                "selectedTransportCount": evidence.selectedTransportCount,
                "dtlsState": evidence.dtlsState,
            ],
        ])
        recordTimeline("native", "route-probe")
    }

    fileprivate func verifyLoopbackEndpoints(mac: PairSnapshot, phone: PairSnapshot) -> [String: Any] {
        let portsMatch = mac.localPort > 0 &&
            phone.localPort > 0 &&
            mac.localPort == phone.remotePort &&
            phone.localPort == mac.remotePort
        let lines = udpSockets()
            .split(separator: "\n")
            .map(String.init)
        let macLines = lines.filter { $0.contains(":\(mac.localPort)") }
        let phoneLines = lines.filter { $0.contains(":\(phone.localPort)") }
        let pids = (macLines + phoneLines).compactMap { line -> String? in
            let fields = line.split(separator: " ", omittingEmptySubsequences: true)
            guard fields.count > 1 else { return nil }
            return String(fields[1])
        }
        let sameHost = !macLines.isEmpty && !phoneLines.isEmpty && Set(pids).count == 1
        let macLoopback = lines.contains {
            $0.contains("127.0.0.1:\(mac.localPort)") || $0.contains("[::1]:\(mac.localPort)")
        }
        let phoneLoopback = lines.contains {
            $0.contains("127.0.0.1:\(phone.localPort)") || $0.contains("[::1]:\(phone.localPort)")
        }
        return [
            "portsMatch": portsMatch,
            "sameHost": sameHost,
            "macLoopbackAddress": macLoopback,
            "phoneLoopbackAddress": phoneLoopback,
            "verified": portsMatch && sameHost,
            "loopbackAddressProof": macLoopback && phoneLoopback,
            "macLocalPort": mac.localPort,
            "macRemotePort": mac.remotePort,
            "phoneLocalPort": phone.localPort,
            "phoneRemotePort": phone.remotePort,
            "socketLines": macLines + phoneLines,
        ]
    }

    func recordEndpointProof(_ proof: [String: Any]) {
        endpointProofs.append(proof)
        recordTimeline("native", "endpoint-proof")
    }

    private static func numericAddresses(_ name: String) -> [String] {
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_DGRAM
        var result: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(name, nil, &hints, &result) == 0 else {
            return []
        }
        defer { freeaddrinfo(result) }
        var addresses: [String] = []
        var pointer = result
        while let current = pointer {
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(current.pointee.ai_addr, current.pointee.ai_addrlen, &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                let value = String(cString: host)
                if !addresses.contains(value) {
                    addresses.append(value)
                }
            }
            pointer = current.pointee.ai_next
        }
        return addresses
    }

    private static func interfaceAddresses() -> [[String: String]] {
        var first: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&first) == 0 else {
            return []
        }
        defer { freeifaddrs(first) }
        var result: [[String: String]] = []
        var pointer = first
        while let current = pointer {
            defer { pointer = current.pointee.ifa_next }
            guard let address = current.pointee.ifa_addr,
                  address.pointee.sa_family == UInt8(AF_INET) else {
                continue
            }
            let name = String(cString: current.pointee.ifa_name)
            let value = Self.numericHost(address)
            let mask = current.pointee.ifa_netmask.map(Self.numericHost) ?? ""
            result.append(["name": name, "address": value, "netmask": mask])
        }
        return result.sorted { ($0["name"] ?? "") < ($1["name"] ?? "") }
    }

    private static func numericHost(_ address: UnsafeMutablePointer<sockaddr>) -> String {
        var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        guard getnameinfo(address, socklen_t(address.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else {
            return ""
        }
        return String(cString: host)
    }

    private func udpSockets() -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
        process.arguments = ["-nP", "-iUDP"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            return ""
        }
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            return ""
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        return String(data: data, encoding: .utf8) ?? ""
    }

    private func recordPlayback(_ rate: Int) {
        playbackRates.append(rate)
        recordTimeline("native", "playback-callback", detail: "\(rate)")
        guard mode == "phone-page-production-e2e", let phoneView else { return }
        phoneView.evaluateJavaScript("window.__qrFixturePlaySweep(); true;") { [weak self] _, error in
            let event = error == nil ? "fixture-sweep-started" : "fixture-sweep-start-failed"
            self?.recordTimeline("native", event)
        }
    }

    private func startPhone(_ link: URL) {
        if usesRealPhonePage {
            startRealPhone(link)
            return
        }
        resetPhone()
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let content = WKUserContentController()
        let relay = ScriptMessageRelay { [weak self] body in
            self?.handlePhoneEvent(body)
        }
        content.add(relay, name: "qrPhoneFixture")
        phoneTimelineRelay = relay
        let recordingDelayMs: Int = switch mode {
        case "delayed-recording-start": 500
        case "cancel-recording-start": 1000
        case "repeat-stale-recording": 500
        default: 0
        }
        let payload: [String: Any] = [
            "link": link.absoluteString,
            "relayOrigin": environment.relayOrigin.absoluteString,
            "abortOnSweep": mode == "transport-loss",
            "abortBeforeRecordingStart": mode == "transport-loss-recording-start",
            "omitRecordingStart": mode == "missing-recording-start",
            "recordingTokenOverride": mode == "wrong-recording-start"
                ? String(repeating: "A", count: 22)
                : "",
            "recordingDelayMs": recordingDelayMs,
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]),
              let json = String(data: data, encoding: .utf8) else {
            terminalError = .invalidState
            terminalReached = true
            return
        }
        content.addUserScript(WKUserScript(
            source: "(function(){const value=\(json);Object.defineProperty(window,'__QR_FIXTURE__',{value:Object.freeze(value),writable:false,configurable:false});})();",
            injectionTime: .atDocumentStart,
            forMainFrameOnly: true
        ))
        configuration.userContentController = content
        let view = WKWebView(frame: .zero, configuration: configuration)
        let navigation = PhoneNavigation(
            trustedURL: phonePageURL,
            relayHost: environment.relayOrigin.host ?? "",
            relayPort: environment.relayOrigin.port ?? 443,
            pin: environment.pin
        )
        view.navigationDelegate = navigation
        phoneView = view
        phoneNavigation = navigation
        phoneWindow = makeWindow(for: view)
        recordTimeline("native", "phone-view-start")
        view.loadHTMLString(environment.phoneHTML, baseURL: phonePageURL)
        if mode == "transport-loss" {
            waitForSweepAndAbort(attempts: 0)
        }
    }


    private static let productionMediaScript = """
    (function () {
      try {
        Object.defineProperty(navigator, "userActivation", {
          value: {isActive: true, hasBeenActive: true},
          configurable: true
        });
      } catch (error) {}
      let playSweep = null;
      Object.defineProperty(window, "__qrFixturePlaySweep", {
        value() {
          if (!playSweep) throw new Error("fixture-sweep-not-prepared");
          const startSweep = playSweep;
          playSweep = null;
          startSweep();
        }
      });
      function mediaStream(constraints) {
        const rate = constraints && constraints.audio && constraints.audio.sampleRate === 44100 ? 44100 : 48000;
        const context = new AudioContext({sampleRate: rate});
        return context.resume().then(function () {
          const total = Math.floor(3.89 * rate);
          const buffer = context.createBuffer(1, total, rate);
          const data = buffer.getChannelData(0);
          const lead = Math.floor(0.15 * rate);
          const preamble = Math.floor(0.06 * rate);
          const quiet = Math.floor(0.43 * rate);
          const sweep = Math.floor(3.0 * rate);
          for (let i = 0; i < preamble; i++) {
            data[lead + i] = 0.55 * Math.sin(2 * Math.PI * 1000 * (i / rate));
          }
          const start = lead + preamble + quiet;
          const k = Math.log(8000 / 40);
          for (let i = 0; i < sweep; i++) {
            const t = i / rate;
            const phase = 2 * Math.PI * 40 * 3.0 / k * (Math.exp(k * t / 3.0) - 1);
            data[start + i] = 0.55 * Math.sin(phase);
          }
          const source = context.createBufferSource();
          const destination = context.createMediaStreamDestination();
          const idleSignal = context.createConstantSource();
          idleSignal.offset.value = 0.00005;
          idleSignal.connect(destination);
          idleSignal.start();
          source.buffer = buffer;
          source.connect(destination);
          playSweep = () => source.start();
          return destination.stream;
        });
      }
      try {
        Object.defineProperty(navigator, "mediaDevices", {
          value: {getUserMedia: mediaStream},
          configurable: true
        });
      } catch (error) {
        try {
          navigator.mediaDevices.getUserMedia = mediaStream;
        } catch (ignored) {}
      }
    })();
    """

    private func startRealPhone(_ link: URL) {
        resetPhone()
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let content = WKUserContentController()
        let relay = ScriptMessageRelay { [weak self] body in
            self?.handlePhoneEvent(body)
        }
        content.add(relay, name: "qrPhoneFixture")
        phoneTimelineRelay = relay
        if mode == "phone-page-production-e2e" {
            content.addUserScript(WKUserScript(
                source: Self.productionMediaScript,
                injectionTime: .atDocumentStart,
                forMainFrameOnly: true
            ))
        }
        configuration.userContentController = content
        let view = WKWebView(frame: .zero, configuration: configuration)
        let navigation = PhoneNavigation(
            trustedURL: phonePageURL,
            relayHost: environment.relayOrigin.host ?? "",
            relayPort: environment.relayOrigin.port ?? 443,
            pin: environment.pin
        )
        view.navigationDelegate = navigation
        phoneView = view
        phoneNavigation = navigation
        phoneWindow = makeWindow(for: view)
        recordTimeline("native", "phone-view-start")
        view.load(URLRequest(url: link))
    }

    private func resetPhone() {
        phoneView?.stopLoading()
        phoneView?.configuration.userContentController.removeAllUserScripts()
        phoneView?.navigationDelegate = nil
        phoneWindow?.orderOut(nil)
        phoneWindow = nil
        phoneView = nil
        phoneNavigation = nil
        phoneTimelineRelay = nil
    }

    private func waitForSweepAndAbort(attempts: Int) {
        guard !finished else { return }
        guard attempts < 600 else {
            Task { @MainActor [weak self] in
                await self?.fail(HostError.phoneNotReady)
            }
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            guard let self, let view = self.phoneView else { return }
            view.evaluateJavaScript(
                "window.__qrFixture ? window.__qrFixture.events.map(e => e.name) : []"
            ) { value, _ in
                Task { @MainActor in
                    if let names = value as? [String], names.contains("sweep-received") {
                        self.recordTimeline("native", "phone-abort")
                        self.phoneView?.evaluateJavaScript("window.__qrFixture.abort()") { _, _ in }
                    } else {
                        self.waitForSweepAndAbort(attempts: attempts + 1)
                    }
                }
            }
        }
    }

    private func installMacTimeline() {
        guard !macTimelineInstalled, let view = sessionBridge?.webView else {
            return
        }
        if !macTimelineHandlerAdded {
            let relay = ScriptMessageRelay { [weak self] body in
                self?.handleMacEvent(body)
            }
            view.configuration.userContentController.add(relay, name: "qrFixtureTimeline")
            macTimelineRelay = relay
            macTimelineHandlerAdded = true
        }
        let script = """
        (function(){
          if (window.__qrFixtureTimelineInstalled) return "already";
          const post = function(name, wallAt) {
            try {
              window.webkit.messageHandlers.qrFixtureTimeline.postMessage({
                name: String(name),
                wallAt: wallAt || Date.now()
              });
            } catch (error) {}
          };
          if (typeof window.pushEvent === "function" && !window.pushEvent.__qrWrapped) {
            const original = window.pushEvent;
            const wrapped = function(name) {
              post(name);
              return original.apply(this, arguments);
            };
            wrapped.__qrWrapped = true;
            window.pushEvent = wrapped;
          }
          const bridge = window.__systemeqQRBridge;
          if (bridge && typeof bridge.sweepAuthorized === "function" && !bridge.sweepAuthorized.__qrWrapped) {
            const original = bridge.sweepAuthorized;
            const wrapped = function() {
              post("native-sweepAuthorized");
              return original.apply(this, arguments);
            };
            wrapped.__qrWrapped = true;
            bridge.sweepAuthorized = wrapped;
          }
          window.__qrFixtureTimelineInstalled = true;
          post("timeline-installed", Date.now());
          return "installed";
        })()
        """
        view.evaluateJavaScript(script) { [weak self] value, error in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if (value as? String) == "installed" || (value as? String) == "already" {
                    macTimelineInstalled = true
                } else if error != nil {
                    retryMacTimeline()
                } else {
                    retryMacTimeline()
                }
            }
        }
    }

    private func retryMacTimeline() {
        guard !macTimelineInstalled, !terminalReached else { return }
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 50_000_000)
            self?.installMacTimeline()
        }
    }

    private func handlePhoneEvent(_ body: [String: Any]) {
        let name = body["name"] as? String ?? "unknown"
        let wallAt = (body["wallAt"] as? NSNumber)?.doubleValue ?? Date().timeIntervalSince1970 * 1000
        if name == "recording-token" {
            lastRecordingToken = body["token"] as? String
            return
        }
        var detail: String?
        if let code = body["code"] as? String {
            detail = code
            if let errors = body["errors"] as? [String], !errors.isEmpty {
                detail = code + ":" + errors.joined(separator: ",")
            }
        }
        recordTimeline("phone", name, at: wallAt, detail: detail)
        if name == "recording-started-sent", mode == "duplicate-recording-start" {
            injectDuplicateRecordingIfNeeded()
        }
        if name == "recording-active",
           mode == "cancel-recording-start",
           !recordingCancelTriggered {
            recordingCancelTriggered = true
            Task { @MainActor [weak self] in
                guard let self else { return }
                recordTimeline("native", "cancel-during-recording-start")
                await coordinator.cancel()
            }
        }
    }

    private func handleMacEvent(_ body: [String: Any]) {
        let name = body["name"] as? String ?? "unknown"
        let wallAt = (body["wallAt"] as? NSNumber)?.doubleValue ?? Date().timeIntervalSince1970 * 1000
        if name == "recording-started-token" {
            lastRecordingToken = body["token"] as? String
            return
        }
        recordTimeline("mac", name, at: wallAt)
        if name == "recording-started-reported", mode == "duplicate-recording-start" {
            injectDuplicateRecordingIfNeeded()
        }
    }

    private func recordTimeline(_ source: String, _ name: String, at wallAt: Double? = nil, detail: String? = nil) {
        var event: [String: Any] = [
            "source": source,
            "name": name,
            "at": wallAt ?? Date().timeIntervalSince1970 * 1000,
        ]
        if let detail {
            event["detail"] = detail
        }
        timeline.append(event)
    }

    private func waitForTerminal(timeout: TimeInterval = 90) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !terminalReached {
            if Date() >= deadline {
                throw HostError.timeout
            }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
    }

    private func waitForState(
        timeout: TimeInterval = 20,
        _ predicate: (QRCalibrationSessionState) -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if predicate(coordinator.state) {
                return
            }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        throw HostError.timeout
    }

    private func sessionTimeline() -> [[String: Any]] {
        guard sessionTimelineStart < timeline.count else {
            return []
        }
        return Array(timeline[sessionTimelineStart...])
    }

    private func eventIndex(_ name: String, in events: [[String: Any]]) -> Int? {
        events.firstIndex { $0["name"] as? String == name }
    }

    private func phoneSnapshot() async -> [String: Any]? {
        guard usesRealPhonePage, let view = phoneView else {
            return nil
        }
        let script = if ["phone-page-production-e2e", "phone-page-connection-only"].contains(mode) {
            "return await (window.__qrPhonePage && window.__qrPhonePage.snapshot ? window.__qrPhonePage.snapshot() : null);"
        } else {
            "return await (window.__qrPhoneFixture && window.__qrPhoneFixture.snapshot ? window.__qrPhoneFixture.snapshot() : null);"
        }
        guard let value = try? await view.callAsyncJavaScript(
            script,
            arguments: [:],
            in: nil,
            contentWorld: .page
        ) else {
            return nil
        }
        return value as? [String: Any]
    }

    private func sessionSummary(index: Int, expired: Bool) async -> [String: Any] {
        let counts = await closer.counts()
        let closedDelta = counts.closed - closerBaseline
        let analyzerDelta = analyzerCounter.count - analyzerCalls
        let playbackDelta = playbackRates
        let bridgeClosed = sessionBridge?.webView == nil
        sessionBridge?.close()
        let state = coordinator.state
        let stateText = state.redactedDescription
        let phoneState = await phoneSnapshot()
        var pass = true
        var expected: [String] = []

        if expired {
            expected = ["expired"]
            pass = pass && {
                if case .failed(.sessionExpired) = state { return true }
                if case .failed(.invalidSessionMaterial) = state { return true }
                return false
            }()
            pass = pass && analyzerDelta == 0 && playbackDelta.isEmpty
            pass = pass && closedDelta == 1 && counts.duplicates == 0 && counts.failures == 0
            pass = pass && bridgeClosed
        } else if mode == "cancel-handshake" {
            expected = ["cancelled"]
            pass = pass && state == .cancelled
            pass = pass && analyzerDelta == 0 && playbackDelta.isEmpty
            pass = pass && closedDelta == 1 && counts.duplicates == 0 && counts.failures == 0
            pass = pass && bridgeClosed
        } else if mode == "consent-denied" {
            expected = ["consent-denied"]
            pass = pass && state == .cancelled
            pass = pass && analyzerDelta == 0 && playbackDelta.isEmpty
            pass = pass && closedDelta == 1 && counts.duplicates == 0 && counts.failures == 0
            pass = pass && bridgeClosed
        } else if mode == "phone-page-production-e2e" {
            expected = ["production-e2e"]
            pass = pass && state.redactedDescription == "completed"
            pass = pass && result?.sampleRate == rate && result?.bandsHz.count == 20
            pass = pass && analyzerDelta == 1 && playbackDelta == [rate]
            let events = sessionTimeline()
            if let playback = eventIndex("playback-callback", in: events),
               let sweep = eventIndex("fixture-sweep-started", in: events) {
                pass = pass && playback < sweep
            } else {
                pass = false
            }
            pass = pass && closedDelta == 1 && counts.duplicates == 0 && counts.failures == 0
            pass = pass && bridgeClosed && !routeProbes.isEmpty
        } else if mode == "phone-page-connection-only" {
            expected = ["connection-only"]
            pass = pass && state == .cancelled
            pass = pass && analyzerDelta == 0 && playbackDelta.isEmpty
            pass = pass && closedDelta == 1 && counts.duplicates == 0 && counts.failures == 0
            pass = pass && bridgeClosed && !routeProbes.isEmpty
            let phone = phoneState ?? [:]
            let captureState = phone["captureState"] as? String ?? ""
            pass = pass && !["recording", "completed"].contains(captureState)
            pass = pass && (phone["phase"] as? String) != "completed"
        } else if mode == "phone-page-production-entry" {
            expected = ["production-entry"]
            pass = pass && state == .cancelled
            pass = pass && analyzerDelta == 0 && playbackDelta.isEmpty
            pass = pass && closedDelta == 1 && counts.duplicates == 0 && counts.failures == 0
            pass = pass && bridgeClosed
            let resources = productionEntryEvidence["resources"] as? [String] ?? []
            pass = pass && (productionEntryEvidence["hash"] as? String) == ""
            pass = pass && (productionEntryEvidence["path"] as? String) == "/stage3a/peer.html"
            pass = pass && (productionEntryEvidence["origin"] as? String) == environment.relayOrigin.absoluteString
            pass = pass && (productionEntryEvidence["secure"] as? Bool) == true
            pass = pass && (productionEntryEvidence["worklet"] as? Bool) == true
            pass = pass && resources.contains("/phone/phone-page.mjs")
            pass = pass && resources.contains("/phone/phone.css")
            let headers = productionEntryEvidence["headers"] as? [String: String] ?? [:]
            pass = pass && (headers["csp"] ?? "").contains("frame-ancestors 'none'")
            pass = pass && headers["referrer"] == "no-referrer"
            pass = pass && headers["cache"] == "no-store"
            pass = pass && (productionEntryEvidence["fixtureStatus"] as? Int) == 404
        } else if mode == "phone-page-denied" || mode == "phone-page-empty" || mode == "phone-page-rate" {
            expected = ["phone-capture-refused"]
            pass = pass && state == .cancelled
            pass = pass && analyzerDelta == 0 && playbackDelta.isEmpty
            pass = pass && closedDelta == 1 && counts.duplicates == 0 && counts.failures == 0
            pass = pass && bridgeClosed
        } else if mode == "phone-page-cancel" {
            expected = ["phone-capture-cancelled"]
            pass = pass && {
                if state == .cancelled { return true }
                if case .failed(.bridge(.transportLost)) = state { return true }
                if case .failed(.bridge(.page("channel-closed"))) = state { return true }
                return false
            }()
            pass = pass && analyzerDelta == 0 && playbackDelta.isEmpty
            pass = pass && closedDelta == 1 && counts.duplicates == 0 && counts.failures == 0
            pass = pass && bridgeClosed
        } else if mode == "phone-page-ended" {
            expected = ["phone-source-ended"]
            pass = pass && {
                if case .failed = state { return true }
                return false
            }()
            pass = pass && analyzerDelta == 0 && playbackDelta.isEmpty
            pass = pass && closedDelta == 1 && counts.duplicates == 0 && counts.failures == 0
            pass = pass && bridgeClosed
        } else if mode == "missing-recording-start" {
            expected = ["recording-start-timeout"]
            pass = pass && {
                if case .failed(.sweepStartTimedOut) = state { return true }
                return false
            }()
            pass = pass && analyzerDelta == 0 && playbackDelta.isEmpty
            pass = pass && closedDelta == 1 && counts.duplicates == 0 && counts.failures == 0
            pass = pass && bridgeClosed
        } else if mode == "wrong-recording-start" {
            expected = ["invalid-recording-start"]
            pass = pass && {
                if case .failed(.invalidRecordingStart) = state { return true }
                if case .failed(.bridge(.transportLost)) = state { return true }
                return false
            }()
            pass = pass && analyzerDelta == 0 && playbackDelta.isEmpty
            pass = pass && closedDelta == 1 && counts.duplicates == 0 && counts.failures == 0
            pass = pass && bridgeClosed
        } else if mode == "duplicate-recording-start" {
            expected = ["duplicate-recording-start"]
            pass = pass && {
                if case .failed(.bridge(.duplicateMessage)) = state { return true }
                return false
            }()
            pass = pass && analyzerDelta == 0 && playbackDelta.count <= 1
            pass = pass && closedDelta == 1 && counts.duplicates == 0 && counts.failures == 0
            pass = pass && bridgeClosed
        } else if mode == "cancel-recording-start" {
            expected = ["cancelled-during-recording-start"]
            pass = pass && state == .cancelled
            pass = pass && analyzerDelta == 0 && playbackDelta.isEmpty
            pass = pass && closedDelta == 1 && counts.duplicates == 0 && counts.failures == 0
            pass = pass && bridgeClosed
        } else if mode == "transport-loss-recording-start" {
            expected = ["transport-loss-during-recording-start"]
            pass = pass && {
                if case .failed(.bridge(.transportLost)) = state { return true }
                return false
            }()
            pass = pass && analyzerDelta == 0 && playbackDelta.isEmpty
            pass = pass && closedDelta == 1 && counts.duplicates == 0 && counts.failures == 0
            pass = pass && bridgeClosed
        } else if mode == "repeat-stale-recording", index == 1 {
            expected = ["stale-recording-start-rejected"]
            pass = pass && {
                if case .failed(.invalidRecordingStart) = state { return true }
                return false
            }()
            pass = pass && analyzerDelta == 0 && playbackDelta.isEmpty
            pass = pass && closedDelta == 1 && counts.duplicates == 0 && counts.failures == 0
            pass = pass && bridgeClosed
        } else if mode == "route-denied" {
            expected = ["route-denied"]
            pass = pass && {
                if case .failed(.routeUnavailable) = state { return true }
                return false
            }()
            pass = pass && analyzerDelta == 0 && playbackDelta.isEmpty
            pass = pass && closedDelta == 1 && counts.duplicates == 0 && counts.failures == 0
            pass = pass && bridgeClosed
            pass = pass && routeProbes.contains { probe in
                ((probe["mac"] as? [String: Any])?["problem"] as? String) == "none" &&
                    ((probe["phone"] as? [String: Any])?["problem"] as? String) == "none"
            }
            pass = pass && routeProbes.allSatisfy { probe in
                (probe["mac"] as? [String: Any])?["selectedDirect"] as? Bool == true &&
                    (probe["phone"] as? [String: Any])?["selectedDirect"] as? Bool == true
            }
        } else if mode == "transport-loss" {
            expected = ["transport-loss"]
            pass = pass && {
                if case .failed(.bridge(.transportLost)) = state { return true }
                return false
            }()
            pass = pass && analyzerDelta == 0 && result == nil
            pass = pass && closedDelta == 1 && counts.duplicates == 0 && counts.failures == 0
            pass = pass && bridgeClosed
            pass = pass && playbackDelta.isEmpty
        } else if mode == "duplicate-phone-ready" || mode == "early-result" {
            expected = ["duplicate"]
            pass = pass && {
                if case .failed(.bridge(.duplicateMessage)) = state { return true }
                return false
            }()
            pass = pass && analyzerDelta == 0 && playbackDelta.isEmpty
            pass = pass && closedDelta == 1 && counts.duplicates == 0 && counts.failures == 0
            pass = pass && bridgeClosed
        } else if mode == "extra-message" {
            expected = ["invalid-message"]
            pass = pass && {
                if case .failed(.bridge(.invalidMessage)) = state { return true }
                return false
            }()
            pass = pass && analyzerDelta == 0 && playbackDelta.isEmpty
            pass = pass && closedDelta == 1 && counts.duplicates == 0 && counts.failures == 0
            pass = pass && bridgeClosed
        } else {
            expected = ["completed"]
            pass = pass && state.redactedDescription == "completed"
            pass = pass && result?.sampleRate == rate && result?.bandsHz.count == 20
            pass = pass && analyzerDelta == 1
            pass = pass && playbackDelta == [rate]
            pass = pass && closedDelta == 1 && counts.duplicates == 0 && counts.failures == 0
            pass = pass && bridgeClosed
            pass = pass && !routeProbes.isEmpty
            pass = pass && routeProbes.allSatisfy { probe in
                let mac = probe["mac"] as? [String: Any]
                let phone = probe["phone"] as? [String: Any]
                return (mac?["problem"] as? String) == "none" &&
                    (phone?["problem"] as? String) == "none" &&
                    (mac?["selectedDirect"] as? Bool) == true &&
                    (phone?["selectedDirect"] as? Bool) == true
            }
            pass = pass && endpointProofs.contains { $0["verified"] as? Bool == true }
            let events = sessionTimeline()
            let active = eventIndex("recording-active", in: events)
            let started = eventIndex("recording-started-sent", in: events)
            let playback = eventIndex("playback-callback", in: events)
            pass = pass && active != nil && started != nil && playback != nil
            if let active, let started, let playback {
                pass = pass && active < playback && started < playback
            }
            if usesRealPhonePage {
                let cleanup = phoneState?["captureCleanup"] as? [String: Any]
                pass = pass && (phoneState?["fragmentCleared"] as? Bool) == true
                pass = pass && (phoneState?["secureContext"] as? Bool) == true
                pass = pass && (cleanup?["trackStopped"] as? Bool) == true
                pass = pass && (cleanup?["contextClosed"] as? Bool) == true
                pass = pass && (cleanup?["portClosed"] as? Bool) == true
                pass = pass && (cleanup?["buffersCleared"] as? Bool) == true
            }
        }

        return [
            "index": index,
            "expired": expired,
            "expected": expected,
            "state": stateText,
            "error": terminalError.map { String(describing: $0) } ?? "none",
            "resultRate": result?.sampleRate ?? 0,
            "resultBands": result?.bandsHz.count ?? 0,
            "analyzerCalls": analyzerDelta,
            "playbackRates": playbackDelta,
            "closerClosed": counts.closed,
            "closerDelta": closedDelta,
            "closerDuplicates": counts.duplicates,
            "closerFailures": counts.failures,
            "bridgeClosed": bridgeClosed,
            "routeProbes": routeProbes,
            "endpointProofs": endpointProofs,
            "phoneSnapshot": phoneState ?? ["available": false],
            "productionEntry": productionEntryEvidence,
            "stateSequence": stateSequence,
            "pass": pass,
        ]
    }

    private func verifyExpectations() throws {
        guard !sessions.isEmpty else {
            throw HostError.unexpected("no-sessions")
        }
        guard sessions.allSatisfy({ $0["pass"] as? Bool == true }) else {
            throw HostError.unexpected("session-checks")
        }
    }

    private func makeWindow(for view: WKWebView) -> NSWindow {
        view.frame = NSRect(x: 0, y: 0, width: 900, height: 700)
        let window = NSWindow(
            contentRect: view.frame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = view
        window.orderFront(nil)
        return window
    }

    private func installTimeout() {
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 180_000_000_000)
            guard let self, !finished else { return }
            await fail(HostError.timeout)
        }
    }

    private func diagnostics() async -> [String: Any] {
        var result: [String: Any] = [:]
        if let view = phoneView {
            result["phone"] = try? await view.callAsyncJavaScript(
                "return await (window.__qrPhoneFixture && window.__qrPhoneFixture.snapshot ? window.__qrPhoneFixture.snapshot() : null);",
                arguments: [:],
                in: nil,
                contentWorld: .page
            )
        }
        if let view = sessionBridge?.webView {
            result["mac"] = try? await view.callAsyncJavaScript(
                "return window.__systemeqQRPage ? {phase: window.__systemeqQRPage.phase, error: window.__systemeqQRPage.error, resultSent: window.__systemeqQRPage.resultSent, events: window.__systemeqQRPage.events} : null;",
                arguments: [:],
                in: nil,
                contentWorld: .page
            )
        }
        return result
    }

    private func fail(_ error: Error) async {
        await finish(status: "fail", error: String(describing: error))
    }

    private func finish(status: String, error: String? = nil) async {
        guard !finished else { return }
        finished = true
        let failureDiagnostics = error == nil ? nil : await diagnostics()
        coordinator.onStateChange = nil
        await coordinator.close()
        sessionBridge?.close()
        resetPhone()
        macWindow?.orderOut(nil)
        macWindow = nil
        var payload: [String: Any] = [
            "status": status,
            "mode": mode,
            "rate": rate,
            "sessions": sessions,
            "timeline": timeline.sorted { left, right in
                ((left["at"] as? Double) ?? 0) < ((right["at"] as? Double) ?? 0)
            },
            "routeProbes": routeProbes,
            "playbackRates": playbackRates,
            "analyzerCalls": analyzerCounter.count,
            "playbackJoin": [
                "requiredBeforeRealSound": true,
                "orderSafeForRealSound": true,
                "events": ["recording-active", "recording-started-sent", "playback-callback"],
                "meaning": "native playback waits for the phone to confirm its synthetic recording state",
                "limit": "real browser page must later verify an active PCM source, not only command receipt",
            ],
            "checks": [
                "noRealPlayback": true,
                "noMicrophone": true,
                "noRouting": true,
            ],
        ]
        if let error {
            payload["error"] = error
            payload["diagnostics"] = failureDiagnostics ?? [:]
        }
        if let data = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]) {
            try? data.write(to: URL(fileURLWithPath: environment.resultPath), options: .atomic)
        }
        NSApplication.shared.terminate(nil)
    }
}

private func argument(_ name: String, in arguments: [String]) -> String? {
    guard let index = arguments.firstIndex(of: name), arguments.indices.contains(index + 1) else {
        return nil
    }
    return arguments[index + 1]
}

let application = NSApplication.shared
application.setActivationPolicy(.accessory)
private var activeHost: Host?
Task { @MainActor in
    do {
        let environment = try HostEnvironment.load()
        guard let mode = argument("--mode", in: CommandLine.arguments),
              let rateText = argument("--rate", in: CommandLine.arguments),
              let rate = Int(rateText),
              [44100, 48000].contains(rate) else {
            throw HostError.invalidArguments
        }
        let host = Host(environment: environment, mode: mode, rate: rate)
        activeHost = host
        await host.run()
    } catch {
        let path = ProcessInfo.processInfo.environment["QR_FIXTURE_HOST_RESULT"] ?? ""
        if !path.isEmpty,
           let data = try? JSONSerialization.data(
               withJSONObject: ["status": "fail", "error": String(describing: error)],
               options: [.sortedKeys]
           ) {
            try? data.write(to: URL(fileURLWithPath: path), options: .atomic)
        }
        NSApplication.shared.terminate(nil)
    }
}
application.run()
