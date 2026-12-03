import AppKit
import CoreImage
import CryptoKit
import Foundation
import Security
import UniformTypeIdentifiers
import WebKit

@main
enum QRPilotConnectApp {
    @MainActor
    static func main() {
        let application = NSApplication.shared
        let delegate = AppDelegate()
        application.delegate = delegate
        let selfTesting = CommandLine.arguments.contains { $0.hasPrefix("--selftest") }
        application.setActivationPolicy(selfTesting ? .accessory : .regular)
        application.run()
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private var window: NSWindow?
    private var controller: QRPilotConnectionController?
    private var phoneWindow: NSWindow?
    private var phoneView: WKWebView?
    private var phoneNavigation: PilotPhoneNavigation?
    private var statusLabel: NSTextField?
    private var pairLabel: NSTextField?
    private var qrView: NSImageView?
    private var openButton: NSButton?
    private var stopButton: NSButton?
    private var exportButton: NSButton?
    private var configURL: URL?
    private var approvedOrigin: URL?
    private var configurationError: String?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let arguments = CommandLine.arguments
        if arguments.contains("--selftest") || arguments.contains("--selftest-expiry") || arguments
            .contains("--selftest-refuse") {
            Task { @MainActor in
                await runSelfTest(arguments: arguments)
            }
            return
        }
        parseConfiguration(arguments: arguments)
        buildWindow()
        if let configURL, let approvedOrigin {
            let controller = QRPilotConnectionController(configURL: configURL, approvedOrigin: approvedOrigin)
            controller.onStateChange = { [weak self] state in
                self?.render(state)
            }
            self.controller = controller
            render(.idle)
        } else {
            render(.failed(configurationError ?? "Pilot configuration is missing."))
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let controller, controller.isActive else {
            return .terminateNow
        }
        Task { @MainActor in
            await controller.stop()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    func windowWillClose(_ notification: Notification) {
        Task { @MainActor [weak self] in
            await self?.controller?.stop()
        }
    }

    private func parseConfiguration(arguments: [String]) {
        let defaultConfig = QRCalibrationPilotSessionSource.defaultConfigURL
        configURL = value("--config", in: arguments).map { URL(fileURLWithPath: $0) } ?? defaultConfig
        if let origin = value("--approved-origin", in: arguments),
           let url = URL(string: origin),
           url.scheme?.lowercased() == "https",
           url.host != nil {
            approvedOrigin = url
        }
        if configURL == nil {
            configurationError = "Pilot session file is not configured."
        } else if approvedOrigin == nil {
            configurationError = "Approved HTTPS origin is not configured."
        }
    }

    private func buildWindow() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 620, height: 560),
            styleMask: [.titled, .closable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        window.title = "SystemEQ QR Connection Pilot"
        window.delegate = self
        window.center()
        let content = NSView()
        window.contentView = content

        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 12
        stack.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 24),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -24),
            stack.topAnchor.constraint(equalTo: content.topAnchor, constant: 24),
            stack.bottomAnchor.constraint(lessThanOrEqualTo: content.bottomAnchor, constant: -24),
        ])

        let title = NSTextField(labelWithString: "SystemEQ QR Connection Pilot")
        title.font = .boldSystemFont(ofSize: 20)
        stack.addArrangedSubview(title)

        let description = NSTextField(wrappingLabelWithString:
            "Connection check only. It shows a QR, reports the authenticated DataChannel and never requests the microphone, plays sound, records WAV or runs a measurement. Network confirmation is separate and is not required for the connection status."
        )
        description.textColor = .secondaryLabelColor
        description.maximumNumberOfLines = 5
        stack.addArrangedSubview(description)
        description.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

        let qrView = NSImageView()
        qrView.imageScaling = .scaleProportionallyUpOrDown
        qrView.translatesAutoresizingMaskIntoConstraints = false
        qrView.widthAnchor.constraint(equalToConstant: 180).isActive = true
        qrView.heightAnchor.constraint(equalToConstant: 180).isActive = true
        stack.addArrangedSubview(qrView)
        self.qrView = qrView

        let status = NSTextField(labelWithString: "Idle")
        status.font = .systemFont(ofSize: 15, weight: .semibold)
        stack.addArrangedSubview(status)
        statusLabel = status

        let pair = NSTextField(wrappingLabelWithString: "Network unconfirmed")
        pair.textColor = .secondaryLabelColor
        pair.maximumNumberOfLines = 3
        stack.addArrangedSubview(pair)
        pair.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        pairLabel = pair

        let buttons = NSStackView()
        buttons.orientation = .horizontal
        buttons.spacing = 10
        let open = NSButton(title: "Open pilot", target: self, action: #selector(openPilot))
        open.bezelStyle = .rounded
        let stop = NSButton(title: "Stop", target: self, action: #selector(stopPilot))
        stop.bezelStyle = .rounded
        let export = NSButton(title: "Export report…", target: self, action: #selector(exportReport))
        export.bezelStyle = .rounded
        buttons.addArrangedSubview(open)
        buttons.addArrangedSubview(stop)
        buttons.addArrangedSubview(export)
        stack.addArrangedSubview(buttons)
        openButton = open
        stopButton = stop
        exportButton = export

        window.makeKeyAndOrderFront(nil)
        self.window = window
        open.isEnabled = controller != nil
        stop.isEnabled = false
        export.isEnabled = false
    }

    private func render(_ state: QRPilotConnectionController.State) {
        guard let statusLabel, let pairLabel, let qrView else {
            return
        }
        switch state {
        case .idle:
            statusLabel.stringValue = "Idle — open the pilot explicitly."
            pairLabel.stringValue = "No session started."
            qrView.image = nil
            openButton?.isEnabled = controller != nil
            stopButton?.isEnabled = false
            exportButton?.isEnabled = false
        case .opening:
            statusLabel.stringValue = "Opening pilot…"
            pairLabel.stringValue = "Reading the one-time session file."
            qrView.image = nil
            openButton?.isEnabled = false
            stopButton?.isEnabled = true
        case let .waitingForPhone(url):
            statusLabel.stringValue = "Scan this QR with the phone."
            pairLabel.stringValue = "Phone entry: /stage3a/peer.html · network unconfirmed"
            qrView.image = makeQRImage(url.absoluteString)
            openButton?.isEnabled = false
            stopButton?.isEnabled = true
        case let .connected(pair):
            statusLabel.stringValue = "Phone connected — measurement disabled."
            pairLabel.stringValue = "Pair \(pair.pairId) · \(pair.localType)/\(pair.remoteType) · ports \(pair.localPort)/\(pair.remotePort) · LAN not confirmed."
            qrView.image = nil
            openButton?.isEnabled = false
            stopButton?.isEnabled = true
            exportButton?.isEnabled = true
        case let .failed(message):
            statusLabel.stringValue = "Pilot refused or failed."
            pairLabel.stringValue = message + " · no measurement or sound was started."
            qrView.image = nil
            openButton?.isEnabled = controller != nil
            stopButton?.isEnabled = false
            exportButton?.isEnabled = controller != nil
        case .closing:
            statusLabel.stringValue = "Closing pilot…"
            pairLabel.stringValue = "Closing the relay session."
            qrView.image = nil
            openButton?.isEnabled = false
            stopButton?.isEnabled = false
            exportButton?.isEnabled = false
        case .stopped:
            statusLabel.stringValue = "Pilot stopped."
            pairLabel.stringValue = controller?.lastCloseOutcome?.logDescription ?? "No relay session."
            qrView.image = nil
            openButton?.isEnabled = controller != nil
            stopButton?.isEnabled = false
            exportButton?.isEnabled = true
        }
    }

    @objc
    private func openPilot() {
        guard let controller else {
            render(.failed(configurationError ?? "Pilot configuration is missing."))
            return
        }
        Task { @MainActor in
            await controller.start()
        }
    }

    @objc
    private func stopPilot() {
        Task { @MainActor [weak self] in
            await self?.controller?.stop()
        }
    }

    @objc
    private func exportReport() {
        guard let controller, let window else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = "systemeq-qr-connection-report.json"
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            do {
                let data = try JSONSerialization.data(
                    withJSONObject: controller.exportReport(),
                    options: [.prettyPrinted, .sortedKeys]
                )
                try data.write(to: url, options: .atomic)
            } catch {
                self?.pairLabel?.stringValue = "Could not write report: \(error.localizedDescription)"
            }
        }
    }

    private func makeQRImage(_ text: String) -> NSImage? {
        guard let data = text.data(using: .utf8),
              let filter = CIFilter(name: "CIQRCodeGenerator") else {
            return nil
        }
        filter.setValue(data, forKey: "inputMessage")
        filter.setValue("M", forKey: "inputCorrectionLevel")
        guard let output = filter.outputImage?.transformed(by: CGAffineTransform(scaleX: 8, y: 8)) else {
            return nil
        }
        let representation = NSCIImageRep(ciImage: output)
        let image = NSImage(size: representation.size)
        image.addRepresentation(representation)
        return image
    }

    // MARK: - Self-test

    private func runSelfTest(arguments: [String]) async {
        let mode = arguments.contains("--selftest-expiry")
            ? "expiry"
            : arguments.contains("--selftest-refuse") ? "refuse" : "success"
        guard let config = value("--config", in: arguments),
              let originValue = value("--approved-origin", in: arguments),
              let origin = URL(string: originValue),
              origin.scheme == "https", origin.host == "127.0.0.1", origin.port != nil,
              let reportPath = value("--report", in: arguments) else {
            try? writeSelfTest(report: ["status": "fail", "error": "self-test arguments missing"], path: nil)
            exit(2)
        }
        let configURL = URL(fileURLWithPath: config)
        var report: [String: Any] = ["mode": mode, "networkConfirmed": false]
        let controller = QRPilotConnectionController(configURL: configURL, approvedOrigin: origin)
        do {
            if mode == "refuse" {
                await controller.start()
                try await Task.sleep(nanoseconds: 300_000_000)
                report["state"] = stateName(controller.state)
                report["error"] = controller.lastError ?? ""
                report["networkAttempted"] = controller.isActive
                report["status"] = controller.state.isFailed ? "pass" : "fail"
                try writeSelfTest(report: report, path: URL(fileURLWithPath: reportPath))
                exit(report["status"] as? String == "pass" ? 0 : 1)
            }
            if mode == "expiry" {
                await controller.start()
                let failed = await waitForFailure(controller, timeout: 6)
                report["state"] = stateName(controller.state)
                report["failedByExpiry"] = failed
                report["expiryError"] = controller.lastError ?? "missing"
                report["sessionFileConsumed"] = !FileManager.default.fileExists(atPath: configURL.path)
                report["closeOutcome"] = controller.lastCloseOutcome?.logDescription ?? "missing"
                report["status"] = failed && controller.lastError == "expired" &&
                    (report["sessionFileConsumed"] as? Bool == true) ? "pass" : "fail"
                await controller.stop()
                try writeSelfTest(report: report, path: URL(fileURLWithPath: reportPath))
                exit(report["status"] as? String == "pass" ? 0 : 1)
            }

            await controller.start()
            guard let qrLink = await waitForQR(controller, timeout: 10) else {
                throw SelfTestError("no QR link")
            }
            let phone = makePhoneView(approvedOrigin: origin, pin: controller.relayCertificateSHA256)
            phone.load(URLRequest(url: qrLink))
            guard let phoneState = await waitForPhoneConnection(phone, controller: controller, timeout: 30) else {
                throw SelfTestError("phone did not connect")
            }
            try await Task.sleep(nanoseconds: 700_000_000)
            let finalPhoneState = await phoneStateSnapshot(phone)
            let pair = controller.connectedPair
            report["phone"] = finalPhoneState ?? phoneState
            report["pair"] = pair.map {
                [
                    "pairId": $0.pairId,
                    "localType": $0.localType,
                    "remoteType": $0.remoteType,
                    "localPort": $0.localPort,
                    "remotePort": $0.remotePort,
                    "directPair": $0.directPair,
                ] as [String: Any]
            } ?? [:]
            report["connected"] = pair != nil
            report["micRequested"] = finalPhoneState?["micRequested"] as? Bool ?? true
            report["captureStarted"] = finalPhoneState?["captureStarted"] as? Bool ?? true
            report["audioPlayed"] = finalPhoneState?["audioPlayed"] as? Bool ?? true
            report["phoneButtons"] = finalPhoneState?["buttons"] as? Int ?? -1
            await controller.stop()
            report["closeOutcome"] = controller.lastCloseOutcome?.logDescription ?? "missing"
            let relayClosed = controller.lastCloseOutcome?.isFailure == false
            report["sessionFileConsumed"] = !FileManager.default.fileExists(atPath: configURL.path)
            await controller.start()
            try await Task.sleep(nanoseconds: 500_000_000)
            report["reuseState"] = stateName(controller.state)
            report["reuseRefused"] = controller.state.isFailed
            await controller.stop()
            let pass = report["connected"] as? Bool == true &&
                report["micRequested"] as? Bool == false &&
                report["captureStarted"] as? Bool == false &&
                report["audioPlayed"] as? Bool == false &&
                (report["phoneButtons"] as? Int ?? -1) == 0 &&
                report["sessionFileConsumed"] as? Bool == true &&
                report["reuseRefused"] as? Bool == true &&
                relayClosed
            report["status"] = pass ? "pass" : "fail"
            try writeSelfTest(report: report, path: URL(fileURLWithPath: reportPath))
            phoneWindow?.orderOut(nil)
            phoneView = nil
            exit(pass ? 0 : 1)
        } catch {
            report["macEvents"] = await controller.phaseEvents()
            await controller.stop()
            report["controllerError"] = controller.lastError ?? ""
            if let phoneView {
                report["phone"] = await phoneStateSnapshot(phoneView)
            }
            report["error"] = String(describing: error)
            report["status"] = "fail"
            try? writeSelfTest(report: report, path: URL(fileURLWithPath: reportPath))
            exit(1)
        }
    }

    private func waitForQR(_ controller: QRPilotConnectionController, timeout: TimeInterval) async -> URL? {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if case let .waitingForPhone(url) = controller.state {
                return url
            }
            if case .failed = controller.state {
                return nil
            }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return nil
    }

    private func waitForFailure(_ controller: QRPilotConnectionController, timeout: TimeInterval) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if case .failed = controller.state {
                return true
            }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return false
    }

    private func waitForPhoneConnection(
        _ view: WKWebView,
        controller: QRPilotConnectionController,
        timeout: TimeInterval
    ) async -> [String: Any]? {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if case .failed = controller.state {
                return nil
            }
            if let state = await phoneStateSnapshot(view),
               state["connected"] as? Bool == true {
                return state
            }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        return nil
    }

    private func phoneStateSnapshot(_ view: WKWebView) async -> [String: Any]? {
        guard let value = try? await view.callAsyncJavaScript(
            """
            const state = window.__pilotState || null;
            return state ? {
              status: state.status || "",
              connected: state.connected === true,
              micRequested: state.micRequested === true,
              captureStarted: state.captureStarted === true,
              audioPlayed: state.audioPlayed === true,
              error: state.error || null,
              step: state.step || null,
              buttons: document.querySelectorAll("button").length
            } : null;
            """,
            arguments: [:],
            in: nil,
            contentWorld: .page
        ) as? [String: Any] else {
            return nil
        }
        return value
    }

    private func makePhoneView(approvedOrigin: URL, pin: String?) -> WKWebView {
        phoneWindow?.orderOut(nil)
        phoneView?.stopLoading()
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let view = WKWebView(frame: NSRect(x: 0, y: 0, width: 420, height: 640), configuration: configuration)
        let navigation = PilotPhoneNavigation(origin: approvedOrigin, pin: pin)
        view.navigationDelegate = navigation
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 420, height: 640),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.contentView = view
        window.orderOut(nil)
        phoneWindow = window
        phoneView = view
        phoneNavigation = navigation
        return view
    }

    private func stateName(_ state: QRPilotConnectionController.State) -> String {
        switch state {
        case .idle: "idle"
        case .opening: "opening"
        case .waitingForPhone: "waitingForPhone"
        case .connected: "connected"
        case .closing: "closing"
        case .failed: "failed"
        case .stopped: "stopped"
        }
    }

    private func writeSelfTest(report: [String: Any], path: URL?) throws {
        guard let path else {
            return
        }
        let data = try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys])
        try data.write(to: path, options: .atomic)
    }

    private func value(_ flag: String, in arguments: [String]) -> String? {
        guard let index = arguments.firstIndex(of: flag), arguments.indices.contains(index + 1) else {
            return nil
        }
        return arguments[index + 1]
    }
}

private struct SelfTestError: Error, CustomStringConvertible {
    let description: String

    init(_ description: String) {
        self.description = description
    }
}

extension QRPilotConnectionController.State {
    fileprivate var isFailed: Bool {
        if case .failed = self { return true }
        return false
    }
}

private final class PilotPhoneNavigation: NSObject, WKNavigationDelegate {
    private let origin: URL
    private let pin: String?

    init(origin: URL, pin: String?) {
        self.origin = origin
        self.pin = pin
    }

    func webView(
        _ webView: WKWebView,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              challenge.protectionSpace.host == origin.host,
              challenge.protectionSpace.port == (origin.port ?? 443),
              let pin,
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

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
    ) {
        guard navigationAction.targetFrame?.isMainFrame == true,
              let url = navigationAction.request.url,
              url.scheme?.lowercased() == "https",
              url.host == origin.host,
              (url.port ?? 443) == (origin.port ?? 443),
              url.user == nil,
              url.password == nil,
              url.path == "/stage3a/peer.html",
              url.query == "role=phone" else {
            decisionHandler(.cancel)
            return
        }
        decisionHandler(.allow)
    }
}
