import SwiftUI

struct EQGraphView: View {
    let bands: [EQBand]
    let response: EQLinearResponse
    var appliedResponse: EQLinearResponse?
    let gainBinding: (Int) -> Binding<Float>

    private let hPad: CGFloat = 36
    @State private var responsePoints: [AutoEQCurvePoint] = []
    @State private var appliedPoints: [AutoEQCurvePoint] = []

    private var accessibilitySummary: String {
        let activeBands = bands.filter { $0.gain.isFinite && abs($0.gain) >= 0.1 }
        if activeBands.isEmpty {
            return LocalizationManager.shared.localized(.equalizerFlat)
        }
        return activeBands.map { band in
            let freqStr = AudioEngine.shared.formatFrequency(band.frequency)
            let gainStr = AudioEngine.shared.formatGain(band.gain)
            return "\(freqStr): \(gainStr)"
        }.joined(separator: ", ")
    }

    private var displayRange: CGFloat {
        let maxAbsGain = bands.map { abs(CGFloat($0.gain)) }.max() ?? 0
        if maxAbsGain <= 6 { return 6 }
        if maxAbsGain <= 12 { return 12 }
        if maxAbsGain <= 18 { return 18 }
        return 24
    }

    var body: some View {
        GeometryReader { geo in
            ZStack {
                EQGridBackground(hPad: hPad, range: displayRange)
                EQCurveView(
                    samples: responsePoints,
                    width: geo.size.width,
                    height: geo.size.height,
                    hPad: hPad,
                    range: displayRange,
                    isAppliedOverlay: false
                )
                .allowsHitTesting(false)
                if appliedResponse != nil {
                    EQCurveView(
                        samples: appliedPoints,
                        width: geo.size.width,
                        height: geo.size.height,
                        hPad: hPad,
                        range: displayRange,
                        isAppliedOverlay: true
                    )
                    .allowsHitTesting(false)
                }
                EQSlidersOverlay(
                    bands: bands,
                    hPad: hPad,
                    range: displayRange,
                    gainBinding: gainBinding
                )
            }
        }
        .task(id: response) {
            if let points = await plot(response) { responsePoints = points }
        }
        .task(id: appliedResponse) {
            if let appliedResponse, let points = await plot(appliedResponse) {
                appliedPoints = points
            }
        }
        .frame(minHeight: 280)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(Color(red: 0.06, green: 0.04, blue: 0.10).opacity(0.88))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(Color.white.opacity(0.06), lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .accessibilityElement(children: .contain)
        .accessibilityLabel(LocalizationManager.shared.localized(.equalizerCurve))
        .accessibilityValue(accessibilitySummary)
    }

    private func plot(_ response: EQLinearResponse) async -> [AutoEQCurvePoint]? {
        let worker = Task.detached { response.plot() }
        let points = await withTaskCancellationHandler {
            await worker.value
        } onCancel: {
            worker.cancel()
        }
        return Task.isCancelled ? nil : points
    }
}

func eqXFor(freq: Float, width: CGFloat, hPad: CGFloat) -> CGFloat {
    guard freq.isFinite, freq > 0 else { return hPad }
    let logMin = log10(CGFloat(20))
    let logMax = log10(CGFloat(20000))
    let t = (log10(CGFloat(freq)) - logMin) / (logMax - logMin)
    return hPad + t * (width - hPad * 2)
}

let eqGraphVerticalInset: CGFloat = 12

func eqYFor(gain: Float, height: CGFloat, range: CGFloat) -> CGFloat {
    guard gain.isFinite else { return height / 2 }
    let usableHeight = max(0, height - eqGraphVerticalInset * 2)
    return eqGraphVerticalInset + usableHeight / 2 - CGFloat(gain) / (range * 2) * usableHeight
}

struct EQGridBackground: View {
    let hPad: CGFloat
    let range: CGFloat
    private let freqLabels: [Float] = [31.5, 63, 125, 250, 500, 1000, 2000, 4000, 8000, 16000]

    private var gainLines: [Float] {
        let step: Float = range <= 6 ? 3 : 6
        return stride(from: -Float(range), through: Float(range), by: step).map(\.self)
    }

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            let h = geo.size.height

            Canvas { ctx, size in
                for db in gainLines {
                    let y = eqYFor(gain: db, height: size.height, range: range)
                    var path = Path()
                    path.move(to: CGPoint(x: hPad, y: y))
                    path.addLine(to: CGPoint(x: size.width - hPad, y: y))
                    let isCenter = db == 0
                    ctx.stroke(
                        path,
                        with: .color(.secondary.opacity(isCenter ? 0.45 : 0.10)),
                        lineWidth: isCenter ? 1.5 : 0.5
                    )
                }

                for freq in freqLabels {
                    let x = eqXFor(freq: freq, width: size.width, hPad: hPad)
                    var path = Path()
                    path.move(to: CGPoint(x: x, y: 0))
                    path.addLine(to: CGPoint(x: x, y: size.height))
                    ctx.stroke(path, with: .color(.secondary.opacity(0.07)), lineWidth: 0.5)
                }
            }

            ForEach(gainLines, id: \.self) { db in
                let y = eqYFor(gain: db, height: h, range: range)
                Text(db == 0 ? "0 dB" : "\(Int(db))")
                    .font(.system(size: 10, weight: db == 0 ? .semibold : .medium, design: .monospaced))
                    .foregroundColor(.secondary.opacity(db == 0 ? 0.9 : 0.7))
                    .position(x: hPad / 2, y: y)
            }

            ForEach(freqLabels, id: \.self) { freq in
                let x = eqXFor(freq: freq, width: w, hPad: hPad)
                Text(freq >= 1000 ? "\(Int(freq / 1000))k" : "\(Int(freq))")
                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                    .foregroundColor(.secondary.opacity(0.7))
                    .position(x: x, y: h - 8)
            }
        }
    }
}

struct EQCurveView: View {
    let samples: [AutoEQCurvePoint]
    let width: CGFloat
    let height: CGFloat
    let hPad: CGFloat
    let range: CGFloat
    let isAppliedOverlay: Bool

    var body: some View {
        let previewColor = Color(red: 0.25, green: 0.85, blue: 0.95)
        let points = samples.map {
            CGPoint(
                x: eqXFor(freq: Float($0.frequency), width: width, hPad: hPad),
                y: eqYFor(
                    gain: Float(min(range, max(-range, CGFloat($0.gain)))),
                    height: height,
                    range: range
                )
            )
        }
        ZStack {
            if !isAppliedOverlay {
                path(points, fill: true).fill(
                    LinearGradient(
                        colors: [previewColor.opacity(0.18), previewColor.opacity(0.02)],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )
            }
            path(points, fill: false).stroke(
                isAppliedOverlay ? Color.secondary.opacity(0.55) : previewColor,
                style: StrokeStyle(
                    lineWidth: isAppliedOverlay ? 1.5 : 2,
                    lineJoin: .round,
                    dash: isAppliedOverlay ? [5, 4] : []
                )
            )
        }
    }

    private func path(_ points: [CGPoint], fill: Bool) -> Path {
        Path { path in
            guard let first = points.first, let last = points.last else { return }
            if fill {
                path.move(to: CGPoint(x: first.x, y: height / 2))
                path.addLine(to: first)
            } else {
                path.move(to: first)
            }
            path.addLines(Array(points.dropFirst()))
            if fill {
                path.addLine(to: CGPoint(x: last.x, y: height / 2))
                path.closeSubpath()
            }
        }
    }
}

struct EQSlidersOverlay: View {
    let bands: [EQBand]
    let hPad: CGFloat
    let range: CGFloat
    let gainBinding: (Int) -> Binding<Float>

    var body: some View {
        GeometryReader { geo in
            ForEach(bands) { band in
                EQBandHandle(
                    band: band,
                    size: geo.size,
                    hPad: hPad,
                    range: range,
                    gain: gainBinding(band.id)
                )
            }
        }
    }
}

struct EQBandHandle: View {
    let band: EQBand
    let size: CGSize
    let hPad: CGFloat
    let range: CGFloat
    @Binding var gain: Float
    @State private var isDragging = false
    @State private var isHovered = false
    @State private var dragStartGain: Float = 0

    private var handleX: CGFloat {
        eqXFor(freq: band.frequency, width: size.width, hPad: hPad)
    }

    private var handleY: CGFloat {
        eqYFor(gain: gain, height: size.height, range: range)
    }

    private var midY: CGFloat {
        size.height / 2
    }

    private var barTop: CGFloat {
        min(handleY, midY)
    }

    private var barBottom: CGFloat {
        max(handleY, midY)
    }

    private var labelY: CGFloat {
        if handleY < 28 { return handleY + 20 }
        if handleY > size.height - 28 { return handleY - 20 }
        return gain >= 0 ? handleY - 18 : handleY + 18
    }

    private var labelX: CGFloat {
        let halfWidth: CGFloat = 64
        return min(max(handleX, halfWidth), max(halfWidth, size.width - halfWidth))
    }

    private var fillColor: Color {
        if gain == 0 { return Color.secondary.opacity(0.5) }
        return gain > 0 ? AppColors.eqPositiveGain : AppColors.eqNegativeGain
    }

    private var gainText: String {
        gain == 0 ? "0" : String(format: "%+.1f", gain)
    }

    var body: some View {
        ZStack {
            if isHovered || isDragging {
                Rectangle()
                    .fill(Color.white.opacity(0.12))
                    .frame(width: 1)
                    .frame(height: size.height)
                    .position(x: handleX, y: midY)
                    .allowsHitTesting(false)
            }

            if abs(gain) >= 0.1 || isHovered || isDragging {
                Rectangle()
                    .fill(fillColor.opacity(0.55))
                    .frame(width: 2.5, height: max(1, barBottom - barTop))
                    .position(x: handleX, y: (barTop + barBottom) / 2)
                    .allowsHitTesting(false)
            }

            Text("\(AudioEngine.shared.formatFrequency(band.frequency)) · \(gainText)")
                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                .foregroundColor(fillColor)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(
                    Capsule().fill(Color(red: 0.06, green: 0.04, blue: 0.10).opacity(0.9))
                )
                .opacity(isHovered || isDragging ? 1 : 0)
                .animation(.easeOut(duration: 0.15), value: isHovered || isDragging)
                .position(x: labelX, y: labelY)
                .allowsHitTesting(false)

            Circle()
                .fill(fillColor)
                .frame(
                    width: isDragging ? 14 : (isHovered ? 10 : 8),
                    height: isDragging ? 14 : (isHovered ? 10 : 8)
                )
                .overlay(
                    Circle()
                        .stroke(Color.white.opacity(0.3), lineWidth: 1)
                )
                .shadow(color: fillColor.opacity(0.5), radius: isDragging ? 8 : (isHovered ? 4 : 2))
                .animation(.spring(response: 0.2), value: isDragging)
                .animation(.easeOut(duration: 0.15), value: isHovered)
                .position(x: handleX, y: handleY)
                .allowsHitTesting(false)

            Circle()
                .fill(Color.white.opacity(0.001))
                .frame(width: 22, height: 22)
                .contentShape(Circle())
                .onHover { isHovered = $0 }
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            if !isDragging {
                                isDragging = true
                                dragStartGain = gain
                            }
                            let usableHeight = max(1, size.height - eqGraphVerticalInset * 2)
                            let delta = Float(-value.translation.height / usableHeight) * Float(range * 2)
                            gain = min(20, max(-20, dragStartGain + delta))
                        }
                        .onEnded { _ in isDragging = false }
                )
                .position(x: handleX, y: handleY)
        }
        .frame(width: size.width, height: size.height)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(AudioEngine.shared.formatFrequency(band.frequency))
        .accessibilityValue(AudioEngine.shared.formatGain(gain))
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment:
                gain = min(20, gain + 0.5)
            case .decrement:
                gain = max(-20, gain - 0.5)
            @unknown default:
                break
            }
        }
    }
}
