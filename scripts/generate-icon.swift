import AppKit
import Foundation

let outputPath = CommandLine.arguments.dropFirst().first ?? "Assets/IceMagicPanel-icon-master.png"
let outputURL = URL(fileURLWithPath: outputPath)
let canvasSize = NSSize(width: 1024, height: 1024)

try FileManager.default.createDirectory(
    at: outputURL.deletingLastPathComponent(),
    withIntermediateDirectories: true
)

let bitmap = NSBitmapImageRep(
    bitmapDataPlanes: nil,
    pixelsWide: Int(canvasSize.width),
    pixelsHigh: Int(canvasSize.height),
    bitsPerSample: 8,
    samplesPerPixel: 4,
    hasAlpha: true,
    isPlanar: false,
    colorSpaceName: .deviceRGB,
    bitmapFormat: .alphaFirst,
    bytesPerRow: 0,
    bitsPerPixel: 0
)!

let context = NSGraphicsContext(bitmapImageRep: bitmap)!
NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = context

let bounds = NSRect(origin: .zero, size: canvasSize)
let tile = bounds.insetBy(dx: 46, dy: 46)
let tilePath = NSBezierPath(roundedRect: tile, xRadius: 214, yRadius: 214)

let backdrop = NSGradient(colors: [
    NSColor(calibratedRed: 0.34, green: 0.79, blue: 0.90, alpha: 1),
    NSColor(calibratedRed: 0.09, green: 0.34, blue: 0.60, alpha: 1)
])!
backdrop.draw(in: tilePath, angle: -55)

NSColor.white.withAlphaComponent(0.18).setStroke()
tilePath.lineWidth = 20
tilePath.stroke()

let gloss = NSBezierPath(roundedRect: NSRect(x: 118, y: 520, width: 788, height: 290), xRadius: 148, yRadius: 148)
NSColor.white.withAlphaComponent(0.12).setFill()
gloss.fill()

if let snowflake = NSImage(
    systemSymbolName: "snowflake",
    accessibilityDescription: "IceMagicPanel"
)?.withSymbolConfiguration(.init(pointSize: 540, weight: .medium)) {
    let symbolRect = NSRect(x: 242, y: 242, width: 540, height: 540)
    snowflake.draw(in: symbolRect, from: .zero, operation: .sourceOver, fraction: 1)
}

NSGraphicsContext.restoreGraphicsState()

guard let pngData = bitmap.representation(using: .png, properties: [:]) else {
    throw CocoaError(.fileWriteUnknown)
}
try pngData.write(to: outputURL)
