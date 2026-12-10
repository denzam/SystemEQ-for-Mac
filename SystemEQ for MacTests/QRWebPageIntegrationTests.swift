import AppKit
import CryptoKit
import Foundation
import Security
@testable import SystemEQ_for_Mac
import WebKit
import XCTest

private struct QRFixureEnvironment {
    let relayOrigin: URL
    let pin: String
    let sessionId: String
    let macBearer: String
    let phoneBearer: String
    let pilotSecret: String
    let phoneHTML: String

    static func load() throws -> QRFixureEnvironment? {
        let environment = ProcessInfo.processInfo.environment
        guard let origin = environment["QR_FIXTURE_RELAY_ORIGIN"],
              let pin = environment["QR_FIXTURE_RELAY_PIN"],
              let sessionId = environment["QR_FIXTURE_SESSION_ID"],
              let macBearer = environment["QR_FIXTURE_MAC_BEARER"],
              let phoneBearer = environment["QR_FIXTURE_PHONE_BEARER"],
              let pilotSecret = environment["QR_FIXTURE_PILOT_SECRET"],
              let phonePath = environment["QR_FIXTURE_PHONE_HTML"] else {
            return nil
        }
        guard let relay = URL(string: origin),
              relay.scheme == "https",
              relay.host != nil,
              pin.count == 64,
              pin.allSatisfy(\.isHexDigit),
              sessionId.count == 22,
              macBearer.count == 43,
              phoneBearer.count == 43,
              !pilotSecret.isEmpty else {
            throw QRFixureError.invalidEnvironment
        }
        let phoneHTML = try String(contentsOfFile: phonePath, encoding: .utf8)
        guard phoneHTML.contains("default-src 'none'"), phoneHTML.contains("connect-src \(origin)") else {
            throw QRFixureError.invalidPhoneFixture
        }
        return QRFixureEnvironment(
            relayOrigin: relay,
            pin: pin.lowercased(),
            sessionId: sessionId,
            macBearer: macBearer,
            phoneBearer: phoneBearer,
            pilotSecret: pilotSecret,
            phoneHTML: phoneHTML
        )
    }
}

private enum QRFixureError: Error {
    case invalidEnvironment
    case invalidPhoneFixture
    case resetFailed
    case missingPairingLink
    case missingNavigationDelegate
}

private final class QRFixureURLSession: NSObject, URLSessionDelegate {
    private let pin: String
    private let host: String
    private let port: Int
    private var session: URLSession!

    init(relayOrigin: URL, pin: String) {
        self.pin = pin.lowercased()
        self.host = relayOrigin.host ?? ""
        self.port = relayOrigin.port ?? 443
        super.init()
        session = URLSession(
            configuration: .ephemeral,
            delegate: self,
            delegateQueue: nil
        )
    }

    func reset(_ environment: QRFixureEnvironment) throws {
        var request = URLRequest(url: environment.relayOrigin.appendingPathComponent(
            "/v1/sessions/\(environment.sessionId)/reset"
        ))
        request.httpMethod = "POST"
        request.setValue(environment.pilotSecret, forHTTPHeaderField: "X-Pilot-Secret")
        let semaphore = DispatchSemaphore(value: 0)
        var status = 0
        session.dataTask(with: request) { _, response, _ in
            status = (response as? HTTPURLResponse)?.statusCode ?? 0
            semaphore.signal()
        }.resume()
        guard semaphore.wait(timeout: .now() + 5) == .success, status == 200 else {
            throw QRFixureError.resetFailed
        }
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
            completionHandler(.cancelAuthenticationChallenge, nil)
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
}

@MainActor
private final class QRFixurePhoneNavigation: NSObject, WKNavigationDelegate {
    let trustedURL: URL
    let relayHost: String
    let relayPort: Int
    let pin: String
    var denied: [String] = []

    init(trustedURL: URL, relayHost: String, relayPort: Int, pin: String) {
        self.trustedURL = trustedURL
        self.relayHost = relayHost
        self.relayPort = relayPort
        self.pin = pin.lowercased()
    }

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
    ) {
        guard navigationAction.targetFrame?.isMainFrame == true,
              navigationAction.request.url == trustedURL else {
            denied.append(navigationAction.request.url?.absoluteString ?? "nil")
            decisionHandler(.cancel)
            return
        }
        decisionHandler(.allow)
    }

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationResponse: WKNavigationResponse,
        decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void
    ) {
        guard navigationResponse.isForMainFrame,
              navigationResponse.response.url == trustedURL else {
            denied.append(navigationResponse.response.url?.absoluteString ?? "nil")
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
        let data = SecCertificateCopyData(certificate) as Data
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        if digest == pin {
            completionHandler(.useCredential, URLCredential(trust: trust))
        } else {
            completionHandler(.cancelAuthenticationChallenge, nil)
        }
    }
}

@MainActor
private final class ForeignFrameNavigation: NSObject, WKNavigationDelegate {
    private let host: String
    private let port: Int
    private let pin: String

    init(relayHost: String, relayPort: Int, pin: String) {
        self.host = relayHost
        self.port = relayPort
        self.pin = pin.lowercased()
    }

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
    ) {
        decisionHandler(.allow)
    }

    func webView(
        _ webView: WKWebView,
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
        let data = SecCertificateCopyData(certificate) as Data
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        if digest == pin {
            completionHandler(.useCredential, URLCredential(trust: trust))
        } else {
            completionHandler(.cancelAuthenticationChallenge, nil)
        }
    }
}

@MainActor
private final class QRFixureRun {
    let finished = XCTestExpectation(description: "measurement finished")
    let paired = XCTestExpectation(description: "pairing link")
    var link: URL?
    var result: PhoneMicAnalysisResult?
    var error: QRWebKitBridgeError?
    var phoneView: WKWebView?
    var phoneNavigation: QRFixurePhoneNavigation?
    var macWindow: NSWindow?
    var phoneWindow: NSWindow?
}

@MainActor
final class QRWebPageIntegrationTests: XCTestCase {
    private let macPageURL = URL(string: "https://systemeq-qr.invalid/mac")!
    private let phonePageURL = URL(string: "https://phone.test/stage3a/peer.html")!
    private var testWindows: [NSWindow] = []

    @MainActor
    override func tearDown() async throws {
        for window in testWindows {
            window.contentView = nil
            window.orderOut(nil)
            window.close()
        }
        testWindows.removeAll()
        try await super.tearDown()
    }

    private func fixture() throws -> QRFixureEnvironment? {
        try QRFixureEnvironment.load()
    }

    private func measurementID(_ seed: UInt8) -> String {
        var bytes = [UInt8](repeating: seed, count: 16)
        bytes[15] &= 0xF0
        return Data(bytes).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private func configuration(
        environment: QRFixureEnvironment,
        rate: Int,
        measurementId: String
    ) -> QRWebKitBridgeConfiguration {
        let page = QRPageConfiguration(
            relayOrigin: environment.relayOrigin,
            relaySessionId: environment.sessionId,
            macBearer: environment.macBearer,
            phonePageURL: phonePageURL,
            phoneBearer: environment.phoneBearer,
            sampleRate: rate,
            relayCertificateSHA256: environment.pin
        )
        return QRWebKitBridgeConfiguration(
            trustedURL: macPageURL,
            html: "",
            pairingId: String(repeating: "p", count: 22),
            measurementId: measurementId,
            expiresAt: Date().addingTimeInterval(120),
            userApproved: true,
            transportConfirmed: false,
            page: page
        )
    }

    private func window(for view: WKWebView) -> NSWindow {
        view.frame = NSRect(x: 0, y: 0, width: 900, height: 700)
        let window = NSWindow(
            contentRect: view.frame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = view
        window.orderBack(nil)
        testWindows.append(window)
        return window
    }

    func testForbiddenNavigationClosesBridge() async throws {
        guard let environment = try fixture() else {
            throw XCTSkip("QR fixture environment is not configured")
        }
        let relay = QRFixureURLSession(relayOrigin: environment.relayOrigin, pin: environment.pin)
        try relay.reset(environment)
        let receiver = QRMeasurementReceiver(playback: { _ in })
        let bridge = QRWebKitBridgeController(receiver: receiver)
        defer { bridge.close() }
        let run = QRFixureRun()
        bridge.onPairingLink = { [weak run] url in
            run?.link = url
            run?.paired.fulfill()
        }
        bridge.onError = { [weak run] error in
            run?.error = error
            run?.finished.fulfill()
        }
        try await bridge.start(configuration(
            environment: environment,
            rate: 48000,
            measurementId: measurementID(0x41)
        ))
        run.macWindow = try window(for: XCTUnwrap(bridge.webView))
        await fulfillment(of: [run.paired], timeout: 10)
        let view = try XCTUnwrap(bridge.webView)
        _ = try await view.evaluateJavaScript("window.location.href = 'https://foreign.test/'")
        await fulfillment(of: [run.finished], timeout: 10)
        XCTAssertEqual(run.error, .untrustedNavigation)
        XCTAssertNil(bridge.webView)
    }

    func testForeignOriginMessageIsRejected() async throws {
        guard let environment = try fixture() else {
            throw XCTSkip("QR fixture environment is not configured")
        }
        let bridge = QRWebKitBridgeController()
        defer { bridge.close() }
        let run = QRFixureRun()
        bridge.onError = { [weak run] error in
            run?.error = error
            run?.finished.fulfill()
        }
        let configuration = QRWebKitBridgeConfiguration(
            trustedURL: macPageURL,
            html: "<!doctype html><title>Trusted page</title>",
            pairingId: "pairing-local",
            measurementId: "measurement-local",
            expiresAt: Date().addingTimeInterval(10),
            userApproved: true,
            transportConfirmed: true,
            page: nil
        )
        try await bridge.start(configuration)
        let view = try XCTUnwrap(bridge.webView)
        let foreignURL = environment.relayOrigin.appendingPathComponent("/foreign")
        let navigation = ForeignFrameNavigation(
            relayHost: environment.relayOrigin.host ?? "",
            relayPort: environment.relayOrigin.port ?? 443,
            pin: environment.pin
        )
        view.navigationDelegate = navigation
        view.load(URLRequest(url: foreignURL))
        await fulfillment(of: [run.finished], timeout: 10)
        XCTAssertEqual(run.error, .untrustedMessage)
        XCTAssertNil(bridge.webView)
        withExtendedLifetime(navigation) {}
    }

    func testIframeDoesNotReplaceMainFrame() async throws {
        guard let environment = try fixture() else {
            throw XCTSkip("QR fixture environment is not configured")
        }
        let relay = QRFixureURLSession(relayOrigin: environment.relayOrigin, pin: environment.pin)
        try relay.reset(environment)
        let receiver = QRMeasurementReceiver(playback: { _ in })
        let bridge = QRWebKitBridgeController(receiver: receiver)
        defer { bridge.close() }
        let run = QRFixureRun()
        bridge.onPairingLink = { [weak run] url in
            run?.link = url
            run?.paired.fulfill()
        }
        bridge.onError = { [weak run] error in
            run?.error = error
            run?.finished.fulfill()
        }
        try await bridge.start(configuration(
            environment: environment,
            rate: 48000,
            measurementId: measurementID(0x42)
        ))
        run.macWindow = try window(for: XCTUnwrap(bridge.webView))
        await fulfillment(of: [run.paired], timeout: 10)
        let view = try XCTUnwrap(bridge.webView)
        do {
            _ = try await view.evaluateJavaScript("""
            const frame = document.createElement('iframe');
            frame.srcdoc = '<p>foreign frame</p>';
            document.body.appendChild(frame);
            """)
        } catch {
            // A child-frame navigation is allowed to fail the bridge closed.
        }
        try await Task.sleep(for: .milliseconds(600))
        if let current = bridge.webView {
            let href = try await current.evaluateJavaScript("window.location.href") as? String
            XCTAssertEqual(href, macPageURL.absoluteString)
            XCTAssertNil(run.error)
        } else {
            XCTAssertEqual(run.error, .untrustedNavigation)
        }
    }

    func testCancelDuringStartClosesBridgeAndReceiver() async throws {
        guard let environment = try fixture() else {
            throw XCTSkip("QR fixture environment is not configured")
        }
        let relay = QRFixureURLSession(relayOrigin: environment.relayOrigin, pin: environment.pin)
        try relay.reset(environment)
        let receiver = QRMeasurementReceiver(playback: { _ in })
        let bridge = QRWebKitBridgeController(receiver: receiver)
        let run = QRFixureRun()
        bridge.onPairingLink = { [weak run] url in
            run?.link = url
            run?.paired.fulfill()
        }
        bridge.onResult = { [weak run] result in
            run?.result = result
            run?.finished.fulfill()
        }
        try await bridge.start(configuration(
            environment: environment,
            rate: 48000,
            measurementId: measurementID(0x43)
        ))
        run.macWindow = try window(for: XCTUnwrap(bridge.webView))
        await fulfillment(of: [run.paired], timeout: 10)
        bridge.close()
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertNil(bridge.webView)
        XCTAssertNil(run.result)
        let phase = await receiver.currentPhase
        XCTAssertEqual(phase, .closed)
        run.finished.fulfill()
    }

    func testCSPHashAllowsInlineScript() async throws {
        let js = "window.__cspTest = 1;"
        let base64 = Data(SHA256.hash(data: Data(js.utf8))).base64EncodedString()
        let html = """
        <!doctype html><html><head>
        <meta http-equiv="Content-Security-Policy" content="default-src 'none'; script-src 'sha256-\(base64)'">
        </head><body><script>\(js)</script></body></html>
        """
        let view = WKWebView(frame: .zero, configuration: WKWebViewConfiguration())
        try view.loadHTMLString(html, baseURL: XCTUnwrap(URL(string: "https://csp.test/")))
        try await Task.sleep(for: .milliseconds(500))
        let value = try await view.evaluateJavaScript("window.__cspTest") as? Int
        XCTAssertEqual(value, 1)
    }

    func testMissingBootstrapDoesNotStart() async throws {
        let receiver = QRMeasurementReceiver(playback: { _ in })
        let bridge = QRWebKitBridgeController(receiver: receiver)
        let resource = try QRWebKitPage.loadBundledHTML()
        let html = try QRWebKitPage.prepareHTML(
            resource,
            relayOrigin: XCTUnwrap(URL(string: "https://127.0.0.1:8443"))
        )
        let configuration = QRWebKitBridgeConfiguration(
            trustedURL: macPageURL,
            html: html,
            pairingId: "pairing-local",
            measurementId: "measurement-local",
            expiresAt: Date().addingTimeInterval(10),
            userApproved: true,
            transportConfirmed: true,
            page: nil
        )
        try await bridge.start(configuration)
        try await Task.sleep(for: .milliseconds(800))
        XCTAssertNil(bridge.webView)
        let phase = await receiver.currentPhase
        XCTAssertEqual(phase, .closed)
    }
}
