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
    }

    @MainActor
    func testPhoneMicServerRefusesToStartWhenFeatureIsDisabled() {
        let server = PhoneMicCalibrationServer()

        server.start { _ in false }

        XCTAssertFalse(server.isRunning)
        XCTAssertTrue(server.hasError)
    }

    @MainActor
    func testGeneratesNativeQRCodeImageAndRejectsNegativeContentLength() {
        let img = PhoneMicCalibrationServer.generateQRImage(for: "https://192.168.1.177:8443/")
        XCTAssertNotNil(img)
        XCTAssertGreaterThan(img?.size.width ?? 0, 100)

        XCTAssertNil(PhoneMicCalibrationServer
            .parseContentLength(from: "POST /api/upload HTTP/1.1\r\nContent-Length: -5"))
        XCTAssertNil(PhoneMicCalibrationServer
            .parseContentLength(from: "POST /api/upload HTTP/1.1\r\nContent-Length: abc"))
        XCTAssertEqual(
            PhoneMicCalibrationServer.parseContentLength(from: "POST /api/upload HTTP/1.1\r\nContent-Length: 128"),
            128
        )
        XCTAssertEqual(PhoneMicCalibrationServer.parseContentLength(from: "GET / HTTP/1.1"), 0)
    }

    func testRejectsNonIdentityPKCS12Item() {
        let items = [[kSecImportItemIdentity as String: NSNumber(value: 1)]] as CFArray
        XCTAssertThrowsError(try PhoneMicCalibrationServer.identity(fromPKCS12Items: items))
    }

    func testRejectsEmptyPKCS12Items() {
        let items = [[String: Any]]() as CFArray
        XCTAssertThrowsError(try PhoneMicCalibrationServer.identity(fromPKCS12Items: items))
    }
}
