#!/usr/bin/env swift
import AppKit

let outputPath = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "background.png"
let pointWidth: CGFloat = 600
let pointHeight: CGFloat = 400

guard let rep = NSBitmapImageRep(
    bitmapDataPlanes: nil,
    pixelsWide: 1200,
    pixelsHigh: 800,
    bitsPerSample: 8,
    samplesPerPixel: 4,
    hasAlpha: true,
    isPlanar: false,
    colorSpaceName: .deviceRGB,
    bytesPerRow: 0,
    bitsPerPixel: 0
) else {
    fputs("Failed to render the DMG background.\n", stderr)
    exit(1)
}
rep.size = NSSize(width: pointWidth, height: pointHeight)

guard let context = NSGraphicsContext(bitmapImageRep: rep) else {
    fputs("Failed to render the DMG background.\n", stderr)
    exit(1)
}

NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = context
context.shouldAntialias = true
context.imageInterpolation = .high
context.cgContext.setShouldAntialias(true)
context.cgContext.setShouldSmoothFonts(true)

let canvas = NSRect(x: 0, y: 0, width: pointWidth, height: pointHeight)
NSColor.white.setFill()
canvas.fill()

guard let background = NSGradient(colors: [
    NSColor(deviceRed: 0.11, green: 0.12, blue: 0.14, alpha: 1.0),
    NSColor(deviceRed: 0.18, green: 0.20, blue: 0.23, alpha: 1.0),
    NSColor(deviceRed: 0.105, green: 0.11, blue: 0.125, alpha: 1.0)
]) else {
    fputs("Failed to render the DMG background.\n", stderr)
    exit(1)
}
background.draw(in: canvas, angle: -90)

func yFromTop(_ top: CGFloat, height: CGFloat) -> CGFloat {
    pointHeight - top - height
}

guard let glass = NSGradient(colors: [
    NSColor(white: 1, alpha: 0.06),
    NSColor(white: 1, alpha: 0.12),
    NSColor(deviceRed: 0.50, green: 0.53, blue: 0.57, alpha: 1),
    NSColor(deviceRed: 0.50, green: 0.53, blue: 0.57, alpha: 1)
]) else {
    fputs("Failed to render the DMG background.\n", stderr)
    exit(1)
}

for (x, top) in [(150, 114), (450, 114), (300, 228)] {
    let rect = NSRect(x: CGFloat(x) - 71, y: yFromTop(CGFloat(top), height: 132), width: 142, height: 132)
    let panel = NSBezierPath(roundedRect: rect, xRadius: 22, yRadius: 22)
    glass.draw(in: panel, angle: -90)
    NSColor(white: 1, alpha: 0.16).setStroke()
    panel.lineWidth = 0.75
    panel.stroke()
}

let headingText = "Install SystemEQ"
let headingAttrs: [NSAttributedString.Key: Any] = [
    .font: NSFont.systemFont(ofSize: 25, weight: .semibold),
    .foregroundColor: NSColor(deviceRed: 0.96, green: 0.97, blue: 0.99, alpha: 1.0),
    .kern: -0.35
]
let heading = NSAttributedString(string: headingText, attributes: headingAttrs)
let headingSize = heading.size()
let headingX = (pointWidth - headingSize.width) / 2
heading.draw(at: NSPoint(x: headingX, y: yFromTop(56, height: headingSize.height)))

let subtitleAttrs: [NSAttributedString.Key: Any] = [
    .font: NSFont.systemFont(ofSize: 12.5, weight: .regular),
    .foregroundColor: NSColor(deviceRed: 0.76, green: 0.79, blue: 0.84, alpha: 1.0),
    .kern: 0.05
]
let subtitle = NSAttributedString(string: "Drag the app to the Applications folder.", attributes: subtitleAttrs)
let subtitleSize = subtitle.size()
subtitle.draw(at: NSPoint(x: (pointWidth - subtitleSize.width) / 2, y: yFromTop(87, height: subtitleSize.height)))

let barCount = 6
let barWidth: CGFloat = 3.0
let barSpacing: CGFloat = 4.2
let barGap: CGFloat = 17.0
let headingMinX = headingX
let headingMaxX = headingX + headingSize.width
let headingCenterTop = 56 + headingSize.height / 2
let headingCenterY = pointHeight - headingCenterTop

let accent = NSColor(deviceRed: 0.20, green: 0.64, blue: 1, alpha: 1)

for i in 0..<barCount {
    let proximity = 1.0 - CGFloat(i) / CGFloat(barCount - 1)
    let height = 4.5 + 11.5 * proximity
    let alpha = 0.15 + 0.62 * proximity
    let color = accent.withAlphaComponent(alpha)
    let leftX = headingMinX - barGap - barWidth - CGFloat(i) * (barWidth + barSpacing)
    let rightX = headingMaxX + barGap + CGFloat(i) * (barWidth + barSpacing)
    let rectY = headingCenterY - height / 2
    color.setFill()
    NSBezierPath(
        roundedRect: NSRect(x: leftX, y: rectY, width: barWidth, height: height),
        xRadius: barWidth / 2,
        yRadius: barWidth / 2
    ).fill()
    NSBezierPath(
        roundedRect: NSRect(x: rightX, y: rectY, width: barWidth, height: height),
        xRadius: barWidth / 2,
        yRadius: barWidth / 2
    ).fill()
}

let arrowY = pointHeight - 166
let arrow = NSBezierPath()
arrow.move(to: NSPoint(x: 251, y: arrowY))
arrow.line(to: NSPoint(x: 349, y: arrowY))
arrow.move(to: NSPoint(x: 331, y: arrowY + 16))
arrow.line(to: NSPoint(x: 349, y: arrowY))
arrow.line(to: NSPoint(x: 331, y: arrowY - 16))
arrow.lineWidth = 5
arrow.lineCapStyle = .round
arrow.lineJoinStyle = .round
accent.setStroke()
arrow.stroke()

NSGraphicsContext.restoreGraphicsState()

guard let png = rep.representation(using: .png, properties: [:]) else {
    fputs("Failed to render the DMG background.\n", stderr)
    exit(1)
}

try png.write(to: URL(fileURLWithPath: outputPath), options: .atomic)
