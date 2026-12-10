//
//  PhoneMicRoomAnalyzer.swift
//  SystemEQ for Mac
//
//  Pure-Swift DSP analyzer and test-signal generator for phone-mic room calibration.
//

import Foundation

nonisolated public enum PhoneMicMeasurementError: LocalizedError, Equatable {
    case invalidWAV(String)
    case tooShort
    case nonFiniteSamples
    case syncNotDetected
    case truncatedSweep

    public var errorDescription: String? {
        switch self {
        case let .invalidWAV(reason):
            "Invalid WAV payload: \(reason)"
        case .tooShort:
            "Recording is too short for analysis."
        case .nonFiniteSamples:
            "Recording contains non-finite samples."
        case .syncNotDetected:
            "Sync tone not detected in recording. Check speaker volume and mic."
        case .truncatedSweep:
            "Recording ended before the test sweep finished."
        }
    }
}

public struct PhoneMicSuggestion: Codable, Equatable, Sendable, Identifiable {
    public var id: Double {
        frequencyHz
    }
    public let frequencyHz: Double
    public let excessDb: Double
    public let recommendedGainDb: Double
    public let qFactor: Double

    enum CodingKeys: String, CodingKey {
        case frequencyHz = "frequency_hz"
        case excessDb = "excess_db"
        case recommendedGainDb = "recommended_gain_db"
        case qFactor = "q_factor"
    }
}

public struct PhoneMicAnalysisResult: Codable, Equatable, Sendable {
    public let sampleRate: Int
    public let durationSeconds: Double
    public let syncOffsetSeconds: Double
    public let peakLevel: Double
    public let clipped: Bool
    public let noiseFloorDbfs: Double
    public let signalRmsDbfs: Double
    public let snrDb: Double
    public let bandsHz: [Double]
    public let rawDb: [Double]
    public let relativeDb: [Double]
    public let smoothedDb: [Double]
    public let suggestions: [PhoneMicSuggestion]
    public let warnings: [String]

    enum CodingKeys: String, CodingKey {
        case sampleRate = "sample_rate"
        case durationSeconds = "duration_s"
        case syncOffsetSeconds = "sync_offset_s"
        case peakLevel = "peak_level"
        case clipped
        case noiseFloorDbfs = "noise_floor_dbfs"
        case signalRmsDbfs = "signal_rms_dbfs"
        case snrDb = "snr_db"
        case bandsHz = "bands_hz"
        case rawDb = "raw_db"
        case relativeDb = "relative_db"
        case smoothedDb = "smoothed_db"
        case suggestions
        case warnings
    }
}

public struct PhoneMicAverageResult: Codable, Equatable, Sendable {
    public let count: Int
    public let bandsHz: [Double]
    public let averageRelativeDb: [Double]
    public let averageSmoothedDb: [Double]
    public let suggestions: [PhoneMicSuggestion]

    enum CodingKeys: String, CodingKey {
        case count
        case bandsHz = "bands_hz"
        case averageRelativeDb = "average_relative_db"
        case averageSmoothedDb = "average_smoothed_db"
        case suggestions
    }
}

nonisolated public enum PhoneMicRoomAnalyzer {
    public static let defaultSampleRate = 48000
    public static let preambleToneHz = 1000.0
    public static let preambleDurationS = 0.06
    public static let preambleGapS = 0.08
    public static let noiseFloorDurationS = 0.35
    public static let sweepStartHz = 40.0
    public static let sweepEndHz = 8000.0
    public static let sweepDurationS = 3.0
    public static let tailSilenceS = 0.25

    public static let bandCentersHz: [Double] = [
        50, 63, 80, 100, 125, 160, 200, 250, 315, 400,
        500, 630, 800, 1000, 1250, 1600, 2000, 2500, 3150, 4000,
    ]

    public static let safeCorrectionMinHz = 60.0
    public static let safeCorrectionMaxHz = 1500.0
    public static let peakThresholdDb = 3.5
    public static let maxCutDb = -9.0
    public static let minSnrDb = 12.0
    public static let clippingThreshold = 0.985

    // MARK: - Test Signal Generation

    public static func generateTestSignalSamples(
        sampleRate: Int = defaultSampleRate,
        amplitude: Double = 0.55
    ) -> [Float] {
        let clampedAmp = max(0.05, min(0.95, amplitude))
        var samples: [Float] = []
        samples.reserveCapacity(Int(4.2 * Double(sampleRate)))

        // 1. Lead-in silence
        samples.append(contentsOf: repeatElement(Float(0), count: Int(0.15 * Double(sampleRate))))

        // 2. Sync tone burst (1 kHz)
        let preambleN = Int(preambleDurationS * Double(sampleRate))
        let preambleFadeN = max(1, Int(0.005 * Double(sampleRate)))
        for i in 0..<preambleN {
            let env = fadeEnvelope(index: i, total: preambleN, fadeSamples: preambleFadeN)
            let val = clampedAmp * env * sin(2.0 * .pi * preambleToneHz * (Double(i) / Double(sampleRate)))
            samples.append(Float(val))
        }

        // 3. Gap + quiet window for noise floor estimation
        let quietN = Int((preambleGapS + noiseFloorDurationS) * Double(sampleRate))
        samples.append(contentsOf: repeatElement(Float(0), count: quietN))

        // 4. Logarithmic sine sweep
        let sweepN = Int(sweepDurationS * Double(sampleRate))
        let sweepFadeN = max(1, Int(0.02 * Double(sampleRate)))
        let k = log(sweepEndHz / sweepStartHz)
        for i in 0..<sweepN {
            let t = Double(i) / Double(sampleRate)
            let phase = 2.0 * .pi * sweepStartHz * sweepDurationS / k * (exp(k * t / sweepDurationS) - 1.0)
            let env = fadeEnvelope(index: i, total: sweepN, fadeSamples: sweepFadeN)
            samples.append(Float(clampedAmp * env * sin(phase)))
        }

        // 5. Tail silence
        samples.append(contentsOf: repeatElement(Float(0), count: Int(tailSilenceS * Double(sampleRate))))
        return samples
    }

    public static func encodeWAV(samples: [Float], sampleRate: Int = defaultSampleRate) -> Data {
        let dataSize = UInt32(samples.count * 2)
        let riffSize = UInt32(36) + dataSize
        var data = Data(capacity: 44 + Int(dataSize))

        func appendUInt32LE(_ value: UInt32) {
            var le = value.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }
        func appendUInt16LE(_ value: UInt16) {
            var le = value.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }
        func appendInt16LE(_ value: Int16) {
            var le = value.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }

        data.append(contentsOf: "RIFF".utf8)
        appendUInt32LE(riffSize)
        data.append(contentsOf: "WAVE".utf8)
        data.append(contentsOf: "fmt ".utf8)
        appendUInt32LE(16)
        appendUInt16LE(1) // PCM
        appendUInt16LE(1) // Mono
        appendUInt32LE(UInt32(sampleRate))
        appendUInt32LE(UInt32(sampleRate * 2))
        appendUInt16LE(2)
        appendUInt16LE(16)
        data.append(contentsOf: "data".utf8)
        appendUInt32LE(dataSize)

        for sample in samples {
            let safe = sample.isFinite ? sample : 0
            let clamped = max(-1.0, min(1.0, safe))
            appendInt16LE(Int16((Double(clamped) * 32767.0).rounded()))
        }
        return data
    }

    // MARK: - WAV Decoding & Analysis

    public static func decodeWAV(_ input: Data) throws -> (sampleRate: Int, samples: [Double]) {
        let decoded = try decodeWAVWithPeak(input)
        return (decoded.sampleRate, decoded.samples)
    }

    private static func decodeWAVWithPeak(
        _ input: Data
    ) throws -> (sampleRate: Int, samples: [Double], peakLevel: Double) {
        let data = input.startIndex == 0 ? input : Data(input)
        guard data.count >= 44 else {
            throw PhoneMicMeasurementError.invalidWAV("WAV payload is too short.")
        }

        func readUInt16LE(_ offset: Int) -> UInt16 {
            UInt16(data[offset]) | (UInt16(data[offset + 1]) << 8)
        }
        func readUInt32LE(_ offset: Int) -> UInt32 {
            UInt32(data[offset])
                | (UInt32(data[offset + 1]) << 8)
                | (UInt32(data[offset + 2]) << 16)
                | (UInt32(data[offset + 3]) << 24)
        }

        guard String(data: data.subdata(in: 0..<4), encoding: .ascii) == "RIFF",
              String(data: data.subdata(in: 8..<12), encoding: .ascii) == "WAVE" else {
            throw PhoneMicMeasurementError.invalidWAV("Missing RIFF/WAVE header.")
        }

        var offset = 12
        var channels: Int?
        var sampleRate: Int?
        var bitsPerSample: Int?
        var audioFormat: Int?
        var pcmRange: Range<Int>?

        while offset + 8 <= data.count {
            let chunkID = String(data: data.subdata(in: offset..<(offset + 4)), encoding: .ascii) ?? ""
            let chunkSize = Int(readUInt32LE(offset + 4))
            let bodyStart = offset + 8
            let bodyEnd = bodyStart + chunkSize
            guard bodyEnd <= data.count else { break }

            if chunkID == "fmt ", chunkSize >= 16 {
                audioFormat = Int(readUInt16LE(bodyStart))
                channels = Int(readUInt16LE(bodyStart + 2))
                sampleRate = Int(readUInt32LE(bodyStart + 4))
                bitsPerSample = Int(readUInt16LE(bodyStart + 14))
            } else if chunkID == "data" {
                pcmRange = bodyStart..<bodyEnd
                break
            }

            offset = bodyEnd + (chunkSize % 2)
        }

        guard audioFormat == 1,
              let ch = channels, (1...2).contains(ch),
              let sr = sampleRate, (16000...192_000).contains(sr),
              let bps = bitsPerSample, bps == 16 || bps == 32,
              let range = pcmRange else {
            throw PhoneMicMeasurementError.invalidWAV("Unsupported WAV format.")
        }

        let bytesPerFrame = ch * (bps / 8)
        let frameCount = range.count / bytesPerFrame
        guard frameCount >= Int(Double(sr) * 1.5) else {
            throw PhoneMicMeasurementError.tooShort
        }

        var samples: [Double] = []
        samples.reserveCapacity(frameCount)
        var peakLevel = 0.0

        func normalizeSample(at byteOffset: Int) -> Double {
            if bps == 16 {
                Double(Int16(bitPattern: readUInt16LE(byteOffset))) / 32768.0
            } else {
                Double(Int32(bitPattern: readUInt32LE(byteOffset))) / 2_147_483_648.0
            }
        }

        let channelBytes = bps / 8
        var pos = range.lowerBound
        for _ in 0..<frameCount {
            let left = normalizeSample(at: pos)
            if ch == 1 {
                peakLevel = max(peakLevel, abs(left))
                samples.append(left)
            } else {
                let right = normalizeSample(at: pos + channelBytes)
                peakLevel = max(peakLevel, abs(left), abs(right))
                samples.append(0.5 * (left + right))
            }
            pos += bytesPerFrame
        }

        guard peakLevel.isFinite, samples.allSatisfy(\.isFinite) else {
            throw PhoneMicMeasurementError.nonFiniteSamples
        }
        return (sr, samples, peakLevel)
    }

    public static func analyzeRecording(_ wavData: Data) throws -> PhoneMicAnalysisResult {
        let (sampleRate, samples, peakLevel) = try decodeWAVWithPeak(wavData)
        let durationS = Double(samples.count) / Double(sampleRate)
        let clipped = peakLevel >= clippingThreshold

        let preambleOnset = try findSyncOffsetSamples(samples: samples, sampleRate: sampleRate)
        let noiseStart = preambleOnset + Int((preambleDurationS + preambleGapS + 0.04) * Double(sampleRate))
        let noiseEnd = preambleOnset +
            Int((preambleDurationS + preambleGapS + noiseFloorDurationS - 0.03) * Double(sampleRate))
        let sweepStart = preambleOnset +
            Int((preambleDurationS + preambleGapS + noiseFloorDurationS) * Double(sampleRate))
        let sweepEnd = sweepStart + Int(sweepDurationS * Double(sampleRate))

        guard sweepEnd <= samples.count, noiseStart < noiseEnd else {
            throw PhoneMicMeasurementError.truncatedSweep
        }

        let noiseRms = rms(samples[noiseStart..<noiseEnd])
        let noiseFloorDbfs = dbfs(noiseRms)

        let sweepSlice = Array(samples[sweepStart..<sweepEnd])
        let signalRms = rms(sweepSlice[...])
        let signalRmsDbfs = dbfs(signalRms)
        let snrDb = signalRmsDbfs - noiseFloorDbfs

        var warnings: [String] = []
        if clipped {
            warnings.append("Microphone clipping detected. Lower speaker volume.")
        }
        if snrDb < minSnrDb {
            warnings.append(String(
                format: "Low signal-to-noise ratio (%.1f dB). Reduce room noise or raise speaker volume.",
                snrDb
            ))
        }

        let k = log(sweepEndHz / sweepStartHz)
        let halfThirdOctave = pow(2.0, 1.0 / 6.0)
        var rawDb: [Double] = []
        rawDb.reserveCapacity(bandCentersHz.count)

        for fc in bandCentersHz {
            let fLow = max(sweepStartHz, fc / halfThirdOctave)
            let fHigh = min(sweepEndHz, fc * halfThirdOctave)
            let tLow = sweepDurationS * log(fLow / sweepStartHz) / k
            let tHigh = sweepDurationS * log(fHigh / sweepStartHz) / k
            let iLow = max(0, Int(tLow * Double(sampleRate)))
            let iHigh = min(sweepSlice.count, max(iLow + 32, Int(tHigh * Double(sampleRate))))
            rawDb.append(dbfs(rms(sweepSlice[iLow..<iHigh])))
        }

        let midVals = zip(bandCentersHz, rawDb)
            .filter { $0.0 >= 250.0 && $0.0 <= 1000.0 }
            .map(\.1)
            .sorted()
        let refDb = midVals[midVals.count / 2]
        let relativeDb = rawDb.map { $0 - refDb }
        let smoothedDb = smoothCurve(relativeDb)
        let suggestions = extractSafeResonances(bandsHz: bandCentersHz, relativeDb: relativeDb)

        return PhoneMicAnalysisResult(
            sampleRate: sampleRate,
            durationSeconds: durationS,
            syncOffsetSeconds: Double(preambleOnset) / Double(sampleRate),
            peakLevel: peakLevel,
            clipped: clipped,
            noiseFloorDbfs: noiseFloorDbfs,
            signalRmsDbfs: signalRmsDbfs,
            snrDb: snrDb,
            bandsHz: bandCentersHz,
            rawDb: rawDb,
            relativeDb: relativeDb,
            smoothedDb: smoothedDb,
            suggestions: suggestions,
            warnings: warnings
        )
    }

    public static func isTrustedForCorrection(_ result: PhoneMicAnalysisResult) -> Bool {
        !result.clipped && result.snrDb.isFinite && result.snrDb >= minSnrDb
    }

    public static func averageMeasurements(_ results: [PhoneMicAnalysisResult]) -> PhoneMicAverageResult? {
        let trusted = results.filter(isTrustedForCorrection)
        guard let first = trusted.first else { return nil }
        let count = trusted.count
        var avgRelative: [Double] = []
        avgRelative.reserveCapacity(first.bandsHz.count)
        for idx in 0..<first.bandsHz.count {
            let sum = trusted.reduce(0.0) { $0 + $1.relativeDb[idx] }
            avgRelative.append(sum / Double(count))
        }
        let avgSmoothed = smoothCurve(avgRelative)
        let suggestions = extractSafeResonances(bandsHz: first.bandsHz, relativeDb: avgRelative)
        return PhoneMicAverageResult(
            count: count,
            bandsHz: first.bandsHz,
            averageRelativeDb: avgRelative,
            averageSmoothedDb: avgSmoothed,
            suggestions: suggestions
        )
    }

    // MARK: - Internal Helpers

    private static func fadeEnvelope(index: Int, total: Int, fadeSamples: Int) -> Double {
        guard fadeSamples > 0, total > 0 else { return 1.0 }
        if index < fadeSamples {
            return 0.5 * (1.0 - cos(.pi * Double(index) / Double(fadeSamples)))
        }
        if index >= total - fadeSamples {
            let rem = total - 1 - index
            return 0.5 * (1.0 - cos(.pi * Double(rem) / Double(fadeSamples)))
        }
        return 1.0
    }

    private static func rms(_ slice: ArraySlice<Double>) -> Double {
        guard !slice.isEmpty else { return 0.0 }
        let sumSq = slice.reduce(0.0) { $0 + $1 * $1 }
        return sqrt(sumSq / Double(slice.count))
    }

    private static func dbfs(_ rmsVal: Double) -> Double {
        20.0 * log10(max(rmsVal, 1e-7))
    }

    private static func goertzelMagnitude(_ frame: ArraySlice<Double>, sampleRate: Int, targetHz: Double) -> Double {
        let n = frame.count
        guard n > 0 else { return 0.0 }
        let k = Int(0.5 + (Double(n) * targetHz) / Double(sampleRate))
        let omega = (2.0 * .pi * Double(k)) / Double(n)
        let coeff = 2.0 * cos(omega)
        var q1 = 0.0
        var q2 = 0.0
        for x in frame {
            let q0 = coeff * q1 - q2 + x
            q2 = q1
            q1 = q0
        }
        let real = q1 - q2 * cos(omega)
        let imag = q2 * sin(omega)
        return sqrt(max(0.0, real * real + imag * imag)) / Double(n)
    }

    private static func findSyncOffsetSamples(samples: [Double], sampleRate: Int) throws -> Int {
        let winN = max(64, Int(0.03 * Double(sampleRate)))
        let hopN = max(16, Int(0.005 * Double(sampleRate)))
        let maxSearchN = min(samples.count - winN, Int((sweepDurationS + 3.0) * Double(sampleRate)))
        guard maxSearchN > 0 else {
            throw PhoneMicMeasurementError.tooShort
        }

        var scores: [(start: Int, mag: Double)] = []
        var start = 0
        while start < maxSearchN {
            let mag = goertzelMagnitude(
                samples[start..<(start + winN)],
                sampleRate: sampleRate,
                targetHz: preambleToneHz
            )
            scores.append((start, mag))
            start += hopN
        }

        guard !scores.isEmpty else {
            throw PhoneMicMeasurementError.syncNotDetected
        }

        let sortedMags = scores.map(\.mag).sorted()
        let baseline = sortedMags[sortedMags.count / 4]
        guard let peakEntry = scores.enumerated().max(by: { $0.element.mag < $1.element.mag }),
              peakEntry.element.mag >= max(1e-4, baseline * 3.0) else {
            throw PhoneMicMeasurementError.syncNotDetected
        }

        let threshold = max(baseline * 2.0, peakEntry.element.mag * 0.35)
        var onset = peakEntry.element.start
        for idx in stride(from: peakEntry.offset, through: 0, by: -1) {
            if scores[idx].mag < threshold { break }
            onset = scores[idx].start
        }
        return onset
    }

    private static func smoothCurve(_ values: [Double]) -> [Double] {
        let n = values.count
        guard n >= 3 else { return values }
        var out: [Double] = []
        out.reserveCapacity(n)
        for i in 0..<n {
            var acc = values[i] * 0.5
            var weight = 0.5
            if i - 1 >= 0 {
                acc += values[i - 1] * 0.25
                weight += 0.25
            }
            if i + 1 < n {
                acc += values[i + 1] * 0.25
                weight += 0.25
            }
            out.append(acc / weight)
        }
        return out
    }

    static func extractSafeResonances(bandsHz: [Double], relativeDb: [Double]) -> [PhoneMicSuggestion] {
        var suggestions: [PhoneMicSuggestion] = []
        var lastSelectedIdx = -2
        for (idx, (hz, valDb)) in zip(bandsHz, relativeDb).enumerated() {
            if hz < safeCorrectionMinHz || hz > safeCorrectionMaxHz { continue }
            if idx == lastSelectedIdx + 1 { continue }
            let left = idx > 0 ? relativeDb[idx - 1] : valDb - 1.0
            let right = idx + 1 < relativeDb.count ? relativeDb[idx + 1] : valDb - 1.0
            if valDb >= left, valDb >= right, valDb >= peakThresholdDb {
                let cutDb = max(maxCutDb, -(valDb * 0.75 * 10.0).rounded() / 10.0)
                suggestions.append(
                    PhoneMicSuggestion(
                        frequencyHz: hz,
                        excessDb: valDb,
                        recommendedGainDb: cutDb,
                        qFactor: 4.0
                    )
                )
                lastSelectedIdx = idx
            }
        }
        return suggestions
    }
}
