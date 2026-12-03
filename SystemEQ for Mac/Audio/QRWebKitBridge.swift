import CryptoKit
import Foundation
import Security
import WebKit

nonisolated enum QRWebKitBridgeError: Error, Equatable, Sendable {
    case invalidConfiguration
    case receiver(QRMeasurementReceiverError)
    case notStarted
    case closed
    case untrustedNavigation
    case untrustedMessage
    case invalidMessage
    case messageTooLarge
    case duplicateMessage
    case measurementMismatch
    case transportLost
    case expired
    case navigationFailed
    case webContentTerminated
    case bridgeCommandFailed
    case page(String)
}

nonisolated struct QRPageConfiguration: Equatable, Sendable {
    let relayOrigin: URL
    let relaySessionId: String
    let macBearer: String
    let phonePageURL: URL
    let phoneBearer: String
    let sampleRate: Int
    let relayCertificateSHA256: String?

    init(
        relayOrigin: URL,
        relaySessionId: String,
        macBearer: String,
        phonePageURL: URL,
        phoneBearer: String,
        sampleRate: Int = 48000,
        relayCertificateSHA256: String? = nil
    ) {
        self.relayOrigin = relayOrigin
        self.relaySessionId = relaySessionId
        self.macBearer = macBearer
        self.phonePageURL = phonePageURL
        self.phoneBearer = phoneBearer
        self.sampleRate = sampleRate
        self.relayCertificateSHA256 = relayCertificateSHA256
    }
}

nonisolated struct QRWebKitBridgeConfiguration: Sendable {
    let trustedURL: URL
    let html: String
    let pairingId: String
    let measurementId: String
    let expiresAt: Date
    let userApproved: Bool
    let transportConfirmed: Bool
    let page: QRPageConfiguration?

    init(
        trustedURL: URL,
        html: String,
        pairingId: String,
        measurementId: String,
        expiresAt: Date,
        userApproved: Bool,
        transportConfirmed: Bool,
        page: QRPageConfiguration? = nil
    ) {
        self.trustedURL = trustedURL
        self.html = html
        self.pairingId = pairingId
        self.measurementId = measurementId
        self.expiresAt = expiresAt
        self.userApproved = userApproved
        self.transportConfirmed = transportConfirmed
        self.page = page
    }
}

nonisolated struct QRPageSessionBinding: Equatable, Sendable {
    let pairingId: String
    let measurementId: String
    let generation: UInt64
    let expiresAt: Int64
}

nonisolated struct QRTransportEvidence: Equatable, Sendable {
    let measurementId: String
    let generation: UInt64
    let pairId: String
    let pairState: String
    let nominated: Bool
    let protocolName: String
    let localType: String
    let remoteType: String
    let relayCandidates: Int
    let transportCount: Int
    let selectedTransportCount: Int
    let dtlsState: String
}

nonisolated struct QRRecordingStarted: Equatable, Sendable {
    let measurementId: String
    let token: String
    let expiresAt: Int64
    let generation: UInt64
}

nonisolated enum QRWebKitBridgeMessage: Equatable, Sendable {
    case bridgeReady(binding: QRPageSessionBinding?)
    case pairingReady(qrLink: String, expiresAt: Int64, generation: UInt64)
    case transportReady(QRTransportEvidence)
    case phoneReady(measurementId: String, sampleRate: Int)
    case recordingStarted(QRRecordingStarted)
    case result(measurementId: String, sampleRate: Int, sha256: String, wav: Data)
    case pageError(code: String, generation: UInt64)
    case close
    case transportLost
}

nonisolated struct QRPageBootstrap: Encodable {
    let version: Int
    let pairingId: String
    let measurementId: String
    let generation: UInt64
    let expiresAt: Int64
    let sampleRate: Int
    let relayOrigin: String
    let relaySessionId: String
    let macBearer: String
    let phonePageURL: String
    let phoneBearer: String
    let userApproved: Bool
}

nonisolated enum QRWebKitPage {
    static let resourceName = "QRMacPage"
    static let relayOriginPlaceholder = "__SYSTEMEQ_RELAY_ORIGIN__"
    static let maxHTMLBytes = 1024 * 1024
    static let expectedResourceSHA256 = "0ff6c6f19e96def7d198347e564a29f2d58a4dc863bc1a8021e687758396f34f"

    static func loadBundledHTML(bundle: Bundle = .main) throws -> String {
        guard let url = bundle.url(
            forResource: resourceName,
            withExtension: "html",
            subdirectory: "Resources"
        ) ?? bundle.url(forResource: resourceName, withExtension: "html"),
            let data = try? Data(contentsOf: url),
            data.count <= maxHTMLBytes,
            let html = String(data: data, encoding: .utf8) else {
            throw QRWebKitBridgeError.invalidConfiguration
        }
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        guard digest == expectedResourceSHA256 else {
            throw QRWebKitBridgeError.invalidConfiguration
        }
        return html
    }

    static func canonicalOrigin(_ url: URL) -> String? {
        guard url.scheme?.lowercased() == "https",
              let host = url.host,
              !host.isEmpty,
              url.user == nil,
              url.password == nil,
              url.query == nil,
              url.fragment == nil,
              url.path.isEmpty || url.path == "/" else {
            return nil
        }
        var components = URLComponents()
        components.scheme = "https"
        components.host = host.lowercased()
        components.port = url.port == 443 ? nil : url.port
        guard let canonical = components.url?.absoluteString else {
            return nil
        }
        return canonical.hasSuffix("/") ? String(canonical.dropLast()) : canonical
    }

    static func prepareHTML(_ html: String, relayOrigin: URL) throws -> String {
        let placeholderCount = html.components(separatedBy: relayOriginPlaceholder).count - 1
        guard placeholderCount == 1,
              let origin = canonicalOrigin(relayOrigin),
              html.contains("http-equiv=\"Content-Security-Policy\""),
              html.contains("default-src 'none'"),
              html.contains("script-src 'sha256-"),
              html.contains("connect-src \(relayOriginPlaceholder)"),
              html.contains("frame-src 'none'"),
              html.contains("object-src 'none'"),
              html.contains("base-uri 'none'"),
              html.contains("form-action 'none'") else {
            throw QRWebKitBridgeError.invalidConfiguration
        }
        return html.replacingOccurrences(of: relayOriginPlaceholder, with: origin)
    }

    static func bootstrapScript(_ bootstrap: QRPageBootstrap) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(bootstrap)
        guard let json = String(data: data, encoding: .utf8) else {
            throw QRWebKitBridgeError.invalidConfiguration
        }
        return """
        (function() {
          const value = \(json);
          if (!value || typeof value !== "object") { return; }
          Object.defineProperty(window, "__systemeqQRBootstrap", {
            value: Object.freeze(value),
            writable: false,
            configurable: false,
            enumerable: false
          });
        })();
        """
    }

    static func isSessionToken(_ value: String, length: Int) -> Bool {
        value.count == length && value.allSatisfy { character in
            character.isASCII && (character.isLetter || character.isNumber || character == "-" || character == "_")
        }
    }
}

nonisolated enum QRWebKitBridgePolicy {
    static func isTrustedMainFrame(url: URL?, isMainFrame: Bool, trustedURL: URL) -> Bool {
        guard isMainFrame, let url else {
            return false
        }
        return url == trustedURL
    }

    static func isTrustedOrigin(
        protocolName: String,
        host: String,
        port: Int,
        trustedURL: URL
    ) -> Bool {
        guard let scheme = trustedURL.scheme?.lowercased(),
              scheme == protocolName.lowercased(),
              host.lowercased() == trustedURL.host?.lowercased() else {
            return false
        }
        let defaultPort = scheme == "https" ? 443 : 80
        let expectedPort = trustedURL.port ?? defaultPort
        let actualPort = port == 0 ? defaultPort : port
        return actualPort == expectedPort
    }
}

nonisolated enum QRWebKitBridgeMessageParser {
    static let maxBase64Length = ((4 * 1024 * 1024 + 2) / 3) * 4 + 8

    static func parse(_ body: Any) throws -> QRWebKitBridgeMessage {
        guard let dictionary = body as? [String: Any],
              let type = dictionary["type"] as? String else {
            throw QRWebKitBridgeError.invalidMessage
        }
        switch type {
        case "bridge-ready":
            return try bridgeReady(dictionary)
        case "pairing-ready":
            return try pairingReady(dictionary)
        case "transport-ready":
            return try transportReady(dictionary)
        case "phone-ready":
            return try phoneReady(dictionary)
        case "recording-started":
            return try recordingStarted(dictionary)
        case "result":
            return try result(dictionary)
        case "page-error":
            return try pageError(dictionary)
        case "close":
            return .close
        case "transport-lost":
            return .transportLost
        default:
            throw QRWebKitBridgeError.invalidMessage
        }
    }

    private static func bridgeReady(_ dictionary: [String: Any]) throws -> QRWebKitBridgeMessage {
        let bindingKeys = ["pairingId", "measurementId", "generation", "expiresAt"]
        let present = bindingKeys.filter { dictionary[$0] != nil }
        if present.isEmpty {
            return .bridgeReady(binding: nil)
        }
        guard present.count == bindingKeys.count,
              Set(dictionary.keys) == Set(["type"] + bindingKeys),
              let pairingId = dictionary["pairingId"] as? String,
              !pairingId.isEmpty,
              let measurementId = dictionary["measurementId"] as? String,
              !measurementId.isEmpty,
              let generation = integer(dictionary["generation"]),
              generation > 0,
              let expiresAt = integer64(dictionary["expiresAt"]),
              expiresAt > 0 else {
            throw QRWebKitBridgeError.invalidMessage
        }
        return .bridgeReady(binding: QRPageSessionBinding(
            pairingId: pairingId,
            measurementId: measurementId,
            generation: UInt64(generation),
            expiresAt: expiresAt
        ))
    }

    private static func pairingReady(_ dictionary: [String: Any]) throws -> QRWebKitBridgeMessage {
        guard Set(dictionary.keys) == Set(["type", "qrLink", "expiresAt", "generation"]),
              let qrLink = dictionary["qrLink"] as? String,
              !qrLink.isEmpty,
              qrLink.utf8.count <= 2048,
              let expiresAt = integer64(dictionary["expiresAt"]),
              expiresAt > 0,
              let generation = integer(dictionary["generation"]),
              generation > 0 else {
            throw QRWebKitBridgeError.invalidMessage
        }
        return .pairingReady(
            qrLink: qrLink,
            expiresAt: expiresAt,
            generation: UInt64(generation)
        )
    }

    private static func transportReady(_ dictionary: [String: Any]) throws -> QRWebKitBridgeMessage {
        let pairKeys = ["id", "state", "nominated", "protocol", "localType", "remoteType"]
        let selectionKeys = [
            "source",
            "dtlsState",
            "selectedCandidatePairId",
            "selectedTransportCount",
            "transportCount"
        ]
        guard Set(dictionary.keys) == Set([
            "type",
            "measurementId",
            "generation",
            "pair",
            "selection",
            "relayCandidates"
        ]),
            let measurementId = dictionary["measurementId"] as? String,
            !measurementId.isEmpty,
            let generation = integer(dictionary["generation"]),
            generation > 0,
            let pair = dictionary["pair"] as? [String: Any],
            Set(pair.keys) == Set(pairKeys),
            let selection = dictionary["selection"] as? [String: Any],
            Set(selection.keys) == Set(selectionKeys),
            let relayCandidates = integer(dictionary["relayCandidates"]),
            relayCandidates == 0,
            let pairId = pair["id"] as? String,
            !pairId.isEmpty,
            let pairState = pair["state"] as? String,
            pairState == "succeeded",
            pair["nominated"] as? Bool == true,
            let protocolName = pair["protocol"] as? String,
            protocolName == "udp",
            let localType = pair["localType"] as? String,
            ["host", "prflx"].contains(localType),
            let remoteType = pair["remoteType"] as? String,
            ["host", "prflx"].contains(remoteType),
            let source = selection["source"] as? String,
            source == "transport-selected-id",
            let dtlsState = selection["dtlsState"] as? String,
            dtlsState == "connected",
            let selectedPairId = selection["selectedCandidatePairId"] as? String,
            selectedPairId == pairId,
            let selectedTransportCount = integer(selection["selectedTransportCount"]),
            selectedTransportCount == 1,
            let transportCount = integer(selection["transportCount"]),
            transportCount == 1 else {
            throw QRWebKitBridgeError.invalidMessage
        }
        return .transportReady(QRTransportEvidence(
            measurementId: measurementId,
            generation: UInt64(generation),
            pairId: pairId,
            pairState: pairState,
            nominated: true,
            protocolName: protocolName,
            localType: localType,
            remoteType: remoteType,
            relayCandidates: relayCandidates,
            transportCount: transportCount,
            selectedTransportCount: selectedTransportCount,
            dtlsState: dtlsState
        ))
    }

    private static func pageError(_ dictionary: [String: Any]) throws -> QRWebKitBridgeMessage {
        guard Set(dictionary.keys) == Set(["type", "code", "generation"]),
              let code = dictionary["code"] as? String,
              !code.isEmpty,
              code.utf8.count <= 64,
              code.allSatisfy({ $0.isASCII && ($0.isLowercase || $0.isNumber || $0 == "-") }),
              let generation = integer(dictionary["generation"]),
              generation > 0 else {
            throw QRWebKitBridgeError.invalidMessage
        }
        return .pageError(code: code, generation: UInt64(generation))
    }

    private static func phoneReady(_ dictionary: [String: Any]) throws -> QRWebKitBridgeMessage {
        guard let measurementId = dictionary["measurementId"] as? String,
              !measurementId.isEmpty,
              let sampleRate = integer(dictionary["sampleRate"]),
              sampleRate == 44100 || sampleRate == 48000 else {
            throw QRWebKitBridgeError.invalidMessage
        }
        return .phoneReady(measurementId: measurementId, sampleRate: sampleRate)
    }

    private static func recordingStarted(_ dictionary: [String: Any]) throws -> QRWebKitBridgeMessage {
        guard Set(dictionary.keys) == Set([
            "type",
            "measurementId",
            "token",
            "exp",
            "generation"
        ]),
            let measurementId = dictionary["measurementId"] as? String,
            !measurementId.isEmpty,
            let token = dictionary["token"] as? String,
            QRWebKitPage.isSessionToken(token, length: 22),
            let expiresAt = integer64(dictionary["exp"]),
            expiresAt > 0,
            let generation = integer64(dictionary["generation"]),
            generation > 0 else {
            throw QRWebKitBridgeError.invalidMessage
        }
        return .recordingStarted(QRRecordingStarted(
            measurementId: measurementId,
            token: token,
            expiresAt: expiresAt,
            generation: UInt64(generation)
        ))
    }

    private static func result(_ dictionary: [String: Any]) throws -> QRWebKitBridgeMessage {
        guard let measurementId = dictionary["measurementId"] as? String,
              !measurementId.isEmpty,
              let sampleRate = integer(dictionary["sampleRate"]),
              sampleRate == 44100 || sampleRate == 48000,
              let sha256 = dictionary["sha256"] as? String,
              sha256.count == 64,
              sha256.allSatisfy(\.isHexDigit),
              let encoded = dictionary["wavBase64"] as? String,
              !encoded.isEmpty else {
            throw QRWebKitBridgeError.invalidMessage
        }
        guard encoded.count <= maxBase64Length else {
            throw QRWebKitBridgeError.messageTooLarge
        }
        guard let data = Data(base64Encoded: encoded, options: []),
              data.count >= 44,
              data.count <= 4 * 1024 * 1024 else {
            throw QRWebKitBridgeError.invalidMessage
        }
        return .result(measurementId: measurementId, sampleRate: sampleRate, sha256: sha256.lowercased(), wav: data)
    }

    private static func integer(_ value: Any?) -> Int? {
        guard let number = value as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID() else {
            return nil
        }
        let doubleValue = number.doubleValue
        guard doubleValue.isFinite, doubleValue == Double(number.intValue) else {
            return nil
        }
        return number.intValue
    }

    private static func integer64(_ value: Any?) -> Int64? {
        guard let number = value as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID() else {
            return nil
        }
        let doubleValue = number.doubleValue
        guard doubleValue.isFinite, doubleValue == Double(number.int64Value) else {
            return nil
        }
        return number.int64Value
    }
}

@MainActor
private final class QRWebKitMessageHandler: NSObject, WKScriptMessageHandler {
    weak var owner: QRWebKitBridgeController?

    init(owner: QRWebKitBridgeController) {
        self.owner = owner
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        owner?.userContentController(userContentController, didReceive: message)
    }
}

@MainActor
private final class QRWebKitResolveHandler: NSObject, WKScriptMessageHandlerWithReply {
    weak var owner: QRWebKitBridgeController?

    init(owner: QRWebKitBridgeController) {
        self.owner = owner
    }

    func userContentController(
        _ userContentController: WKUserContentController,
        didReceive message: WKScriptMessage,
        replyHandler: @escaping (Any?, String?) -> Void
    ) {
        guard let owner else {
            replyHandler([String: String](), nil)
            return
        }
        owner.resolveLocalHosts(message: message, replyHandler: replyHandler)
    }
}

@MainActor
final class QRWebKitBridgeController: NSObject {
    typealias ResultHandler = @MainActor (PhoneMicAnalysisResult) -> Void
    typealias ErrorHandler = @MainActor (QRWebKitBridgeError) -> Void

    private let receiver: QRMeasurementReceiver
    private let messageName: String
    private var configuration: QRWebKitBridgeConfiguration?
    private var session: QRMeasurementSession?
    private var generation: UInt64 = 0
    private var closed = true
    private var starting = false
    private var bridgeReady = false
    private var phoneReady = false
    private var sweepPermitted = false
    private var recordingStartedReceived = false
    private var recordingStartIsConfirmed = false
    private var pendingResult: (measurementId: String, sampleRate: Int, sha256: String, wav: Data)?
    private var resultReceived = false
    private var transportConfirmed = false
    private var pairingLinkEmitted = false
    private var pendingTransportConfirmation: (generation: UInt64, confirmed: Bool)?
    private var operationTask: Task<Void, Never>?
    private var resultTask: Task<Void, Never>?
    private var expiryTask: Task<Void, Never>?
    private var sweepCommandTask: Task<Void, Never>?
    private var receiverBeginTask: Task<QRMeasurementSession, Error>?
    private var receiverCloseTask: Task<Void, Never>?
    private(set) var webView: WKWebView?

    var onResult: ResultHandler?
    var onError: ErrorHandler?
    var onPairingLink: (@MainActor (URL) -> Void)?
    var onTransportEvidence: (@MainActor (QRTransportEvidence) -> Void)?
    var onRecordingStarted: (@MainActor (String, Int64) -> Void)?

    init(receiver: QRMeasurementReceiver = QRMeasurementReceiver(), messageName: String = "systemeqQR") {
        self.receiver = receiver
        self.messageName = messageName
    }

    func start(_ configuration: QRWebKitBridgeConfiguration) async throws {
        try validate(configuration)
        let preparedHTML: String
        if let page = configuration.page {
            let resource = try QRWebKitPage.loadBundledHTML()
            preparedHTML = try QRWebKitPage.prepareHTML(resource, relayOrigin: page.relayOrigin)
        } else {
            preparedHTML = configuration.html
        }
        close()
        generation &+= 1
        let startGeneration = generation
        let bootstrapScript: String? = if let page = configuration.page {
            try QRWebKitPage.bootstrapScript(QRPageBootstrap(
                version: 1,
                pairingId: configuration.pairingId,
                measurementId: configuration.measurementId,
                generation: startGeneration,
                expiresAt: Self.epochMilliseconds(configuration.expiresAt),
                sampleRate: page.sampleRate,
                relayOrigin: QRWebKitPage.canonicalOrigin(page.relayOrigin) ?? page.relayOrigin.absoluteString,
                relaySessionId: page.relaySessionId,
                macBearer: page.macBearer,
                phonePageURL: page.phonePageURL.absoluteString,
                phoneBearer: page.phoneBearer,
                userApproved: configuration.userApproved
            ))
        } else {
            nil
        }
        starting = true
        defer {
            if starting, generation == startGeneration {
                close()
            }
        }
        await receiverCloseTask?.value
        try checkStartup(generation: startGeneration)
        let receiver = self.receiver
        let beginTask = Task {
            try Task.checkCancellation()
            return try await receiver.begin(
                pairingId: configuration.pairingId,
                measurementId: configuration.measurementId,
                expiresAt: configuration.expiresAt,
                userApproved: configuration.userApproved
            )
        }
        receiverBeginTask = beginTask
        let newSession: QRMeasurementSession
        do {
            newSession = try await beginTask.value
        } catch let error as QRMeasurementReceiverError {
            try checkStartup(generation: startGeneration)
            throw QRWebKitBridgeError.receiver(error)
        } catch {
            try checkStartup(generation: startGeneration)
            throw QRWebKitBridgeError.invalidConfiguration
        }
        try checkStartup(generation: startGeneration)
        guard configuration.expiresAt > Date() else {
            throw QRWebKitBridgeError.expired
        }
        receiverBeginTask = nil
        session = newSession
        self.configuration = configuration
        starting = false
        closed = false
        bridgeReady = false
        phoneReady = false
        sweepPermitted = false
        recordingStartedReceived = false
        recordingStartIsConfirmed = false
        pendingResult = nil
        resultReceived = false
        transportConfirmed = configuration.transportConfirmed
        if let pending = pendingTransportConfirmation,
           pending.generation == startGeneration,
           pending.confirmed {
            transportConfirmed = true
        }
        pendingTransportConfirmation = nil
        pairingLinkEmitted = false
        createWebView(configuration, bootstrapScript: bootstrapScript)
        scheduleExpiry()
        webView?.loadHTMLString(preparedHTML, baseURL: configuration.trustedURL)
    }

    private static func epochMilliseconds(_ date: Date) -> Int64 {
        Int64((date.timeIntervalSince1970 * 1000).rounded())
    }

    private func effectivePort(_ components: URLComponents) -> Int? {
        let scheme = components.scheme?.lowercased()
        let defaultPort = scheme == "https" ? 443 : (scheme == "http" ? 80 : nil)
        return components.port ?? defaultPort
    }

    private func checkStartup(generation startGeneration: UInt64) throws {
        guard starting, generation == startGeneration else {
            throw QRWebKitBridgeError.closed
        }
        try Task.checkCancellation()
    }

    func setTransportConfirmed(_ confirmed: Bool) {
        if starting {
            if confirmed {
                pendingTransportConfirmation = (generation, true)
            } else {
                pendingTransportConfirmation = nil
                close()
            }
            return
        }
        guard !closed, let configuration else {
            return
        }
        if !confirmed {
            fail(.transportLost)
            return
        }
        guard configuration.expiresAt > Date() else {
            fail(.expired)
            return
        }
        transportConfirmed = true
        authorizeSweepIfPossible()
    }

    func close() {
        guard starting || !closed else {
            return
        }
        closed = true
        starting = false
        generation &+= 1
        operationTask?.cancel()
        operationTask = nil
        resultTask?.cancel()
        resultTask = nil
        expiryTask?.cancel()
        expiryTask = nil
        sweepCommandTask?.cancel()
        sweepCommandTask = nil
        configuration = nil
        session = nil
        bridgeReady = false
        phoneReady = false
        sweepPermitted = false
        recordingStartedReceived = false
        recordingStartIsConfirmed = false
        pendingResult = nil
        resultReceived = false
        transportConfirmed = false
        pairingLinkEmitted = false
        pendingTransportConfirmation = nil
        if let view = webView {
            view.stopLoading()
            view.configuration.userContentController.removeScriptMessageHandler(forName: messageName)
            view.configuration.userContentController.removeScriptMessageHandler(
                forName: "\(messageName)Resolve",
                contentWorld: .page
            )
            view.configuration.userContentController.removeAllUserScripts()
            view.navigationDelegate = nil
            view.removeFromSuperview()
        }
        webView = nil
        let receiver = self.receiver
        let priorClose = receiverCloseTask
        let pendingBegin = receiverBeginTask
        receiverBeginTask = nil
        pendingBegin?.cancel()
        receiverCloseTask = Task {
            await priorClose?.value
            if let pendingBegin {
                _ = await pendingBegin.result
            }
            await receiver.close()
        }
    }

    private func fail(_ error: QRWebKitBridgeError) {
        guard !closed else {
            return
        }
        let handler = onError
        close()
        handler?(error)
    }

    private func validate(_ configuration: QRWebKitBridgeConfiguration) throws {
        let lifetime = configuration.expiresAt.timeIntervalSinceNow
        let htmlValid = configuration.page == nil
            ? !configuration.html.isEmpty && configuration.html.utf8.count <= QRWebKitPage.maxHTMLBytes
            : configuration.html.isEmpty
        guard configuration.trustedURL.scheme?.lowercased() == "https",
              configuration.trustedURL.host != nil,
              configuration.trustedURL.user == nil,
              configuration.trustedURL.password == nil,
              configuration.trustedURL.fragment == nil,
              htmlValid,
              !configuration.pairingId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !configuration.measurementId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              lifetime > 0, lifetime <= 600 else {
            throw QRWebKitBridgeError.invalidConfiguration
        }
        if let page = configuration.page {
            guard !configuration.transportConfirmed else {
                throw QRWebKitBridgeError.invalidConfiguration
            }
            try validate(
                page,
                pairingId: configuration.pairingId,
                measurementId: configuration.measurementId,
                lifetime: lifetime
            )
        }
    }

    private func validate(
        _ page: QRPageConfiguration,
        pairingId: String,
        measurementId: String,
        lifetime: TimeInterval
    ) throws {
        let pinValid = page.relayCertificateSHA256.map { pin in
            pin.count == 64 && pin.allSatisfy(\.isHexDigit)
        } ?? true
        guard QRWebKitPage.canonicalOrigin(page.relayOrigin) != nil,
              QRWebKitPage.isSessionToken(page.relaySessionId, length: 22),
              QRWebKitPage.isSessionToken(page.macBearer, length: 43),
              QRWebKitPage.isSessionToken(page.phoneBearer, length: 43),
              page.sampleRate == 44100 || page.sampleRate == 48000,
              page.phonePageURL.scheme?.lowercased() == "https",
              page.phonePageURL.host != nil,
              page.phonePageURL.user == nil,
              page.phonePageURL.password == nil,
              page.phonePageURL.query == nil,
              page.phonePageURL.fragment == nil,
              !page.phonePageURL.path.isEmpty,
              page.phonePageURL.path != "/",
              page.phonePageURL.absoluteString.utf8.count <= 512,
              QRWebKitPage.isSessionToken(pairingId, length: 22),
              QRWebKitPage.isSessionToken(measurementId, length: 22),
              lifetime > 0, lifetime <= 600,
              pinValid else {
            throw QRWebKitBridgeError.invalidConfiguration
        }
    }

    private func createWebView(
        _ configuration: QRWebKitBridgeConfiguration,
        bootstrapScript: String?
    ) {
        let contentController = WKUserContentController()
        contentController.add(QRWebKitMessageHandler(owner: self), name: messageName)
        contentController.addScriptMessageHandler(
            QRWebKitResolveHandler(owner: self),
            contentWorld: .page,
            name: "\(messageName)Resolve"
        )
        if let bootstrapScript {
            contentController.addUserScript(WKUserScript(
                source: bootstrapScript,
                injectionTime: .atDocumentStart,
                forMainFrameOnly: true
            ))
        }
        let webConfiguration = WKWebViewConfiguration()
        webConfiguration.websiteDataStore = .nonPersistent()
        webConfiguration.userContentController = contentController
        let view = WKWebView(frame: .zero, configuration: webConfiguration)
        view.navigationDelegate = self
        webView = view
    }

    private func scheduleExpiry() {
        expiryTask?.cancel()
        guard let configuration else {
            return
        }
        let interval = configuration.expiresAt.timeIntervalSinceNow
        guard interval > 0 else {
            fail(.expired)
            return
        }
        let startGeneration = generation
        let nanoseconds = UInt64(interval * 1_000_000_000)
        expiryTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: nanoseconds)
            guard let self, !self.closed, self.generation == startGeneration else {
                return
            }
            self.fail(.expired)
        }
    }

    private func handle(_ message: QRWebKitBridgeMessage) {
        guard !closed, let configuration, let session else {
            fail(.notStarted)
            return
        }
        switch message {
        case let .bridgeReady(binding):
            guard !bridgeReady else {
                fail(.duplicateMessage)
                return
            }
            if configuration.page != nil {
                guard let binding,
                      binding.pairingId == configuration.pairingId,
                      binding.measurementId == configuration.measurementId,
                      binding.generation == generation,
                      binding.expiresAt == Self.epochMilliseconds(configuration.expiresAt) else {
                    fail(.untrustedMessage)
                    return
                }
            }
            bridgeReady = true
        case let .pairingReady(qrLink, expiresAt, messageGeneration):
            guard bridgeReady, !pairingLinkEmitted, let page = configuration.page else {
                fail(.untrustedMessage)
                return
            }
            guard messageGeneration == generation,
                  expiresAt > Self.epochMilliseconds(Date()),
                  expiresAt <= Self.epochMilliseconds(configuration.expiresAt),
                  let url = URL(string: qrLink),
                  let link = URLComponents(url: url, resolvingAgainstBaseURL: false),
                  let phone = URLComponents(url: page.phonePageURL, resolvingAgainstBaseURL: false),
                  link.user == nil,
                  link.password == nil,
                  link.scheme?.lowercased() == "https",
                  link.host?.lowercased() == phone.host?.lowercased(),
                  effectivePort(link) == effectivePort(phone),
                  link.path == phone.path,
                  let items = link.queryItems,
                  items.count == 1,
                  items[0].name == "role",
                  items[0].value == "phone",
                  let fragment = link.fragment,
                  fragment.hasPrefix("s3q1."),
                  !fragment.isEmpty else {
                fail(.untrustedMessage)
                return
            }
            pairingLinkEmitted = true
            onPairingLink?(url)
        case let .transportReady(evidence):
            guard bridgeReady, configuration.page != nil else {
                fail(.untrustedMessage)
                return
            }
            guard evidence.measurementId == session.measurementId else {
                fail(.measurementMismatch)
                return
            }
            guard evidence.generation == generation else {
                fail(.untrustedMessage)
                return
            }
            onTransportEvidence?(evidence)
        case let .pageError(code, messageGeneration):
            guard configuration.page != nil else {
                fail(.invalidMessage)
                return
            }
            guard messageGeneration == generation else {
                fail(.untrustedMessage)
                return
            }
            fail(.page(code))
        case let .phoneReady(measurementId, sampleRate):
            guard bridgeReady, operationTask == nil, !phoneReady else {
                fail(.duplicateMessage)
                return
            }
            guard measurementId == session.measurementId else {
                fail(.measurementMismatch)
                return
            }
            let startGeneration = generation
            operationTask = Task { @MainActor [weak self] in
                guard let self else {
                    return
                }
                do {
                    try await self.receiver.phoneReady(
                        pairingId: configuration.pairingId,
                        measurementId: measurementId,
                        sampleRate: sampleRate
                    )
                    guard !self.closed, self.generation == startGeneration else {
                        return
                    }
                    self.phoneReady = true
                    self.operationTask = nil
                    self.authorizeSweepIfPossible()
                } catch let error as QRMeasurementReceiverError {
                    guard !self.closed, self.generation == startGeneration else {
                        return
                    }
                    self.operationTask = nil
                    self.fail(.receiver(error))
                } catch {
                    guard !self.closed, self.generation == startGeneration else {
                        return
                    }
                    self.operationTask = nil
                    self.fail(.invalidMessage)
                }
            }
        case let .recordingStarted(started):
            guard bridgeReady,
                  phoneReady,
                  sweepPermitted,
                  !recordingStartedReceived,
                  !recordingStartIsConfirmed,
                  !resultReceived,
                  resultTask == nil else {
                fail(.duplicateMessage)
                return
            }
            guard started.measurementId == session.measurementId else {
                fail(.measurementMismatch)
                return
            }
            guard started.generation == generation else {
                fail(.untrustedMessage)
                return
            }
            let now = Self.epochMilliseconds(Date())
            guard started.expiresAt > now,
                  started.expiresAt <= Self.epochMilliseconds(configuration.expiresAt) else {
                fail(.expired)
                return
            }
            guard transportConfirmed else {
                fail(.transportLost)
                return
            }
            recordingStartedReceived = true
            onRecordingStarted?(started.token, started.expiresAt)
        case let .result(measurementId, sampleRate, sha256, wav):
            guard bridgeReady,
                  phoneReady,
                  sweepPermitted,
                  recordingStartedReceived,
                  !resultReceived,
                  resultTask == nil else {
                fail(.duplicateMessage)
                return
            }
            guard measurementId == session.measurementId else {
                fail(.measurementMismatch)
                return
            }
            guard transportConfirmed else {
                fail(.transportLost)
                return
            }
            if !recordingStartIsConfirmed {
                guard pendingResult == nil else {
                    fail(.duplicateMessage)
                    return
                }
                pendingResult = (measurementId, sampleRate, sha256, wav)
                return
            }
            startResultTask(
                measurementId: measurementId,
                sampleRate: sampleRate,
                sha256: sha256,
                wav: wav,
                configuration: configuration
            )
        case .close:
            close()
        case .transportLost:
            fail(.transportLost)
        }
    }

    private func startResultTask(
        measurementId: String,
        sampleRate: Int,
        sha256: String,
        wav: Data,
        configuration: QRWebKitBridgeConfiguration
    ) {
        guard !closed,
              recordingStartIsConfirmed,
              !resultReceived,
              resultTask == nil else {
            return
        }
        let startGeneration = generation
        resultTask = Task { @MainActor [weak self] in
            guard let self else {
                return
            }
            do {
                let result = try await self.receiver.acceptResult(
                    pairingId: configuration.pairingId,
                    measurementId: measurementId,
                    wavData: wav,
                    expectedSampleRate: sampleRate,
                    expectedSHA256: sha256,
                    transportConfirmed: self.transportConfirmed
                )
                guard !self.closed,
                      self.generation == startGeneration,
                      self.transportConfirmed,
                      !self.resultReceived else {
                    return
                }
                guard configuration.expiresAt > Date() else {
                    self.fail(.expired)
                    return
                }
                self.resultReceived = true
                self.resultTask = nil
                self.onResult?(result)
            } catch let error as QRMeasurementReceiverError {
                guard !self.closed, self.generation == startGeneration else {
                    return
                }
                self.fail(.receiver(error))
            } catch {
                guard !self.closed, self.generation == startGeneration else {
                    return
                }
                self.fail(.invalidMessage)
            }
        }
    }

    func recordingStartConfirmed() {
        guard !closed, recordingStartedReceived, !recordingStartIsConfirmed else {
            return
        }
        recordingStartIsConfirmed = true
        guard let pending = pendingResult, let configuration else {
            return
        }
        pendingResult = nil
        startResultTask(
            measurementId: pending.measurementId,
            sampleRate: pending.sampleRate,
            sha256: pending.sha256,
            wav: pending.wav,
            configuration: configuration
        )
    }

    private func authorizeSweepIfPossible() {
        guard !closed,
              phoneReady,
              transportConfirmed,
              !sweepPermitted,
              let configuration,
              let session else {
            return
        }
        sweepPermitted = true
        let startGeneration = generation
        operationTask = Task { @MainActor [weak self] in
            guard let self else {
                return
            }
            do {
                let token = try await self.receiver.permitSweep(
                    pairingId: configuration.pairingId,
                    measurementId: session.measurementId,
                    transportConfirmed: true
                )
                guard !self.closed,
                      self.generation == startGeneration,
                      self.transportConfirmed else {
                    return
                }
                self.operationTask = nil
                self.notifySweepAuthorized(token: token)
            } catch let error as QRMeasurementReceiverError {
                guard !self.closed, self.generation == startGeneration else {
                    return
                }
                self.operationTask = nil
                self.fail(.receiver(error))
            } catch {
                guard !self.closed, self.generation == startGeneration else {
                    return
                }
                self.operationTask = nil
                self.fail(.invalidMessage)
            }
        }
    }

    private func notifySweepAuthorized(token: String) {
        guard let view = webView, let configuration else {
            return
        }
        let startGeneration = generation
        sweepCommandTask?.cancel()
        sweepCommandTask = Task { @MainActor [weak self, weak view] in
            guard let self, let view, !self.closed, self.generation == startGeneration, !Task.isCancelled else {
                return
            }
            guard configuration.expiresAt > Date() else {
                self.fail(.expired)
                return
            }
            do {
                _ = try await view.callAsyncJavaScript(
                    "window.__systemeqQRBridge && window.__systemeqQRBridge.sweepAuthorized ? window.__systemeqQRBridge.sweepAuthorized(token, generation) : undefined",
                    arguments: ["token": token, "generation": Int(startGeneration)],
                    in: nil,
                    contentWorld: .page
                )
            } catch {
                guard !self.closed, self.generation == startGeneration else {
                    return
                }
                self.fail(.bridgeCommandFailed)
            }
        }
    }
}

extension QRWebKitBridgeController: WKScriptMessageHandler {
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let webView, webView.configuration.userContentController === userContentController else {
            return
        }
        guard !closed,
              message.name == messageName,
              message.frameInfo.isMainFrame,
              let configuration,
              message.frameInfo.request.url == configuration.trustedURL,
              QRWebKitBridgePolicy.isTrustedOrigin(
                  protocolName: message.frameInfo.securityOrigin.protocol,
                  host: message.frameInfo.securityOrigin.host,
                  port: message.frameInfo.securityOrigin.port,
                  trustedURL: configuration.trustedURL
              ) else {
            fail(.untrustedMessage)
            return
        }
        do {
            let parsed = try QRWebKitBridgeMessageParser.parse(message.body)
            handle(parsed)
        } catch let error as QRWebKitBridgeError {
            fail(error)
        } catch {
            fail(.invalidMessage)
        }
    }

    func resolveLocalHosts(message: WKScriptMessage, replyHandler: @escaping (Any?, String?) -> Void) {
        guard !closed,
              message.name == "\(messageName)Resolve",
              message.frameInfo.isMainFrame,
              let configuration,
              message.frameInfo.request.url == configuration.trustedURL,
              QRWebKitBridgePolicy.isTrustedOrigin(
                  protocolName: message.frameInfo.securityOrigin.protocol,
                  host: message.frameInfo.securityOrigin.host,
                  port: message.frameInfo.securityOrigin.port,
                  trustedURL: configuration.trustedURL
              ),
              let body = message.body as? [String: Any],
              let hosts = body["hosts"] as? [String],
              !hosts.isEmpty else {
            replyHandler([String: String](), nil)
            return
        }
        let boundedHosts = Array(hosts.prefix(16)).filter { Self.isValidLocalHostname($0) }
        guard !boundedHosts.isEmpty else {
            replyHandler([String: String](), nil)
            return
        }
        Task.detached(priority: .userInitiated) {
            var resolved: [String: String] = [:]
            let lanIPv4 = Self.primaryLANIPv4()
            for host in boundedHosts where resolved[host] == nil {
                if let ip = lanIPv4 ?? Self.resolveLocalHost(host) {
                    resolved[host] = ip
                }
            }
            let resolvedSnapshot = resolved
            await MainActor.run {
                replyHandler(resolvedSnapshot, nil)
            }
        }
    }

    nonisolated private static func isValidLocalHostname(_ host: String) -> Bool {
        guard host.hasSuffix(".local"), host.count > 6, host.count <= 128 else {
            return false
        }
        let prefix = host.dropLast(6)
        return prefix.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == ".") }
    }

    nonisolated private static func resolveLocalHost(_ host: String) -> String? {
        var hints = addrinfo(
            ai_flags: 0,
            ai_family: AF_UNSPEC,
            ai_socktype: SOCK_DGRAM,
            ai_protocol: 0,
            ai_addrlen: 0,
            ai_canonname: nil,
            ai_addr: nil,
            ai_next: nil
        )
        var result: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, nil, &hints, &result) == 0, let first = result else {
            return nil
        }
        defer { freeaddrinfo(result) }

        var ipv6Fallback: String?
        var pointer: UnsafeMutablePointer<addrinfo>? = first
        while let current = pointer {
            defer { pointer = current.pointee.ai_next }
            guard let addr = current.pointee.ai_addr else { continue }
            if current.pointee.ai_family == AF_INET {
                var sin = UnsafeRawPointer(addr).load(as: sockaddr_in.self)
                let raw = UInt32(bigEndian: sin.sin_addr.s_addr)
                let firstOctet = (raw >> 24) & 0xFF
                let secondOctet = (raw >> 16) & 0xFF
                if raw == 0 || firstOctet == 127 || (firstOctet == 169 && secondOctet == 254) {
                    continue
                }
                var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                if inet_ntop(AF_INET, &sin.sin_addr, &buffer, socklen_t(INET_ADDRSTRLEN)) != nil {
                    return String(cString: buffer)
                }
            } else if current.pointee.ai_family == AF_INET6, ipv6Fallback == nil {
                var sin6 = UnsafeRawPointer(addr).load(as: sockaddr_in6.self)
                let bytes = withUnsafeBytes(of: sin6.sin6_addr) { Array($0) }
                let isAllZero = bytes.allSatisfy { $0 == 0 }
                let isLoopback = bytes.dropLast().allSatisfy { $0 == 0 } && bytes.last == 1
                let isLinkLocal = bytes[0] == 0xFE && (bytes[1] & 0xC0) == 0x80
                if isAllZero || isLoopback || isLinkLocal {
                    continue
                }
                var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
                if inet_ntop(AF_INET6, &sin6.sin6_addr, &buffer, socklen_t(INET6_ADDRSTRLEN)) != nil {
                    ipv6Fallback = String(cString: buffer)
                }
            }
        }
        return ipv6Fallback
    }

    nonisolated private static func primaryLANIPv4() -> String? {
        var first: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&first) == 0, let head = first else {
            return nil
        }
        defer { freeifaddrs(head) }

        var fallback: String?
        var pointer: UnsafeMutablePointer<ifaddrs>? = head
        while let current = pointer {
            defer { pointer = current.pointee.ifa_next }
            let flags = Int32(current.pointee.ifa_flags)
            guard (flags & IFF_UP) != 0,
                  (flags & IFF_LOOPBACK) == 0,
                  let addr = current.pointee.ifa_addr,
                  addr.pointee.sa_family == UInt8(AF_INET) else {
                continue
            }
            let name = current.pointee.ifa_name.map { String(cString: $0) } ?? ""
            guard name.hasPrefix("en") else {
                continue
            }
            var sin = UnsafeRawPointer(addr).load(as: sockaddr_in.self)
            let raw = UInt32(bigEndian: sin.sin_addr.s_addr)
            let o1 = (raw >> 24) & 0xFF
            let o2 = (raw >> 16) & 0xFF
            let isPrivate = o1 == 10 || (o1 == 172 && (16...31).contains(o2)) || (o1 == 192 && o2 == 168)
            guard isPrivate else {
                continue
            }
            var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            if inet_ntop(AF_INET, &sin.sin_addr, &buffer, socklen_t(INET_ADDRSTRLEN)) != nil {
                let ip = String(cString: buffer)
                if name == "en0" {
                    return ip
                }
                if fallback == nil {
                    fallback = ip
                }
            }
        }
        return fallback
    }
}

extension QRWebKitBridgeController: WKNavigationDelegate {
    func webView(
        _ webView: WKWebView,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        guard webView === self.webView,
              challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let configuration,
              let page = configuration.page,
              let pin = page.relayCertificateSHA256?.lowercased(),
              challenge.protectionSpace.host.caseInsensitiveCompare(
                  page.relayOrigin.host ?? ""
              ) == .orderedSame,
              challenge.protectionSpace.port == (page.relayOrigin.port ?? 443),
              let trust = challenge.protectionSpace.serverTrust,
              let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate],
              let certificate = chain.first else {
            completionHandler(.performDefaultHandling, nil)
            return
        }
        let data = SecCertificateCopyData(certificate) as Data
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        if digest == pin {
            completionHandler(.useCredential, URLCredential(trust: trust))
        } else {
            completionHandler(.cancelAuthenticationChallenge, nil)
        }
    }

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
    ) {
        guard webView === self.webView else {
            decisionHandler(.cancel)
            return
        }
        guard let configuration,
              QRWebKitBridgePolicy.isTrustedMainFrame(
                  url: navigationAction.request.url,
                  isMainFrame: navigationAction.targetFrame?.isMainFrame == true,
                  trustedURL: configuration.trustedURL
              ) else {
            decisionHandler(.cancel)
            fail(.untrustedNavigation)
            return
        }
        decisionHandler(.allow)
    }

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationResponse: WKNavigationResponse,
        decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void
    ) {
        guard webView === self.webView else {
            decisionHandler(.cancel)
            return
        }
        guard let configuration,
              navigationResponse.isForMainFrame,
              navigationResponse.response.url == configuration.trustedURL else {
            decisionHandler(.cancel)
            fail(.untrustedNavigation)
            return
        }
        decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation?) {
        guard webView === self.webView else {
            return
        }
        guard let configuration, webView.url == configuration.trustedURL else {
            fail(.untrustedNavigation)
            return
        }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation?, withError error: Error) {
        guard webView === self.webView else {
            return
        }
        fail(.navigationFailed)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation?, withError error: Error) {
        guard webView === self.webView else {
            return
        }
        fail(.navigationFailed)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        guard webView === self.webView else {
            return
        }
        fail(.webContentTerminated)
    }
}
