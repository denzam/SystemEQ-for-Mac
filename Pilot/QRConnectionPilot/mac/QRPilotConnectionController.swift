import Foundation
import Security
import WebKit

@MainActor
final class QRPilotConnectionController {
    struct PairSummary: Equatable {
        let pairId: String
        let state: String
        let localType: String
        let remoteType: String
        let protocolName: String
        let localPort: Int
        let remotePort: Int
        let localFoundation: String
        let remoteFoundation: String
        let directPair: Bool
    }

    enum State: Equatable {
        case idle
        case opening
        case waitingForPhone(URL)
        case connected(PairSummary)
        case closing
        case failed(String)
        case stopped
    }

    let configURL: URL
    let approvedOrigin: URL
    private let source: QRCalibrationPilotSessionSource
    private let closer: QRCalibrationPilotSessionCloser
    private var generation = UUID()
    private var closeTask: Task<QRCalibrationPilotCloseOutcome?, Never>?
    private var pairMonitor: Task<Void, Never>?
    private var bridge: QRWebKitBridgeController?
    private(set) var state: State = .idle {
        didSet { onStateChange?(state) }
    }
    private(set) var material: QRCalibrationSessionMaterial?
    private(set) var lastError: String?
    private(set) var lastCloseOutcome: QRCalibrationPilotCloseOutcome?
    private(set) var connectedPair: PairSummary?
    var onStateChange: ((State) -> Void)?

    init(configURL: URL, approvedOrigin: URL) {
        self.configURL = configURL
        self.approvedOrigin = approvedOrigin
        source = QRCalibrationPilotSessionSource(
            configURL: configURL,
            approvedOrigin: approvedOrigin
        )
        closer = QRCalibrationPilotSessionCloser(approvedOrigin: approvedOrigin)
    }

    var isActive: Bool {
        switch state {
        case .closing,
             .connected,
             .opening,
             .waitingForPhone: true
        case .failed,
             .idle,
             .stopped: false
        }
    }

    var phonePageURL: URL? {
        material?.phonePageURL
    }

    var relayCertificateSHA256: String? {
        material?.relayCertificateSHA256
    }

    func start() async {
        guard !isActive, bridge == nil, material == nil else {
            return
        }
        let current = UUID()
        generation = current
        state = .opening
        lastError = nil
        lastCloseOutcome = nil
        connectedPair = nil
        do {
            let material = try await source.acquireSession()
            guard generation == current else {
                await closer.closeSession(material)
                return
            }
            self.material = material
            let bridge = QRWebKitBridgeController(receiver: QRMeasurementReceiver(analyzer: { _ in
                throw QRMeasurementReceiverError.transportUnavailable
            }))
            self.bridge = bridge
            bridge.onPairingLink = { [weak self] url in
                guard let self, self.generation == current, self.state == .opening else { return }
                self.state = .waitingForPhone(url)
            }
            bridge.onTransportEvidence = { [weak self] evidence in
                guard let self, self.generation == current else { return }
                self.handle(evidence)
            }
            bridge.onError = { [weak self] error in
                Task { @MainActor [weak self] in
                    guard let self, self.generation == current else { return }
                    await self.fail(String(describing: error))
                }
            }
            bridge.onResult = { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, self.generation == current else { return }
                    await self.fail("unexpected-measurement-result")
                }
            }
            let page = QRPageConfiguration(
                relayOrigin: material.relayOrigin,
                relaySessionId: material.relaySessionId,
                macBearer: material.macBearer,
                phonePageURL: material.phonePageURL,
                phoneBearer: material.phoneBearer,
                sampleRate: material.sampleRate,
                relayCertificateSHA256: material.relayCertificateSHA256
            )
            let configuration = try QRWebKitBridgeConfiguration(
                trustedURL: URL(string: "https://systemeq-qr.invalid/mac")!,
                html: "",
                pairingId: Self.token(),
                measurementId: Self.token(),
                expiresAt: material.expiresAt,
                userApproved: true,
                transportConfirmed: false,
                page: page
            )
            try await bridge.start(configuration)
        } catch {
            guard generation == current else { return }
            await fail(Self.describe(error))
        }
    }

    func stop() async {
        await cleanup(finalState: .stopped)
    }

    func exportReport() -> [String: Any] {
        var report: [String: Any] = [
            "kind": "systemeq-qr-connection-pilot",
            "timestamp": ISO8601DateFormatter().string(from: Date()),
            "state": stateName,
            "networkConfirmed": false,
            "sessionFileConsumed": !FileManager.default.fileExists(atPath: configURL.path),
        ]
        if let connectedPair {
            report["pair"] = [
                "state": connectedPair.state,
                "localType": connectedPair.localType,
                "remoteType": connectedPair.remoteType,
                "protocol": connectedPair.protocolName,
                "localPort": connectedPair.localPort,
                "remotePort": connectedPair.remotePort,
                "localFoundation": connectedPair.localFoundation,
                "remoteFoundation": connectedPair.remoteFoundation,
                "directPair": connectedPair.directPair,
            ]
        }
        if let lastCloseOutcome {
            report["closeOutcome"] = lastCloseOutcome.logDescription
        }
        if let lastError {
            report["error"] = lastError
        }
        return report
    }

    func phaseEvents() async -> [String] {
        guard let view = bridge?.webView,
              let events = try? await view.callAsyncJavaScript(
                  "return (window.__systemeqQRPage?.events || []).map(event => event.name)",
                  arguments: [:],
                  in: nil,
                  contentWorld: .page
              ) as? [String] else {
            return []
        }
        let allowed: Set = [
            "bridge-ready", "pairing-ready", "relay-ready", "offer-created", "local-description",
            "gathering-complete", "offer-sealed", "offer-sent", "remote-description", "channel-open", "channel-ready",
        ]
        return events.filter(allowed.contains)
    }

    private var stateName: String {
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

    private static func isDirect(
        pairState: String,
        nominated: Bool,
        protocolName: String,
        localType: String,
        remoteType: String,
        relayCandidates: Int,
        transportCount: Int,
        selectedTransportCount: Int,
        dtlsState: String
    ) -> Bool {
        pairState == "succeeded" &&
            nominated &&
            protocolName == "udp" &&
            localType == "host" &&
            remoteType == "host" &&
            relayCandidates == 0 &&
            transportCount == 1 &&
            selectedTransportCount == 1 &&
            dtlsState == "connected"
    }

    private func handle(_ evidence: QRTransportEvidence) {
        let direct = Self.isDirect(
            pairState: evidence.pairState,
            nominated: evidence.nominated,
            protocolName: evidence.protocolName,
            localType: evidence.localType,
            remoteType: evidence.remoteType,
            relayCandidates: evidence.relayCandidates,
            transportCount: evidence.transportCount,
            selectedTransportCount: evidence.selectedTransportCount,
            dtlsState: evidence.dtlsState
        )
        let summary = PairSummary(
            pairId: evidence.pairId,
            state: evidence.pairState,
            localType: evidence.localType,
            remoteType: evidence.remoteType,
            protocolName: evidence.protocolName,
            localPort: -1,
            remotePort: -1,
            localFoundation: "missing",
            remoteFoundation: "missing",
            directPair: direct
        )
        if let existing = connectedPair {
            guard evidence.pairState == "succeeded", direct || !existing.directPair else {
                pairMonitor?.cancel()
                pairMonitor = nil
                let current = generation
                Task { @MainActor [weak self] in
                    guard let self, self.generation == current else { return }
                    await self.fail("connection changed")
                }
                return
            }
            if existing.pairId == summary.pairId {
                let preserved = PairSummary(
                    pairId: summary.pairId,
                    state: summary.state,
                    localType: summary.localType,
                    remoteType: summary.remoteType,
                    protocolName: summary.protocolName,
                    localPort: existing.localPort,
                    remotePort: existing.remotePort,
                    localFoundation: existing.localFoundation,
                    remoteFoundation: existing.remoteFoundation,
                    directPair: direct
                )
                connectedPair = preserved
                if case .connected = state {
                    state = .connected(preserved)
                }
            } else {
                connectedPair = summary
                if case .connected = state {
                    state = .connected(summary)
                }
            }
            return
        }
        guard case .waitingForPhone = state else { return }
        connectedPair = summary
        state = .connected(summary)
        let current = generation
        pairMonitor = Task { @MainActor [weak self] in
            var transientMisses = 0
            while !Task.isCancelled {
                guard let self, self.generation == current else { return }
                let probed = await self.probePair()
                guard self.generation == current, !Task.isCancelled else { return }
                if let probed {
                    if probed.state == "failed" {
                        await self.fail("connection changed")
                        return
                    }
                    if probed.state == "succeeded" {
                        if self.connectedPair?.directPair == true, !probed.directPair {
                            await self.fail("connection changed")
                            return
                        }
                        transientMisses = 0
                        if self.connectedPair != probed {
                            self.connectedPair = probed
                            self.state = .connected(probed)
                        }
                    } else {
                        transientMisses += 1
                        if transientMisses >= 3 {
                            await self.fail("connection changed")
                            return
                        }
                    }
                } else {
                    transientMisses += 1
                    if transientMisses >= 3 {
                        await self.fail("connection evidence lost")
                        return
                    }
                }
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    private func probePair() async -> PairSummary? {
        guard let view = bridge?.webView else {
            return nil
        }
        let script = """
        if (!window.__systemeqQRPage || typeof window.__systemeqQRPage.inspectSelectedPair !== "function") {
          return null;
        }
        const result = await window.__systemeqQRPage.inspectSelectedPair();
        const pair = result?.pair;
        if (!pair || typeof pair.id !== "string") return null;
        return {
          pairId: pair.id,
          state: pair.state || "missing",
          localType: pair.localType || "missing",
          remoteType: pair.remoteType || "missing",
          protocol: pair.protocol || "missing",
          localPort: pair.localPort || -1,
          remotePort: pair.remotePort || -1,
          localFoundation: pair.localFoundation || "missing",
          remoteFoundation: pair.remoteFoundation || "missing",
          nominated: pair.nominated === true,
          relayCandidates: typeof result?.relayCandidates === "number" ? result.relayCandidates : -1,
          transportCount: typeof result?.selection?.transportCount === "number" ? result.selection.transportCount : -1,
          selectedTransportCount: typeof result?.selection?.selectedTransportCount === "number" ? result.selection.selectedTransportCount : -1,
          dtlsState: result?.selection?.dtlsState || "missing"
        };
        """
        guard let value = try? await view.callAsyncJavaScript(
            script,
            arguments: [:],
            in: nil,
            contentWorld: .page
        ) as? [String: Any],
            let pairId = value["pairId"] as? String else {
            return nil
        }
        let pairState = value["state"] as? String ?? "missing"
        let localType = value["localType"] as? String ?? "missing"
        let remoteType = value["remoteType"] as? String ?? "missing"
        let protocolName = value["protocol"] as? String ?? "missing"
        let localPort = (value["localPort"] as? NSNumber)?.intValue ?? -1
        let remotePort = (value["remotePort"] as? NSNumber)?.intValue ?? -1
        let nominated = (value["nominated"] as? Bool) ?? false
        let relayCandidates = (value["relayCandidates"] as? NSNumber)?.intValue ?? -1
        let transportCount = (value["transportCount"] as? NSNumber)?.intValue ?? -1
        let selectedTransportCount = (value["selectedTransportCount"] as? NSNumber)?.intValue ?? -1
        let dtlsState = value["dtlsState"] as? String ?? "missing"
        let direct = Self.isDirect(
            pairState: pairState,
            nominated: nominated,
            protocolName: protocolName,
            localType: localType,
            remoteType: remoteType,
            relayCandidates: relayCandidates,
            transportCount: transportCount,
            selectedTransportCount: selectedTransportCount,
            dtlsState: dtlsState
        )
        return PairSummary(
            pairId: pairId,
            state: pairState,
            localType: localType,
            remoteType: remoteType,
            protocolName: protocolName,
            localPort: localPort,
            remotePort: remotePort,
            localFoundation: value["localFoundation"] as? String ?? "missing",
            remoteFoundation: value["remoteFoundation"] as? String ?? "missing",
            directPair: direct
        )
    }

    private func fail(_ message: String) async {
        guard isActive || material != nil else { return }
        lastError = message
        await cleanup(finalState: .failed(message))
    }

    private func cleanup(finalState: State) async {
        if let closeTask {
            _ = await closeTask.value
            return
        }
        generation = UUID()
        pairMonitor?.cancel()
        pairMonitor = nil
        bridge?.close()
        bridge = nil
        let material = self.material
        self.material = nil
        let closer = self.closer
        let task = Task<QRCalibrationPilotCloseOutcome?, Never> {
            if let material {
                return await closer.close(material)
            }
            return nil
        }
        closeTask = task
        state = .closing
        if let outcome = await task.value {
            lastCloseOutcome = outcome
        }
        closeTask = nil
        state = finalState
    }

    private static func describe(_ error: Error) -> String {
        if let error = error as? QRCalibrationPilotSessionError {
            switch error {
            case .missingConfiguration: return "missing pilot session file"
            case .notApproved: return "approved HTTPS origin is not configured"
            case .invalidConfiguration: return "invalid pilot session or origin"
            case .expired: return "pilot session expired"
            }
        }
        return "pilot start failed"
    }

    private static func token() throws -> String {
        var bytes = [UInt8](repeating: 0, count: 16)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
            throw QRWebKitBridgeError.invalidConfiguration
        }
        return Data(bytes).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}
