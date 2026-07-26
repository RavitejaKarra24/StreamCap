import AppKit
import Foundation

let arguments = CommandLine.arguments

guard arguments.count == 2 else {
    fputs("Usage: generate-icon.swift OUTPUT.png\n", stderr)
    exit(64)
}

let outputURL = URL(fileURLWithPath: arguments[1])
let canvasSize = CGSize(width: 1024, height: 1024)

guard let bitmap = NSBitmapImageRep(
    bitmapDataPlanes: nil,
    pixelsWide: Int(canvasSize.width),
    pixelsHigh: Int(canvasSize.height),
    bitsPerSample: 8,
    samplesPerPixel: 4,
    hasAlpha: true,
    isPlanar: false,
    colorSpaceName: .deviceRGB,
    bytesPerRow: 0,
    bitsPerPixel: 0
), let graphicsContext = NSGraphicsContext(bitmapImageRep: bitmap) else {
    fputs("Could not create a bitmap for the app icon.\n", stderr)
    exit(1)
}

let previousContext = NSGraphicsContext.current
NSGraphicsContext.current = graphicsContext
defer { NSGraphicsContext.current = previousContext }

let context = graphicsContext.cgContext

context.setAllowsAntialiasing(true)
context.setShouldAntialias(true)

func roundedRect(_ rect: CGRect, radius: CGFloat) -> CGPath {
    CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
}

func fill(_ path: CGPath, color: NSColor) {
    context.addPath(path)
    context.setFillColor(color.cgColor)
    context.fillPath()
}

func stroke(_ path: CGPath, color: NSColor, width: CGFloat) {
    context.addPath(path)
    context.setStrokeColor(color.cgColor)
    context.setLineWidth(width)
    context.setLineJoin(.round)
    context.strokePath()
}

let background = roundedRect(CGRect(x: 52, y: 52, width: 920, height: 920), radius: 214)
context.saveGState()
context.addPath(background)
context.clip()

let gradient = CGGradient(
    colorsSpace: CGColorSpaceCreateDeviceRGB(),
    colors: [
        NSColor(red: 0.035, green: 0.075, blue: 0.19, alpha: 1).cgColor,
        NSColor(red: 0.10, green: 0.18, blue: 0.48, alpha: 1).cgColor,
        NSColor(red: 0.32, green: 0.16, blue: 0.66, alpha: 1).cgColor,
    ] as CFArray,
    locations: [0, 0.52, 1]
)!
context.drawLinearGradient(gradient, start: CGPoint(x: 110, y: 930), end: CGPoint(x: 920, y: 90), options: [])

let glow = CGGradient(
    colorsSpace: CGColorSpaceCreateDeviceRGB(),
    colors: [
        NSColor(red: 0.15, green: 0.88, blue: 1, alpha: 0.34).cgColor,
        NSColor.clear.cgColor,
    ] as CFArray,
    locations: [0, 1]
)!
context.drawRadialGradient(glow, startCenter: CGPoint(x: 245, y: 800), startRadius: 0, endCenter: CGPoint(x: 245, y: 800), endRadius: 560, options: [])
context.restoreGState()

stroke(background, color: NSColor.white.withAlphaComponent(0.16), width: 10)

let display = roundedRect(CGRect(x: 164, y: 324, width: 572, height: 374), radius: 64)
stroke(display, color: .white, width: 38)

context.setLineCap(.round)
context.setStrokeColor(NSColor.white.cgColor)
context.setLineWidth(38)
context.move(to: CGPoint(x: 340, y: 245))
context.addLine(to: CGPoint(x: 560, y: 245))
context.strokePath()

fill(CGPath(ellipseIn: CGRect(x: 760, y: 630, width: 124, height: 124), transform: nil), color: NSColor(red: 1, green: 0.27, blue: 0.34, alpha: 1))
fill(CGPath(ellipseIn: CGRect(x: 786, y: 656, width: 72, height: 72), transform: nil), color: .white)

let cameraTile = roundedRect(CGRect(x: 562, y: 133, width: 312, height: 236), radius: 54)
fill(cameraTile, color: NSColor(red: 0.055, green: 0.10, blue: 0.25, alpha: 0.96))
stroke(cameraTile, color: NSColor(red: 0.31, green: 0.91, blue: 1, alpha: 1), width: 18)

fill(CGPath(ellipseIn: CGRect(x: 655, y: 207, width: 100, height: 100), transform: nil), color: NSColor(red: 0.31, green: 0.91, blue: 1, alpha: 1))
let shoulders = roundedRect(CGRect(x: 615, y: 152, width: 180, height: 86), radius: 48)
fill(shoulders, color: NSColor(red: 0.31, green: 0.91, blue: 1, alpha: 1))

let outputDirectory = outputURL.deletingLastPathComponent()
try FileManager.default.createDirectory(at: outputDirectory, withIntermediateDirectories: true)

guard let pngData = bitmap.representation(using: .png, properties: [:]) else {
    fputs("Could not encode the app icon.\n", stderr)
    exit(1)
}

try pngData.write(to: outputURL, options: .atomic)
