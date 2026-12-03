import CryptoKit
import Foundation
@testable import SystemEQ_for_Mac
import WebKit
import XCTest

private final class BridgeClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Date

    init(_ value: Date) {
        self.value = value
    }

    var now: Date {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func set(_ date: Date) {
        lock.lock()
        value = date
        lock.unlock()
    }
}

private final class BridgeFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false

    var isSet: Bool {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func set() {
        lock.lock()
        value = true
        lock.unlock()
    }
}

private final class PermissiveFrameNavigation: NSObject, WKNavigationDelegate {
    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
    ) {
        decisionHandler(.allow)
    }

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationResponse: WKNavigationResponse,
        decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void
    ) {
        decisionHandler(.allow)
    }
}

private final class BridgeAnalyzerGate: @unchecked Sendable {
    let release = DispatchSemaphore(value: 0)
    private let enteredFlag = BridgeFlag()
    private let lock = NSLock()
    private var value = 0

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    var entered: Bool {
        enteredFlag.isSet
    }

    func analyze(_ data: Data) throws -> PhoneMicAnalysisResult {
        lock.lock()
        value += 1
        lock.unlock()
        enteredFlag.set()
        release.wait()
        return try PhoneMicRoomAnalyzer.analyzeRecording(data)
    }
}

@MainActor
final class QRWebKitBridgeTests: XCTestCase {
    private let trustedURL = URL(string: "https://systemeq.test/bridge")!
    private let measurementId = "measurement-local"

    private func wav(rate: Int = 48000, amplitude: Double = 0.35) -> Data {
        PhoneMicRoomAnalyzer.encodeWAV(
            samples: PhoneMicRoomAnalyzer.generateTestSignalSamples(sampleRate: rate, amplitude: amplitude),
            sampleRate: rate
        )
    }

    private func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private func html(
        wav: Data,
        measurement: String? = nil,
        sampleRate: Int = 48000,
        sendResult: Bool = true,
        sendRecordingStarted: Bool = true
    ) -> String {
        let measurementValue = measurement ?? measurementId
        let encoded = wav.base64EncodedString()
        let hash = digest(wav)
        let recordingCall = sendRecordingStarted
            ? """
            post('recording-started', {
                measurementId: '\(measurementValue)',
                token: token,
                exp: Date.now() + 500,
                generation: generation
            });
            """
            : ""
        let resultCall = sendResult
            ? "post('result', {measurementId:'\(measurementValue)', sampleRate:\(sampleRate), sha256:'\(hash)', wavBase64:wav});"
            : ""
        return """
        <!doctype html><html><body><script>
        const wav = "\(encoded)";
        function post(type, extra) { window.webkit.messageHandlers.systemeqQR.postMessage(Object.assign({type: type}, extra || {})); }
        window.__systemeqQRBridge = {
            sweepAuthorized: function(token, generation) {
                \(recordingCall)
                \(resultCall)
            }
        };
        window.addEventListener('load', function() {
            setTimeout(function() {
                post('bridge-ready');
                post('phone-ready', {measurementId:'\(measurementValue)', sampleRate:\(sampleRate)});
            }, 50);
        });
        </script></body></html>
        """
    }

    private func configuration(
        html: String,
        approved: Bool = true,
        transport: Bool = true,
        expiresIn: TimeInterval = 10
    ) -> QRWebKitBridgeConfiguration {
        QRWebKitBridgeConfiguration(
            trustedURL: trustedURL,
            html: html,
            pairingId: "pairing-local",
            measurementId: measurementId,
            expiresAt: Date().addingTimeInterval(expiresIn),
            userApproved: approved,
            transportConfirmed: transport,
            page: nil
        )
    }

    private func pageConfiguration(
        relayOrigin: String = "https://127.0.0.1:8443",
        phonePageURL: String = "https://phone.test/measure"
    ) -> QRPageConfiguration {
        guard let originURL = URL(string: relayOrigin),
              let phoneURL = URL(string: phonePageURL) else {
            preconditionFailure("Invalid test URL")
        }
        return QRPageConfiguration(
            relayOrigin: originURL,
            relaySessionId: String(repeating: "a", count: 22),
            macBearer: String(repeating: "b", count: 43),
            phonePageURL: phoneURL,
            phoneBearer: String(repeating: "c", count: 43),
            sampleRate: 48000
        )
    }

    private func confirmRecordingStart(
        _ bridge: QRWebKitBridgeController,
        _ receiver: QRMeasurementReceiver,
        token: String
    ) {
        Task { @MainActor in
            do {
                try await receiver.confirmRecordingStarted(
                    pairingId: "pairing-local",
                    measurementId: measurementId,
                    token: token,
                    deadline: Date().addingTimeInterval(10),
                    transportConfirmed: true
                )
                bridge.recordingStartConfirmed()
            } catch {
                XCTFail("recording start failed: \(error)")
            }
        }
    }

    private func awaitEntered(_ gate: BridgeAnalyzerGate) async {
        for _ in 0..<200 {
            if gate.entered {
                return
            }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTFail("analyzer did not start")
    }

    func testValidLocalPageProducesOneSyntheticResult() async throws {
        let data = wav()
        let receiver = QRMeasurementReceiver()
        let bridge = QRWebKitBridgeController(receiver: receiver)
        let finished = expectation(description: "finished")
        bridge.onResult = { result in
            XCTAssertEqual(result.sampleRate, 48000)
            XCTAssertEqual(result.bandsHz.count, 20)
            finished.fulfill()
        }
        bridge.onError = { error in
            XCTFail("bridge error \(error)")
            finished.fulfill()
        }
        bridge.onRecordingStarted = { token, _ in
            self.confirmRecordingStart(bridge, receiver, token: token)
        }
        try await bridge.start(configuration(html: html(wav: data)))
        await fulfillment(of: [finished], timeout: 10)
        bridge.close()
        XCTAssertNil(bridge.webView)
    }

    func testResultBeforeRecordingStartIsRejected() async throws {
        let data = wav()
        let bridge = QRWebKitBridgeController()
        let failed = expectation(description: "rejected")
        let noResult = expectation(description: "no result")
        noResult.isInverted = true
        bridge.onResult = { _ in noResult.fulfill() }
        bridge.onError = { error in
            XCTAssertEqual(error, .duplicateMessage)
            failed.fulfill()
        }
        try await bridge.start(configuration(
            html: html(wav: data, sendRecordingStarted: false)
        ))
        await fulfillment(of: [failed], timeout: 10)
        await fulfillment(of: [noResult], timeout: 1)
        XCTAssertNil(bridge.webView)
    }

    func testDeniedApprovalDoesNotCreateWebView() async throws {
        let bridge = QRWebKitBridgeController()
        do {
            try await bridge.start(configuration(html: html(wav: wav()), approved: false))
            XCTFail("expected denial")
        } catch let error as QRWebKitBridgeError {
            XCTAssertEqual(error, .receiver(.notApproved))
        }
        XCTAssertNil(bridge.webView)
    }

    func testWrongMeasurementIsRejectedBeforeSweep() async throws {
        let bridge = QRWebKitBridgeController()
        let failed = expectation(description: "rejected")
        bridge.onError = { error in
            XCTAssertEqual(error, .measurementMismatch)
            failed.fulfill()
        }
        try await bridge.start(configuration(html: html(wav: wav(), measurement: "foreign")))
        await fulfillment(of: [failed], timeout: 10)
        XCTAssertNil(bridge.webView)
    }

    func testNavigationAndOriginPolicyRejectsForeignAndChildFrames() throws {
        XCTAssertTrue(QRWebKitBridgePolicy.isTrustedMainFrame(
            url: trustedURL,
            isMainFrame: true,
            trustedURL: trustedURL
        ))
        XCTAssertFalse(QRWebKitBridgePolicy.isTrustedMainFrame(
            url: URL(string: "https://foreign.test/bridge"),
            isMainFrame: true,
            trustedURL: trustedURL
        ))
        XCTAssertFalse(QRWebKitBridgePolicy.isTrustedMainFrame(
            url: trustedURL,
            isMainFrame: false,
            trustedURL: trustedURL
        ))
        XCTAssertFalse(QRWebKitBridgePolicy.isTrustedMainFrame(url: nil, isMainFrame: true, trustedURL: trustedURL))
        XCTAssertTrue(QRWebKitBridgePolicy.isTrustedOrigin(
            protocolName: "https",
            host: "systemeq.test",
            port: 0,
            trustedURL: trustedURL
        ))
        XCTAssertFalse(QRWebKitBridgePolicy.isTrustedOrigin(
            protocolName: "https",
            host: "foreign.test",
            port: 0,
            trustedURL: trustedURL
        ))
        XCTAssertFalse(QRWebKitBridgePolicy.isTrustedOrigin(
            protocolName: "http",
            host: "systemeq.test",
            port: 0,
            trustedURL: trustedURL
        ))
        XCTAssertFalse(QRWebKitBridgePolicy.isTrustedOrigin(
            protocolName: "https",
            host: "systemeq.test",
            port: 444,
            trustedURL: trustedURL
        ))
        let customPortURL = try XCTUnwrap(URL(string: "https://systemeq.test:8443/bridge"))
        XCTAssertTrue(QRWebKitBridgePolicy.isTrustedOrigin(
            protocolName: "https",
            host: "systemeq.test",
            port: 8443,
            trustedURL: customPortURL
        ))
        XCTAssertFalse(QRWebKitBridgePolicy.isTrustedOrigin(
            protocolName: "https",
            host: "systemeq.test",
            port: 0,
            trustedURL: customPortURL
        ))
    }

    func testParserRejectsMalformedOversizeAndForeignPayloads() throws {
        XCTAssertEqual(
            try QRWebKitBridgeMessageParser.parse(["type": "bridge-ready"]),
            .bridgeReady(binding: nil)
        )
        XCTAssertEqual(try QRWebKitBridgeMessageParser.parse(["type": "close"]), .close)
        XCTAssertEqual(try QRWebKitBridgeMessageParser.parse(["type": "transport-lost"]), .transportLost)
        XCTAssertEqual(
            try QRWebKitBridgeMessageParser.parse([
                "type": "phone-ready",
                "measurementId": measurementId,
                "sampleRate": 48000
            ]),
            .phoneReady(measurementId: measurementId, sampleRate: 48000)
        )
        XCTAssertThrowsError(try QRWebKitBridgeMessageParser.parse("bad")) { error in
            XCTAssertEqual(error as? QRWebKitBridgeError, .invalidMessage)
        }
        XCTAssertThrowsError(try QRWebKitBridgeMessageParser.parse([
            "type": "phone-ready",
            "measurementId": measurementId,
            "sampleRate": true
        ])) { error in
            XCTAssertEqual(error as? QRWebKitBridgeError, .invalidMessage)
        }
        XCTAssertThrowsError(try QRWebKitBridgeMessageParser.parse([
            "type": "result",
            "measurementId": measurementId,
            "sampleRate": 48000,
            "sha256": "bad",
            "wavBase64": "AAAA"
        ])) { error in
            XCTAssertEqual(error as? QRWebKitBridgeError, .invalidMessage)
        }
        let oversize = String(repeating: "A", count: QRWebKitBridgeMessageParser.maxBase64Length + 1)
        XCTAssertThrowsError(try QRWebKitBridgeMessageParser.parse([
            "type": "result",
            "measurementId": measurementId,
            "sampleRate": 48000,
            "sha256": String(repeating: "a", count: 64),
            "wavBase64": oversize
        ])) { error in
            XCTAssertEqual(error as? QRWebKitBridgeError, .messageTooLarge)
        }
        XCTAssertThrowsError(try QRWebKitBridgeMessageParser.parse([
            "type": "result",
            "measurementId": measurementId,
            "sampleRate": 48000,
            "sha256": String(repeating: "a", count: 64),
            "wavBase64": "!!!!"
        ])) { error in
            XCTAssertEqual(error as? QRWebKitBridgeError, .invalidMessage)
        }
    }

    func testNativeTransportLossClosesBridgeWithoutResult() async throws {
        let bridge = QRWebKitBridgeController()
        let lost = expectation(description: "transport lost")
        let noResult = expectation(description: "no result")
        noResult.isInverted = true
        bridge.onResult = { _ in noResult.fulfill() }
        bridge.onError = { error in
            XCTAssertEqual(error, .transportLost)
            lost.fulfill()
        }
        try await bridge.start(configuration(html: html(wav: wav(), sendResult: false)))
        try await Task.sleep(nanoseconds: 200_000_000)
        bridge.setTransportConfirmed(false)
        await fulfillment(of: [lost], timeout: 2)
        await fulfillment(of: [noResult], timeout: 1)
        XCTAssertNil(bridge.webView)
    }

    func testCloseDuringAnalysisDoesNotPublish() async throws {
        let data = wav()
        let gate = BridgeAnalyzerGate()
        let receiver = QRMeasurementReceiver(analyzer: { try gate.analyze($0) })
        let bridge = QRWebKitBridgeController(receiver: receiver)
        let noResult = expectation(description: "no result")
        noResult.isInverted = true
        bridge.onResult = { _ in noResult.fulfill() }
        bridge.onError = { _ in }
        bridge.onRecordingStarted = { token, _ in
            self.confirmRecordingStart(bridge, receiver, token: token)
        }
        try await bridge.start(configuration(html: html(wav: data)))
        await awaitEntered(gate)
        bridge.close()
        gate.release.signal()
        await fulfillment(of: [noResult], timeout: 1)
        XCTAssertNil(bridge.webView)
    }

    func testExpiryDuringAnalysisDoesNotPublish() async throws {
        let data = wav()
        let gate = BridgeAnalyzerGate()
        let receiver = QRMeasurementReceiver(analyzer: { try gate.analyze($0) })
        let bridge = QRWebKitBridgeController(receiver: receiver)
        let expired = expectation(description: "expired")
        let noResult = expectation(description: "no result")
        noResult.isInverted = true
        bridge.onResult = { _ in noResult.fulfill() }
        bridge.onError = { error in
            XCTAssertEqual(error, .expired)
            expired.fulfill()
        }
        bridge.onRecordingStarted = { token, _ in
            self.confirmRecordingStart(bridge, receiver, token: token)
        }
        try await bridge.start(configuration(html: html(wav: data), expiresIn: 1.5))
        await awaitEntered(gate)
        await fulfillment(of: [expired], timeout: 3)
        gate.release.signal()
        await fulfillment(of: [noResult], timeout: 1)
        XCTAssertNil(bridge.webView)
    }

    func testCloseWhileStartingCannotOpenWebView() async throws {
        let entered = BridgeFlag()
        let release = DispatchSemaphore(value: 0)
        let receiver = QRMeasurementReceiver(clock: {
            entered.set()
            _ = release.wait(timeout: .now() + 5)
            return Date()
        })
        let bridge = QRWebKitBridgeController(receiver: receiver)
        defer { bridge.close() }
        let config = configuration(html: "<!doctype html><title>Local bridge</title>")
        let start = Task { try await bridge.start(config) }
        for _ in 0..<200 where !entered.isSet {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(entered.isSet)
        bridge.close()
        release.signal()
        do {
            try await start.value
            XCTFail("closed startup succeeded")
        } catch let error as QRWebKitBridgeError {
            XCTAssertEqual(error, .closed)
        }
        XCTAssertNil(bridge.webView)
    }

    func testReplacementWaitsForPendingStartCleanup() async throws {
        let entered = BridgeFlag()
        let release = DispatchSemaphore(value: 0)
        let receiver = QRMeasurementReceiver(clock: {
            if !entered.isSet {
                entered.set()
                _ = release.wait(timeout: .now() + 5)
            }
            return Date()
        })
        let bridge = QRWebKitBridgeController(receiver: receiver)
        defer { bridge.close() }
        let first = configuration(html: "<!doctype html><title>First</title>")
        let replacement = QRWebKitBridgeConfiguration(
            trustedURL: trustedURL,
            html: "<!doctype html><title>Replacement</title>",
            pairingId: "replacement",
            measurementId: "replacement-measurement",
            expiresAt: Date().addingTimeInterval(10),
            userApproved: true,
            transportConfirmed: false
        )
        let firstStart = Task { try await bridge.start(first) }
        for _ in 0..<200 where !entered.isSet {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(entered.isSet)
        let secondScheduled = BridgeFlag()
        let secondStart = Task {
            secondScheduled.set()
            try await bridge.start(replacement)
        }
        for _ in 0..<200 where !secondScheduled.isSet {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(secondScheduled.isSet)
        XCTAssertNil(bridge.webView)
        release.signal()
        try await secondStart.value
        do {
            try await firstStart.value
            XCTFail("replaced startup succeeded")
        } catch let error as QRWebKitBridgeError {
            XCTAssertEqual(error, .closed)
        }
        let currentSession = await receiver.currentSession
        XCTAssertEqual(currentSession?.pairingId, replacement.pairingId)
        XCTAssertNotNil(bridge.webView)
    }

    func testLateDelegateCallbacksFromOldWebViewDoNotCloseReplacement() async throws {
        let bridge = QRWebKitBridgeController()
        defer { bridge.close() }
        let config = configuration(html: "<!doctype html><title>Local bridge</title>")
        try await bridge.start(config)
        let oldView = try XCTUnwrap(bridge.webView)
        try await bridge.start(config)
        let currentView = try XCTUnwrap(bridge.webView)
        XCTAssertFalse(oldView === currentView)
        bridge.webViewWebContentProcessDidTerminate(oldView)
        XCTAssertTrue(bridge.webView === currentView)
    }

    func testWebKitHandlerDoesNotRetainBridgeOwner() async throws {
        var bridge: QRWebKitBridgeController? = QRWebKitBridgeController()
        weak var owner = bridge
        try await bridge?.start(configuration(html: "<!doctype html><title>Local bridge</title>"))
        let view = try XCTUnwrap(bridge?.webView)
        bridge = nil
        XCTAssertNil(owner)
        withExtendedLifetime(view) {}
        owner?.close()
    }

    func testReplacementDuringAnalysisDoesNotPublishOldResult() async throws {
        let data = wav()
        let gate = BridgeAnalyzerGate()
        let receiver = QRMeasurementReceiver(analyzer: { try gate.analyze($0) })
        let bridge = QRWebKitBridgeController(receiver: receiver)
        let noResult = expectation(description: "no old result")
        noResult.isInverted = true
        bridge.onResult = { _ in noResult.fulfill() }
        bridge.onError = { _ in }
        bridge.onRecordingStarted = { token, _ in
            self.confirmRecordingStart(bridge, receiver, token: token)
        }
        try await bridge.start(configuration(html: html(wav: data)))
        await awaitEntered(gate)
        try await bridge.start(configuration(html: html(wav: data, sendResult: false)))
        gate.release.signal()
        await fulfillment(of: [noResult], timeout: 1)
        XCTAssertNotNil(bridge.webView)
        bridge.close()
        XCTAssertNil(bridge.webView)
    }

    func testBundledPageResourceIsVerifiedAndCSPPrepared() throws {
        let resource = try QRWebKitPage.loadBundledHTML()
        XCTAssertTrue(resource.contains("default-src 'none'"))
        XCTAssertTrue(resource.contains("script-src 'sha256-"))
        XCTAssertTrue(resource.contains("connect-src \(QRWebKitPage.relayOriginPlaceholder)"))
        XCTAssertTrue(resource.contains("frame-src 'none'"))
        XCTAssertTrue(resource.contains("object-src 'none'"))
        XCTAssertTrue(resource.contains("base-uri 'none'"))
        XCTAssertTrue(resource.contains("form-action 'none'"))
        XCTAssertEqual(
            try QRWebKitPage.canonicalOrigin(XCTUnwrap(URL(string: "https://Relay.Example:443"))),
            "https://relay.example"
        )
        XCTAssertEqual(
            try QRWebKitPage.canonicalOrigin(XCTUnwrap(URL(string: "https://Relay.Example:8443"))),
            "https://relay.example:8443"
        )
        let relay = try XCTUnwrap(URL(string: "https://127.0.0.1:8443"))
        let prepared = try QRWebKitPage.prepareHTML(resource, relayOrigin: relay)
        XCTAssertFalse(prepared.contains(QRWebKitPage.relayOriginPlaceholder))
        XCTAssertTrue(prepared.contains("connect-src https://127.0.0.1:8443"))
        let withoutPlaceholder = resource.replacingOccurrences(
            of: QRWebKitPage.relayOriginPlaceholder,
            with: "https://foreign.test"
        )
        XCTAssertThrowsError(try QRWebKitPage.prepareHTML(withoutPlaceholder, relayOrigin: relay)) { error in
            XCTAssertEqual(error as? QRWebKitBridgeError, .invalidConfiguration)
        }
    }

    func testPageConfigRejectsInlineOverrideAndInvalidTokens() async throws {
        let bridge = QRWebKitBridgeController()
        let relay = try XCTUnwrap(URL(string: "https://127.0.0.1:8443"))
        let phonePage = try XCTUnwrap(URL(string: "https://phone.test/measure"))
        let validPage = QRPageConfiguration(
            relayOrigin: relay,
            relaySessionId: String(repeating: "a", count: 22),
            macBearer: String(repeating: "b", count: 43),
            phonePageURL: phonePage,
            phoneBearer: String(repeating: "c", count: 43)
        )
        let inline = QRWebKitBridgeConfiguration(
            trustedURL: trustedURL,
            html: "<!doctype html><title>override</title>",
            pairingId: String(repeating: "p", count: 22),
            measurementId: String(repeating: "m", count: 22),
            expiresAt: Date().addingTimeInterval(10),
            userApproved: true,
            transportConfirmed: false,
            page: validPage
        )
        do {
            try await bridge.start(inline)
            XCTFail("inline page override was accepted")
        } catch let error as QRWebKitBridgeError {
            XCTAssertEqual(error, .invalidConfiguration)
        }
        XCTAssertNil(bridge.webView)

        let badToken = QRWebKitBridgeConfiguration(
            trustedURL: trustedURL,
            html: "",
            pairingId: "short",
            measurementId: String(repeating: "m", count: 22),
            expiresAt: Date().addingTimeInterval(10),
            userApproved: true,
            transportConfirmed: false,
            page: validPage
        )
        do {
            try await bridge.start(badToken)
            XCTFail("short pairing id was accepted")
        } catch let error as QRWebKitBridgeError {
            XCTAssertEqual(error, .invalidConfiguration)
        }
        XCTAssertNil(bridge.webView)
    }

    func testParserBindsBridgeReadyAndTransportEvidence() throws {
        let binding = QRPageSessionBinding(
            pairingId: "pairing",
            measurementId: "measurement",
            generation: 7,
            expiresAt: 1_800_000_000_000
        )
        XCTAssertEqual(
            try QRWebKitBridgeMessageParser.parse([
                "type": "bridge-ready",
                "pairingId": "pairing",
                "measurementId": "measurement",
                "generation": 7,
                "expiresAt": 1_800_000_000_000
            ]),
            .bridgeReady(binding: binding)
        )
        XCTAssertThrowsError(try QRWebKitBridgeMessageParser.parse([
            "type": "bridge-ready",
            "pairingId": "pairing",
            "measurementId": "measurement",
            "generation": 7
        ])) { error in
            XCTAssertEqual(error as? QRWebKitBridgeError, .invalidMessage)
        }

        let transport: [String: Any] = [
            "type": "transport-ready",
            "measurementId": "measurement",
            "generation": 7,
            "pair": [
                "id": "pair-1",
                "state": "succeeded",
                "nominated": true,
                "protocol": "udp",
                "localType": "host",
                "remoteType": "host"
            ],
            "selection": [
                "source": "transport-selected-id",
                "dtlsState": "connected",
                "selectedCandidatePairId": "pair-1",
                "selectedTransportCount": 1,
                "transportCount": 1
            ],
            "relayCandidates": 0
        ]
        guard case let .transportReady(evidence) = try QRWebKitBridgeMessageParser.parse(transport) else {
            XCTFail("transport evidence was not parsed")
            return
        }
        XCTAssertEqual(evidence.pairId, "pair-1")
        XCTAssertEqual(evidence.localType, "host")
        XCTAssertEqual(evidence.relayCandidates, 0)

        var relayed = transport
        relayed["relayCandidates"] = 1
        XCTAssertThrowsError(try QRWebKitBridgeMessageParser.parse(relayed))

        var failed = transport
        failed["pair"] = [
            "id": "pair-1",
            "state": "failed",
            "nominated": true,
            "protocol": "udp",
            "localType": "host",
            "remoteType": "host"
        ]
        XCTAssertThrowsError(try QRWebKitBridgeMessageParser.parse(failed))

        var doubleTransport = transport
        doubleTransport["selection"] = [
            "source": "transport-selected-id",
            "dtlsState": "connected",
            "selectedCandidatePairId": "pair-1",
            "selectedTransportCount": 2,
            "transportCount": 2
        ]
        XCTAssertThrowsError(try QRWebKitBridgeMessageParser.parse(doubleTransport))
    }

    func testPageConfigRejectsPreconfirmedTransport() async throws {
        let bridge = QRWebKitBridgeController()
        let page = pageConfiguration()
        let configuration = QRWebKitBridgeConfiguration(
            trustedURL: trustedURL,
            html: "",
            pairingId: String(repeating: "p", count: 22),
            measurementId: String(repeating: "m", count: 22),
            expiresAt: Date().addingTimeInterval(10),
            userApproved: true,
            transportConfirmed: true,
            page: page
        )
        do {
            try await bridge.start(configuration)
            XCTFail("preconfirmed page transport was accepted")
        } catch let error as QRWebKitBridgeError {
            XCTAssertEqual(error, .invalidConfiguration)
        }
        XCTAssertNil(bridge.webView)
    }

    func testChildFrameMessageClosesBridge() async throws {
        let bridge = QRWebKitBridgeController()
        let rejected = expectation(description: "child frame rejected")
        bridge.onError = { error in
            XCTAssertEqual(error, .untrustedMessage)
            rejected.fulfill()
        }
        try await bridge.start(configuration(html: "<!doctype html><title>Child frame guard</title>"))
        let view = try XCTUnwrap(bridge.webView)
        let permissive = PermissiveFrameNavigation()
        view.navigationDelegate = permissive
        do {
            _ = try await view.evaluateJavaScript("""
            const frame = document.createElement('iframe');
            document.body.appendChild(frame);
            frame.contentWindow.webkit.messageHandlers.systemeqQR.postMessage({type:"close"});
            """)
        } catch {
            // WebKit can reject the evaluation while the child frame is transitioning.
        }
        await fulfillment(of: [rejected], timeout: 10)
        XCTAssertNil(bridge.webView)
        withExtendedLifetime(permissive) {}
    }

    func testParserAcceptsFixtureBindingBody() throws {
        XCTAssertNoThrow(try QRWebKitBridgeMessageParser.parse([
            "type": "bridge-ready",
            "expiresAt": 1_796_292_728_626,
            "generation": 1,
            "measurementId": "Q0NDQ0NDQ0NDQ0NDQ0NDQA",
            "pairingId": "pppppppppppppppppppppp"
        ]))
    }

    func testParserAcceptsRecordingStartedAndRejectsBadTokenOrShape() throws {
        let valid: [String: Any] = [
            "type": "recording-started",
            "measurementId": "Q0NDQ0NDQ0NDQ0NDQ0NDQA",
            "token": String(repeating: "a", count: 22),
            "exp": 1_800_000_000_000,
            "generation": 3
        ]
        guard case let .recordingStarted(started) = try QRWebKitBridgeMessageParser.parse(valid) else {
            return XCTFail("expected recording-started")
        }
        XCTAssertEqual(started.measurementId, "Q0NDQ0NDQ0NDQ0NDQ0NDQA")
        XCTAssertEqual(started.token, String(repeating: "a", count: 22))
        XCTAssertEqual(started.expiresAt, 1_800_000_000_000)
        XCTAssertEqual(started.generation, 3)

        for mutation in [
            ["token": "short"],
            ["token": String(repeating: "!", count: 22)],
            ["exp": 0],
            ["generation": 0],
        ] {
            var invalid = valid
            invalid.merge(mutation) { _, new in new }
            XCTAssertThrowsError(try QRWebKitBridgeMessageParser.parse(invalid))
        }
        var extra = valid
        extra["extra"] = true
        XCTAssertThrowsError(try QRWebKitBridgeMessageParser.parse(extra))
    }

    func testParserValidatesPairingLinkAndPageError() throws {
        XCTAssertEqual(
            try QRWebKitBridgeMessageParser.parse([
                "type": "pairing-ready",
                "qrLink": "https://phone.test/measure?role=phone#s3q1.abc.123",
                "expiresAt": 1_800_000_000_000,
                "generation": 7
            ]),
            .pairingReady(
                qrLink: "https://phone.test/measure?role=phone#s3q1.abc.123",
                expiresAt: 1_800_000_000_000,
                generation: 7
            )
        )
        XCTAssertEqual(
            try QRWebKitBridgeMessageParser.parse([
                "type": "page-error",
                "code": "pair-not-direct",
                "generation": 7
            ]),
            .pageError(code: "pair-not-direct", generation: 7)
        )
        XCTAssertThrowsError(try QRWebKitBridgeMessageParser.parse([
            "type": "page-error",
            "code": "Bad Code",
            "generation": 7
        ]))
        XCTAssertThrowsError(try QRWebKitBridgeMessageParser.parse([
            "type": "pairing-ready",
            "qrLink": "",
            "expiresAt": 1_800_000_000_000,
            "generation": 7
        ]))
    }

    func testTransportConfirmationDuringStartIsRetained() async throws {
        let entered = BridgeFlag()
        let release = DispatchSemaphore(value: 0)
        let receiver = QRMeasurementReceiver(clock: {
            if !entered.isSet {
                entered.set()
                _ = release.wait(timeout: .now() + 5)
            }
            return Date()
        })
        let bridge = QRWebKitBridgeController(receiver: receiver)
        defer { bridge.close() }
        let finished = expectation(description: "result")
        bridge.onResult = { result in
            XCTAssertEqual(result.sampleRate, 48000)
            finished.fulfill()
        }
        bridge.onError = { error in
            XCTFail("bridge error \(error)")
            finished.fulfill()
        }
        bridge.onRecordingStarted = { token, _ in
            self.confirmRecordingStart(bridge, receiver, token: token)
        }
        let start = Task {
            try await bridge.start(configuration(html: html(wav: wav()), transport: false))
        }
        for _ in 0..<200 where !entered.isSet {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(entered.isSet)
        bridge.setTransportConfirmed(true)
        release.signal()
        try await start.value
        await fulfillment(of: [finished], timeout: 10)
    }

    func testTransportConfirmationFromReplacedStartIsDiscarded() async throws {
        let entered = BridgeFlag()
        let release = DispatchSemaphore(value: 0)
        let receiver = QRMeasurementReceiver(clock: {
            if !entered.isSet {
                entered.set()
                _ = release.wait(timeout: .now() + 5)
            }
            return Date()
        })
        let bridge = QRWebKitBridgeController(receiver: receiver)
        defer { bridge.close() }
        let first = Task {
            try await bridge.start(configuration(html: html(wav: wav()), transport: false))
        }
        for _ in 0..<200 where !entered.isSet {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(entered.isSet)
        bridge.setTransportConfirmed(true)
        bridge.close()
        release.signal()
        do {
            try await first.value
            XCTFail("closed startup succeeded")
        } catch let error as QRWebKitBridgeError {
            XCTAssertEqual(error, .closed)
        }
        let noResult = expectation(description: "no leaked result")
        noResult.isInverted = true
        bridge.onResult = { _ in noResult.fulfill() }
        bridge.onError = { error in
            XCTFail("replacement error \(error)")
        }
        let replacement = QRWebKitBridgeConfiguration(
            trustedURL: trustedURL,
            html: html(wav: wav(), measurement: "replacement-measurement"),
            pairingId: "replacement",
            measurementId: "replacement-measurement",
            expiresAt: Date().addingTimeInterval(10),
            userApproved: true,
            transportConfirmed: false,
            page: nil
        )
        try await bridge.start(replacement)
        await fulfillment(of: [noResult], timeout: 1)
        XCTAssertNotNil(bridge.webView)
    }
}
