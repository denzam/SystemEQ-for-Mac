//
//  PhoneMicCalibrationTests.swift
//  SystemEQ for MacTests
//

import Foundation
import Security
@testable import SystemEQ_for_Mac
import XCTest

final class PhoneMicCalibrationTests: XCTestCase {
    private func applyPeakingBiquad(
        samples: [Float],
        sampleRate: Double,
        centerHz: Double,
        gainDb: Double,
        qFactor: Double
    ) -> [Float] {
        let aVal = pow(10.0, gainDb / 40.0)
        let w0 = 2.0 * .pi * centerHz / sampleRate
        let alpha = sin(w0) / (2.0 * qFactor)
        let cosW0 = cos(w0)

        let b0 = 1.0 + alpha * aVal
        let b1 = -2.0 * cosW0
        let b2 = 1.0 - alpha * aVal
        let a0 = 1.0 + alpha / aVal
        let a1 = -2.0 * cosW0
        let a2 = 1.0 - alpha / aVal

        let nb0 = b0 / a0
        let nb1 = b1 / a0
        let nb2 = b2 / a0
        let na1 = a1 / a0
        let na2 = a2 / a0

        var x1 = 0.0, x2 = 0.0, y1 = 0.0, y2 = 0.0
        var out: [Float] = []
        out.reserveCapacity(samples.count)
        for sample in samples {
            let x0 = Double(sample)
            let y0 = nb0 * x0 + nb1 * x1 + nb2 * x2 - na1 * y1 - na2 * y2
            x2 = x1
            x1 = x0
            y2 = y1
            y1 = y0
            out.append(Float(y0))
        }
        return out
    }

    func testDetectsSimulatedRoomResonanceWithWifiDelay() throws {
        let sr = 48000
        let signal = PhoneMicRoomAnalyzer.generateTestSignalSamples(sampleRate: sr, amplitude: 0.35)
        let resonant = applyPeakingBiquad(
            samples: signal,
            sampleRate: Double(sr),
            centerHz: 160.0,
            gainDb: 8.5,
            qFactor: 4.0
        )
        let delayed = Array(repeating: Float(0.0002), count: Int(0.42 * Double(sr))) + resonant
        let wavData = PhoneMicRoomAnalyzer.encodeWAV(samples: delayed, sampleRate: sr)

        let result = try PhoneMicRoomAnalyzer.analyzeRecording(wavData)
        XCTAssertFalse(result.clipped)
        XCTAssertGreaterThan(result.snrDb, 20.0)
        XCTAssertEqual(result.syncOffsetSeconds, 0.57, accuracy: 0.08)

        let freqs = result.suggestions.map(\.frequencyHz)
        XCTAssertTrue(freqs.contains(160.0))
        for item in result.suggestions {
            XCTAssertLessThan(item.recommendedGainDb, 0.0)
            XCTAssertGreaterThanOrEqual(item.recommendedGainDb, PhoneMicRoomAnalyzer.maxCutDb)
            XCTAssertGreaterThanOrEqual(item.frequencyHz, PhoneMicRoomAnalyzer.safeCorrectionMinHz)
            XCTAssertLessThanOrEqual(item.frequencyHz, PhoneMicRoomAnalyzer.safeCorrectionMaxHz)
        }
    }

    func testAveragesMultiplePointsAcrossSampleRates() throws {
        let configs: [(Int, Double)] = [(48000, 0.1), (44100, 0.35), (48000, 0.7)]
        var results: [PhoneMicAnalysisResult] = []
        for (sr, delay) in configs {
            let sig = PhoneMicRoomAnalyzer.generateTestSignalSamples(sampleRate: sr, amplitude: 0.35)
            let resonant = applyPeakingBiquad(
                samples: sig,
                sampleRate: Double(sr),
                centerHz: 200.0,
                gainDb: 8.0,
                qFactor: 4.0
            )
            let delayed = Array(repeating: Float(0), count: Int(delay * Double(sr))) + resonant
            let wav = PhoneMicRoomAnalyzer.encodeWAV(samples: delayed, sampleRate: sr)
            try results.append(PhoneMicRoomAnalyzer.analyzeRecording(wav))
        }

        let avg = try XCTUnwrap(PhoneMicRoomAnalyzer.averageMeasurements(results))
        XCTAssertEqual(avg.count, 3)
        XCTAssertTrue(avg.suggestions.map(\.frequencyHz).contains(200.0))
    }

    func testRejectsMalformedAndSilentRecordings() {
        XCTAssertThrowsError(try PhoneMicRoomAnalyzer.analyzeRecording(Data("not-a-wav".utf8)))

        let shortWav = PhoneMicRoomAnalyzer.encodeWAV(
            samples: Array(repeating: Float(0), count: 48000),
            sampleRate: 48000
        )
        XCTAssertThrowsError(try PhoneMicRoomAnalyzer.analyzeRecording(shortWav))

        let silentWav = PhoneMicRoomAnalyzer.encodeWAV(
            samples: Array(repeating: Float(0), count: 48000 * 5),
            sampleRate: 48000
        )
        XCTAssertThrowsError(try PhoneMicRoomAnalyzer.analyzeRecording(silentWav))
    }

    func testFlagsClippingLowSnrAndAvoidsDuplicateAdjacentPeaks() throws {
        let sr = 48000
        let loud = PhoneMicRoomAnalyzer.generateTestSignalSamples(sampleRate: sr, amplitude: 0.9)
        let clipped = loud.map { max(-1.0, min(1.0, $0 * 2.5)) }
        let resClip = try PhoneMicRoomAnalyzer.analyzeRecording(PhoneMicRoomAnalyzer.encodeWAV(
            samples: clipped,
            sampleRate: sr
        ))
        XCTAssertTrue(resClip.clipped)
        XCTAssertFalse(resClip.warnings.isEmpty)

        let bands = [50.0, 63.0, 80.0, 100.0, 125.0, 160.0]
        let rel = [0.0, 0.0, 6.0, 6.0, 0.0, 0.0]
        let suggestions = PhoneMicRoomAnalyzer.extractSafeResonances(bandsHz: bands, relativeDb: rel)
        XCTAssertEqual(suggestions.count, 1)

        XCTAssertNil(PhoneMicRoomAnalyzer.averageMeasurements([resClip]))
        let lowSnr = PhoneMicAnalysisResult(
            sampleRate: 48000,
            durationSeconds: 5.5,
            syncOffsetSeconds: 0.2,
            peakLevel: 0.4,
            clipped: false,
            noiseFloorDbfs: -25,
            signalRmsDbfs: -20,
            snrDb: 5,
            bandsHz: [125],
            rawDb: [-20],
            relativeDb: [6],
            smoothedDb: [6],
            suggestions: [PhoneMicSuggestion(frequencyHz: 125, excessDb: 6, recommendedGainDb: -4, qFactor: 5)],
            warnings: ["Low SNR"]
        )
        XCTAssertNil(PhoneMicRoomAnalyzer.averageMeasurements([resClip, lowSnr]))
    }

    func testDetectsStereoSingleChannelClippingBeforeMonoDownmix() throws {
        let sr = 48000
        let signal = PhoneMicRoomAnalyzer.generateTestSignalSamples(sampleRate: sr, amplitude: 0.3)
        let delayed = Array(repeating: Float(0), count: Int(0.25 * Double(sr))) + signal
        let frameCount = delayed.count
        let pcmByteCount = frameCount * 4
        var wav = Data(capacity: 44 + pcmByteCount)
        func appendLE32(_ value: UInt32) {
            var le = value.littleEndian
            withUnsafeBytes(of: &le) { wav.append(contentsOf: $0) }
        }
        func appendLE16(_ value: UInt16) {
            var le = value.littleEndian
            withUnsafeBytes(of: &le) { wav.append(contentsOf: $0) }
        }
        try wav.append(XCTUnwrap("RIFF".data(using: .ascii)))
        appendLE32(UInt32(36 + pcmByteCount))
        try wav.append(XCTUnwrap("WAVEfmt ".data(using: .ascii)))
        appendLE32(16)
        appendLE16(1)
        appendLE16(2)
        appendLE32(UInt32(sr))
        appendLE32(UInt32(sr * 4))
        appendLE16(4)
        appendLE16(16)
        try wav.append(XCTUnwrap("data".data(using: .ascii)))
        appendLE32(UInt32(pcmByteCount))
        for (index, sample) in delayed.enumerated() {
            let right = Int16((Double(max(-1.0, min(1.0, sample))) * 32767.0).rounded())
            // Left hits full-scale clipping over several samples while mono mean stays below 0.999.
            let left: Int16 = (index >= Int(0.5 * Double(sr)) && index < Int(0.5 * Double(sr)) + 32)
                ? Int16.max
                : right
            appendLE16(UInt16(bitPattern: left))
            appendLE16(UInt16(bitPattern: right))
        }

        let result = try PhoneMicRoomAnalyzer.analyzeRecording(wav)
        XCTAssertTrue(result.clipped)
        XCTAssertGreaterThanOrEqual(result.peakLevel, PhoneMicRoomAnalyzer.clippingThreshold)
        XCTAssertFalse(PhoneMicRoomAnalyzer.isTrustedForCorrection(result))
        XCTAssertNil(PhoneMicRoomAnalyzer.averageMeasurements([result]))
    }

    @MainActor
    func testPhoneMicServerRefusesToStartWhenFeatureIsDisabled() {
        let server = PhoneMicCalibrationServer()

        server.start { _ in false }

        XCTAssertFalse(server.isRunning)
        XCTAssertTrue(server.hasError)
    }

    @MainActor
    func testGeneratesUniquePairingTokensAndNativeQRCode() throws {
        let token = try PhoneMicCalibrationServer.generateSessionToken()
        XCTAssertEqual(token.count, 64)
        XCTAssertTrue(token.allSatisfy { "0123456789abcdef".contains($0) })
        XCTAssertNotEqual(token, try PhoneMicCalibrationServer.generateSessionToken())

        let url = "https://192.168.1.177:8443/#\(token)"
        XCTAssertNil(URLComponents(string: url)?.query)
        XCTAssertEqual(URLComponents(string: url)?.fragment, token)
        let img = PhoneMicCalibrationServer.generateQRImage(for: url)
        XCTAssertNotNil(img)
        XCTAssertGreaterThan(img?.size.width ?? 0, 100)
    }

    @MainActor
    func testPairingRejectsMissingWrongAndDuplicateCredentials() throws {
        let token = try PhoneMicCalibrationServer.generateSessionToken()
        let otherToken = try PhoneMicCalibrationServer.generateSessionToken()
        let header = "Authorization: Bearer \(token)"

        XCTAssertFalse(PhoneMicCalibrationServer.isAuthorized(headers: [], token: token))
        XCTAssertFalse(PhoneMicCalibrationServer.isAuthorized(headers: [header], token: otherToken))
        XCTAssertFalse(PhoneMicCalibrationServer.isAuthorized(headers: [header, header.lowercased()], token: token))
        XCTAssertTrue(PhoneMicCalibrationServer.isAuthorized(headers: [header, "Content-Length: 128"], token: token))
    }

    @MainActor
    func testRejectsMalformedOrAmbiguousRequestLengths() {
        XCTAssertNil(PhoneMicCalibrationServer.parseContentLength(from: ["Content-Length: -5"]))
        XCTAssertNil(PhoneMicCalibrationServer.parseContentLength(from: ["Content-Length: abc"]))
        XCTAssertNil(PhoneMicCalibrationServer.parseContentLength(from: ["Content-Length: 5", "content-length: 5"]))
        XCTAssertNil(PhoneMicCalibrationServer.parseContentLength(from: ["Transfer-Encoding: chunked"]))
        XCTAssertEqual(PhoneMicCalibrationServer.parseContentLength(from: ["content-Length: 128"]), 128)
        XCTAssertEqual(PhoneMicCalibrationServer.parseContentLength(from: []), 0)
    }

    @MainActor
    func testListenerUsesSpecificAddressAndRestrictsAccessToLocalLink() {
        let params = PhoneMicCalibrationServer.listenerParameters(address: "192.168.1.177", port: 8443, tls: nil)

        XCTAssertTrue(params.acceptLocalOnly)
        XCTAssertEqual(params.requiredLocalEndpoint, .hostPort(host: "192.168.1.177", port: 8443))
    }

    @MainActor
    func testAirDropProfileContainsOnlyTheSessionRootAndRemovesItAtExpiry() throws {
        let expiry = Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970) + 600)
        let credentials = try PhoneMicCalibrationServer.makeSessionCredentials(
            lanIP: "192.168.1.177",
            expiresAt: expiry
        )
        let profile = try decodeProfile(credentials.profile)
        let payloads = try XCTUnwrap(profile["PayloadContent"] as? [[String: Any]])
        let certificateData = try XCTUnwrap(payloads.first?["PayloadContent"] as? Data)
        let root = try XCTUnwrap(SecCertificateCreateWithData(nil, certificateData as CFData))

        XCTAssertEqual(profile["PayloadType"] as? String, "Configuration")
        XCTAssertEqual(profile["PayloadDisplayName"] as? String, credentials.name)
        XCTAssertEqual(profile["RemovalDate"] as? Date, expiry)
        XCTAssertEqual(profile["PayloadRemovalDisallowed"] as? Bool, false)
        XCTAssertEqual(profile["TargetDeviceType"] as? Int, 1)
        XCTAssertEqual(payloads.count, 1)
        XCTAssertEqual(payloads.first?["PayloadType"] as? String, "com.apple.security.root")
        XCTAssertEqual(SecCertificateCopySubjectSummary(root) as String?, credentials.name)
    }

    @MainActor
    func testTLSIdentityTrustsOnlyItsOwnRootAndBoundAddress() throws {
        let address = "192.168.1.177"
        let expiry = Date().addingTimeInterval(600)
        let credentials = try PhoneMicCalibrationServer.makeSessionCredentials(lanIP: address, expiresAt: expiry)
        let otherSession = try PhoneMicCalibrationServer.makeSessionCredentials(lanIP: address, expiresAt: expiry)
        let root = try certificateFromProfile(credentials.profile)
        let otherRoot = try certificateFromProfile(otherSession.profile)
        var leaf: SecCertificate?
        XCTAssertEqual(SecIdentityCopyCertificate(credentials.identity, &leaf), errSecSuccess)
        let certificate = try XCTUnwrap(leaf)

        XCTAssertNotEqual(credentials.name, otherSession.name)
        XCTAssertTrue(try accepts(certificate, anchoredTo: root, host: address))
        XCTAssertFalse(try accepts(certificate, anchoredTo: otherRoot, host: address))
        XCTAssertFalse(try accepts(certificate, anchoredTo: root, host: "192.168.1.178"))
    }

    @MainActor
    func testRejectsInvalidCertificateAddress() {
        XCTAssertThrowsError(try PhoneMicCalibrationServer.makeSessionCredentials(
            lanIP: "not-an-address", expiresAt: Date().addingTimeInterval(600)
        ))
    }

    private func decodeProfile(_ profile: Data) throws -> [String: Any] {
        let contents = try PropertyListSerialization.propertyList(from: profile, options: [], format: nil)
        return try XCTUnwrap(contents as? [String: Any])
    }

    private func certificateFromProfile(_ profile: Data) throws -> SecCertificate {
        let payloads = try XCTUnwrap(decodeProfile(profile)["PayloadContent"] as? [[String: Any]])
        let certificateData = try XCTUnwrap(payloads.first?["PayloadContent"] as? Data)
        return try XCTUnwrap(SecCertificateCreateWithData(nil, certificateData as CFData))
    }

    private func accepts(_ leaf: SecCertificate, anchoredTo root: SecCertificate, host: String) throws -> Bool {
        var candidate: SecTrust?
        XCTAssertEqual(
            SecTrustCreateWithCertificates(leaf, SecPolicyCreateSSL(true, host as CFString), &candidate),
            errSecSuccess
        )
        let trust = try XCTUnwrap(candidate)
        XCTAssertEqual(SecTrustSetAnchorCertificates(trust, [root] as CFArray), errSecSuccess)
        XCTAssertEqual(SecTrustSetAnchorCertificatesOnly(trust, true), errSecSuccess)
        XCTAssertEqual(SecTrustSetNetworkFetchAllowed(trust, false), errSecSuccess)
        return SecTrustEvaluateWithError(trust, nil)
    }
}
