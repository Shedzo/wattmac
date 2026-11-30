#!/usr/bin/env swift
import AppKit
import CoreGraphics
import Foundation

// Generates a crisp native macOS squircle AppIcon.icns for WattMac.
let root = URL(fileURLWithPath: CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : FileManager.default.currentDirectoryPath)
let iconsetURL = root.appendingPathComponent("Resources/AppIcon.iconset")
let icnsURL = root.appendingPathComponent("Resources/AppIcon.icns")

try? FileManager.default.removeItem(at: iconsetURL)
try FileManager.default.createDirectory(at: iconsetURL, withIntermediateDirectories: true)

func renderIcon(size: Int) -> Data? {
    let s = CGFloat(size)
    guard let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: size,
        pixelsHigh: size,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    ) else { return nil }

    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    guard let ctx = NSGraphicsContext.current?.cgContext else { return nil }

    let inset = s * 0.08
    let rect = CGRect(x: inset, y: inset, width: s - inset * 2, height: s - inset * 2)
    let corner = rect.width * 0.225

    // Background rounded squircle
    let bgPath = CGPath(roundedRect: rect, cornerWidth: corner, cornerHeight: corner, transform: nil)
    ctx.saveGState()
    ctx.addPath(bgPath)
    ctx.clip()

    let colorSpace = CGColorSpaceCreateDeviceRGB()
    let bgColors = [
        CGColor(red: 0.07, green: 0.11, blue: 0.14, alpha: 1.0),
        CGColor(red: 0.04, green: 0.06, blue: 0.09, alpha: 1.0)
    ] as CFArray
    if let grad = CGGradient(colorsSpace: colorSpace, colors: bgColors, locations: [0.0, 1.0]) {
        ctx.drawLinearGradient(grad, start: CGPoint(x: s / 2, y: s), end: CGPoint(x: s / 2, y: 0), options: [])
    }

    // Subtle emerald glow behind bolt
    let glowColors = [
        CGColor(red: 0.12, green: 0.85, blue: 0.55, alpha: 0.30),
        CGColor(red: 0.12, green: 0.85, blue: 0.55, alpha: 0.0)
    ] as CFArray
    if let glow = CGGradient(colorsSpace: colorSpace, colors: glowColors, locations: [0.0, 1.0]) {
        ctx.drawRadialGradient(
            glow,
            startCenter: CGPoint(x: s * 0.5, y: s * 0.52),
            startRadius: s * 0.02,
            endCenter: CGPoint(x: s * 0.5, y: s * 0.52),
            endRadius: s * 0.40,
            options: []
        )
    }
    ctx.restoreGState()

    // Crisp outer glass rim
    ctx.saveGState()
    ctx.addPath(bgPath)
    ctx.setStrokeColor(CGColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.14))
    ctx.setLineWidth(max(1.0, s * 0.014))
    ctx.strokePath()
    ctx.restoreGState()

    // Crisp luminous emerald-to-cyan lightning bolt emblem
    let bolt = CGMutablePath()
    bolt.move(to: CGPoint(x: s * 0.56, y: s * 0.80))
    bolt.addLine(to: CGPoint(x: s * 0.30, y: s * 0.47))
    bolt.addLine(to: CGPoint(x: s * 0.48, y: s * 0.47))
    bolt.addLine(to: CGPoint(x: s * 0.44, y: s * 0.20))
    bolt.addLine(to: CGPoint(x: s * 0.70, y: s * 0.53))
    bolt.addLine(to: CGPoint(x: s * 0.52, y: s * 0.53))
    bolt.closeSubpath()

    ctx.saveGState()
    ctx.addPath(bolt)
    ctx.clip()
    let boltColors = [
        CGColor(red: 0.32, green: 0.98, blue: 0.68, alpha: 1.0),
        CGColor(red: 0.10, green: 0.78, blue: 0.88, alpha: 1.0)
    ] as CFArray
    if let boltGrad = CGGradient(colorsSpace: colorSpace, colors: boltColors, locations: [0.0, 1.0]) {
        ctx.drawLinearGradient(boltGrad, start: CGPoint(x: s * 0.5, y: s * 0.82), end: CGPoint(x: s * 0.5, y: s * 0.18), options: [])
    }
    ctx.restoreGState()

    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])
}

let specs: [(String, Int)] = [
    ("icon_16x16.png", 16),
    ("icon_16x16@2x.png", 32),
    ("icon_32x32.png", 32),
    ("icon_32x32@2x.png", 64),
    ("icon_128x128.png", 128),
    ("icon_128x128@2x.png", 256),
    ("icon_256x256.png", 256),
    ("icon_256x256@2x.png", 512),
    ("icon_512x512.png", 512),
    ("icon_512x512@2x.png", 1024)
]

for (name, px) in specs {
    if let data = renderIcon(size: px) {
        try data.write(to: iconsetURL.appendingPathComponent(name))
    }
}

let proc = Process()
proc.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
proc.arguments = ["-c", "icns", iconsetURL.path, "-o", icnsURL.path]
try proc.run()
proc.waitUntilExit()
try? FileManager.default.removeItem(at: iconsetURL)
if proc.terminationStatus == 0 {
    print("Generated \(icnsURL.path)")
} else {
    exit(proc.terminationStatus)
}
