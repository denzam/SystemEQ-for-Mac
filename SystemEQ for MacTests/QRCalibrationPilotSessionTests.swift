//
//  QRCalibrationPilotSessionTests.swift
//  SystemEQ for MacTests
//

import Darwin
import Foundation
@testable import SystemEQ_for_Mac
import XCTest

final class QRCalibrationPilotSessionTests: XCTestCase {
    private var directory: URL!
    private var fileURL: URL!
    private let approved = URL(string: "https://pilot.example.test")!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("systemeq-pilot-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        fileURL = directory.appendingPathComponent("qr-pilot-session.json")
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private func write(
        _ overrides: [String: Any] = [:],
        mode: mode_t = 0o600,
        to url: URL? = nil
    ) throws {
        let values: [String: Any] = [
            "relayOrigin": "https://pilot.example.test",
            "relaySessionId": String(repeating: "s", count: 22),
            "macBearer": String(repeating: "m", count: 43),
            "phoneBearer": String(repeating: "p", count: 43),
            "phonePageURL": "https://pilot.example.test/stage3a/peer.html",
            "sampleRate": 48000,
            "expiresAt": ISO8601DateFormatter().string(from: Date().addingTimeInterval(120)),
            "networkScope": "pilot-lan",
            "relayCertificateSHA256": NSNull(),
        ]
        var merged = values
        for (key, value) in overrides {
            merged[key] = value
        }
        let data = try JSONSerialization.data(withJSONObject: merged, options: [.sortedKeys])
        let destination = try url ?? XCTUnwrap(fileURL)
        try data.write(to: destination)
        try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: destination.path)
    }

    private func source(_ origin: URL? = nil) -> QRCalibrationPilotSessionSource {
        QRCalibrationPilotSessionSource(configURL: fileURL, approvedOrigin: origin ?? approved)
    }

    private func material(
        sessionId: String = String(repeating: "s", count: 22),
        expiresAt: Date = Date().addingTimeInterval(120)
    ) -> QRCalibrationSessionMaterial {
        QRCalibrationSessionMaterial(
            relayOrigin: approved,
            relaySessionId: sessionId,
            macBearer: String(repeating: "m", count: 43),
            phoneBearer: String(repeating: "p", count: 43),
            phonePageURL: approved.appendingPathComponent("stage3a/peer.html"),
            sampleRate: 48000,
            expiresAt: expiresAt,
            networkScope: "pilot-lan",
            relayCertificateSHA256: nil
        )
    }

    private func expect(
        _ expected: QRCalibrationPilotSessionError,
        _ operation: () async throws -> QRCalibrationSessionMaterial
    ) async {
        do {
            _ = try await operation()
            XCTFail("expected \(expected)")
        } catch {
            XCTAssertEqual(error as? QRCalibrationPilotSessionError, expected)
        }
    }

    func testValidPilotFileLoadsOnceAndRemovesIt() async throws {
        try write()
        let source = source()
        let material = try await source.acquireSession()
        XCTAssertEqual(material.relayOrigin.absoluteString, "https://pilot.example.test")
        XCTAssertEqual(material.phonePageURL.path, "/stage3a/peer.html")
        XCTAssertEqual(material.sampleRate, 48000)
        XCTAssertEqual(material.networkScope, "pilot-lan")
        XCTAssertNil(material.relayCertificateSHA256)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fileURL.path))

        await expect(.missingConfiguration) {
            try await source.acquireSession()
        }
    }

    func testConcurrentClaimsOnlyOneSucceeds() async throws {
        try write()
        let configURL = try XCTUnwrap(fileURL)
        let approved = approved
        let successes = await withTaskGroup(of: Bool.self, returning: Int.self) { group in
            for _ in 0..<8 {
                group.addTask {
                    do {
                        _ = try await QRCalibrationPilotSessionSource(
                            configURL: configURL,
                            approvedOrigin: approved
                        ).acquireSession()
                        return true
                    } catch {
                        return false
                    }
                }
            }
            var count = 0
            for await success in group where success {
                count += 1
            }
            return count
        }
        XCTAssertEqual(successes, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fileURL.path))
    }

    func testInvalidFileIsPreservedAndNewerProvisioningSurvivesClose() async throws {
        try write(["relaySessionId": "short"])
        let before = try Data(contentsOf: fileURL)
        await expect(.invalidConfiguration) {
            try await self.source().acquireSession()
        }
        XCTAssertEqual(try Data(contentsOf: fileURL), before)
        XCTAssertEqual(try permissions(fileURL), 0o600)

        try write()
        let old = try await source().acquireSession()
        try write(["relaySessionId": String(repeating: "n", count: 22)])
        let newer = try Data(contentsOf: fileURL)
        let transport = CloseTransportStub(result: .success(QRCalibrationPilotCloseResponse(
            statusCode: 200,
            body: Data(#"{"closed":true}"#.utf8)
        )))
        let closer = QRCalibrationPilotSessionCloser(approvedOrigin: approved, transport: transport)
        await closer.closeSession(old)
        XCTAssertEqual(try Data(contentsOf: fileURL), newer)
        XCTAssertEqual(try permissions(fileURL), 0o600)
        let requestCount = await transport.requests().count
        XCTAssertEqual(requestCount, 1)
    }

    func testWrongFileTypesPermissionsSizeAndOwnershipAreRejected() async throws {
        let target = directory.appendingPathComponent("target.json")
        try write(to: target)
        try FileManager.default.createSymbolicLink(at: fileURL, withDestinationURL: target)
        await expect(.invalidConfiguration) {
            try await self.source().acquireSession()
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: fileURL.path))
        try FileManager.default.removeItem(at: fileURL)

        try FileManager.default.createDirectory(at: fileURL, withIntermediateDirectories: false)
        await expect(.invalidConfiguration) {
            try await self.source().acquireSession()
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: fileURL.path))
        try FileManager.default.removeItem(at: fileURL)

        XCTAssertEqual(mkfifo(fileURL.path, 0o600), 0)
        await expect(.invalidConfiguration) {
            try await self.source().acquireSession()
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: fileURL.path))
        try FileManager.default.removeItem(at: fileURL)

        try write(mode: 0o644)
        await expect(.invalidConfiguration) {
            try await self.source().acquireSession()
        }
        XCTAssertEqual(try permissions(fileURL), 0o644)

        try write(mode: 0o600)
        try FileManager.default.setAttributes([.posixPermissions: 0o640], ofItemAtPath: fileURL.path)
        await expect(.invalidConfiguration) {
            try await self.source().acquireSession()
        }
        XCTAssertEqual(try permissions(fileURL), 0o640)

        try FileManager.default.removeItem(at: fileURL)
        try write(mode: 0o600)
        try Data(repeating: 0x20, count: QRCalibrationPilotSessionSource.maximumFileBytes + 1)
            .write(to: fileURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
        await expect(.invalidConfiguration) {
            try await self.source().acquireSession()
        }
        XCTAssertEqual(try Data(contentsOf: fileURL).count, QRCalibrationPilotSessionSource.maximumFileBytes + 1)
    }

    func testHardLinkedFileIsRejectedWithoutLosingIt() async throws {
        try write()
        let second = directory.appendingPathComponent("second.json")
        XCTAssertEqual(link(fileURL.path, second.path), 0)
        await expect(.invalidConfiguration) {
            try await self.source().acquireSession()
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: fileURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: second.path))
    }

    func testApprovedOriginPathAndExpiryAreExact() async throws {
        await expect(.notApproved) {
            try await QRCalibrationPilotSessionSource(configURL: self.fileURL, approvedOrigin: nil)
                .acquireSession()
        }
        try write(["relayOrigin": "https://pilot.example.test:444"])
        await expect(.invalidConfiguration) {
            try await self.source().acquireSession()
        }
        try write(["relayOrigin": "http://pilot.example.test"])
        await expect(.invalidConfiguration) {
            try await self.source().acquireSession()
        }
        try write(["phonePageURL": "https://pilot.example.test/stage3a/other.html"])
        await expect(.invalidConfiguration) {
            try await self.source().acquireSession()
        }
        try write(["phonePageURL": "https://pilot.example.test/stage3a/peer.html?x=1"])
        await expect(.invalidConfiguration) {
            try await self.source().acquireSession()
        }
        try write(["expiresAt": ISO8601DateFormatter().string(from: Date().addingTimeInterval(-1))])
        await expect(.expired) {
            try await self.source().acquireSession()
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: fileURL.path))
    }

    func testCloserUsesOwnerCloseAndNeverDeletesNewerFile() async {
        let transport = CloseTransportStub(result: .success(
            QRCalibrationPilotCloseResponse(statusCode: 200, body: Data(#"{"closed":true,"idempotent":true}"#.utf8))
        ))
        let box = OutcomeBox()
        let closer = QRCalibrationPilotSessionCloser(
            approvedOrigin: approved,
            transport: transport,
            onResult: { box.set($0) }
        )
        await closer.closeSession(material())
        XCTAssertEqual(box.value, .alreadyClosed)
        let requests = await transport.requests()
        XCTAssertEqual(requests.count, 1)
        XCTAssertEqual(
            requests[0].url.absoluteString,
            "https://pilot.example.test/v1/sessions/ssssssssssssssssssssss/close"
        )
        XCTAssertEqual(requests[0].origin, "https://pilot.example.test")
        XCTAssertEqual(requests[0].bearer, String(repeating: "m", count: 43))
        XCTAssertNil(requests[0].certificateSHA256)
    }

    func testCloserRefusesWithoutApprovalInvalidMaterialOrAfterExpiry() async {
        let transport = CloseTransportStub(result: .success(
            QRCalibrationPilotCloseResponse(statusCode: 200, body: Data(#"{"closed":true}"#.utf8))
        ))
        let unconfigured = await QRCalibrationPilotSessionCloser(transport: transport).close(material())
        XCTAssertEqual(unconfigured, .notConfigured)
        let unapproved = await QRCalibrationPilotSessionCloser(
            approvedOrigin: URL(string: "http://pilot.example.test"),
            transport: transport
        ).close(material())
        XCTAssertEqual(unapproved, .notConfigured)
        let expired = await QRCalibrationPilotSessionCloser(
            approvedOrigin: approved,
            transport: transport
        ).close(material(expiresAt: Date().addingTimeInterval(-1)))
        XCTAssertEqual(expired, .expired)
        let wrongPath = await QRCalibrationPilotSessionCloser(
            approvedOrigin: approved,
            transport: transport
        ).close(QRCalibrationSessionMaterial(
            relayOrigin: approved,
            relaySessionId: String(repeating: "s", count: 22),
            macBearer: String(repeating: "m", count: 43),
            phoneBearer: String(repeating: "p", count: 43),
            phonePageURL: approved.appendingPathComponent("wrong.html"),
            sampleRate: 48000,
            expiresAt: Date().addingTimeInterval(120),
            networkScope: "pilot-lan",
            relayCertificateSHA256: nil
        ))
        XCTAssertEqual(wrongPath, .invalidMaterial)
        let refusedCount = await transport.requests().count
        XCTAssertEqual(refusedCount, 0)
    }

    func testCloserMapsStatusesTimeoutsAndRejectsRedirects() async {
        let cases: [(
            Result<QRCalibrationPilotCloseResponse, QRCalibrationPilotCloseTransportError>,
            QRCalibrationPilotCloseOutcome
        )] = [
            (.success(QRCalibrationPilotCloseResponse(statusCode: 200, body: Data(#"{"closed":true}"#.utf8))), .closed),
            (.success(QRCalibrationPilotCloseResponse(statusCode: 302, body: Data())), .remoteUnavailable(302)),
            (.success(QRCalibrationPilotCloseResponse(statusCode: 401, body: Data())), .unauthorized),
            (.success(QRCalibrationPilotCloseResponse(statusCode: 410, body: Data())), .alreadyClosed),
            (.failure(.timedOut), .timedOut),
            (.failure(.responseTooLarge), .failed(.tooLarge)),
            (.failure(.tls), .failed(.tls)),
        ]
        for (result, expected) in cases {
            let closer = QRCalibrationPilotSessionCloser(
                approvedOrigin: approved,
                transport: CloseTransportStub(result: result)
            )
            let outcome = await closer.close(material())
            XCTAssertEqual(outcome, expected)
        }
    }

    private func permissions(_ url: URL) throws -> mode_t {
        var status = stat()
        guard lstat(url.path, &status) == 0 else {
            throw QRCalibrationPilotSessionError.missingConfiguration
        }
        return status.st_mode & 0o7777
    }
}

private final class OutcomeBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: QRCalibrationPilotCloseOutcome?

    func set(_ value: QRCalibrationPilotCloseOutcome) {
        lock.lock()
        stored = value
        lock.unlock()
    }

    var value: QRCalibrationPilotCloseOutcome? {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }
}

private actor CloseTransportStub: QRCalibrationPilotCloseTransport {
    private let result: Result<QRCalibrationPilotCloseResponse, QRCalibrationPilotCloseTransportError>
    private var recorded: [QRCalibrationPilotCloseRequest] = []

    init(result: Result<QRCalibrationPilotCloseResponse, QRCalibrationPilotCloseTransportError>) {
        self.result = result
    }

    func send(
        _ request: QRCalibrationPilotCloseRequest
    ) async -> Result<QRCalibrationPilotCloseResponse, QRCalibrationPilotCloseTransportError> {
        recorded.append(request)
        return result
    }

    func requests() -> [QRCalibrationPilotCloseRequest] {
        recorded
    }
}
