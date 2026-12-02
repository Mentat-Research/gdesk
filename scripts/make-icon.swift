#!/usr/bin/env swift
// Draws the GDesk icon and writes it as an .icns file.
//
//   swift scripts/make-icon.swift Resources/GDesk.icns [preview.png]
//
// The mark matches `LogoMark` in Sources/GrokDeskApp/Theme.swift: a warm
// charcoal tile, a cream serif G and an amber text cursor. Change both together.

import AppKit
import CoreText
import SwiftUI

let arguments = CommandLine.arguments
guard arguments.count >= 2 else {
    FileHandle.standardError.write(Data("usage: make-icon.swift <out.icns> [preview.png]\n".utf8))
    exit(2)
}
let output = URL(fileURLWithPath: arguments[1])
let preview = arguments.count > 2 ? URL(fileURLWithPath: arguments[2]) : nil

func color(_ hex: UInt32, _ alpha: CGFloat = 1) -> CGColor {
    CGColor(
        srgbRed: CGFloat((hex >> 16) & 0xFF) / 255,
        green: CGFloat((hex >> 8) & 0xFF) / 255,
        blue: CGFloat(hex & 0xFF) / 255,
        alpha: alpha
    )
}

/// Draws on a 1024 pt canvas using Apple's icon grid: an 824 pt tile with 100 pt margins.
func draw(in context: CGContext) {
    let space = CGColorSpace(name: CGColorSpace.sRGB)!
    let tile = CGRect(x: 100, y: 100, width: 824, height: 824)
    let shape = RoundedRectangle(cornerRadius: 185.4, style: .continuous).path(in: tile).cgPath

    // Soft shadow under the tile.
    context.saveGState()
    context.setShadow(offset: CGSize(width: 0, height: -14), blur: 30, color: color(0x000000, 0.38))
    context.addPath(shape)
    context.setFillColor(color(0x262624))
    context.fillPath()
    context.restoreGState()

    // Tile gradient.
    context.saveGState()
    context.addPath(shape)
    context.clip()
    let fill = CGGradient(
        colorsSpace: space,
        colors: [color(0x403F3A), color(0x1A1A18)] as CFArray,
        locations: [0, 1]
    )!
    context.drawLinearGradient(
        fill,
        start: CGPoint(x: tile.midX, y: tile.maxY),
        end: CGPoint(x: tile.midX, y: tile.minY),
        options: []
    )
    // A faint glow from the top, so the tile is not flat.
    let glow = CGGradient(
        colorsSpace: space,
        colors: [color(0xFFFFFF, 0.10), color(0xFFFFFF, 0)] as CFArray,
        locations: [0, 1]
    )!
    context.drawRadialGradient(
        glow,
        startCenter: CGPoint(x: tile.midX, y: tile.maxY + 60), startRadius: 0,
        endCenter: CGPoint(x: tile.midX, y: tile.maxY + 60), endRadius: 620,
        options: []
    )
    // Rim light: brighter along the top edge.
    context.addPath(shape)
    context.setLineWidth(10)
    context.replacePathWithStrokedPath()
    context.clip()
    let rim = CGGradient(
        colorsSpace: space,
        colors: [color(0xFFFFFF, 0.26), color(0xFFFFFF, 0.03)] as CFArray,
        locations: [0, 1]
    )!
    context.drawLinearGradient(
        rim,
        start: CGPoint(x: tile.midX, y: tile.maxY),
        end: CGPoint(x: tile.midX, y: tile.minY),
        options: []
    )
    context.restoreGState()

    // The G, in the system serif (New York).
    let base = NSFont.systemFont(ofSize: 520, weight: .semibold)
    let descriptor = base.fontDescriptor.withDesign(.serif) ?? base.fontDescriptor
    let font = NSFont(descriptor: descriptor, size: 520) ?? base
    let text = NSAttributedString(string: "G", attributes: [
        .font: font,
        .foregroundColor: NSColor(cgColor: color(0xF5F0E6)) ?? .white,
    ])
    let line = CTLineCreateWithAttributedString(text)
    let glyph = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)

    let cursor = CGSize(width: 60, height: 336)
    let gap: CGFloat = 40
    let total = glyph.width + gap + cursor.width
    let left = tile.midX - total / 2 + 4

    context.saveGState()
    context.setShadow(offset: CGSize(width: 0, height: -6), blur: 14, color: color(0x000000, 0.35))
    context.textPosition = CGPoint(
        x: left - glyph.minX,
        y: tile.midY - glyph.midY
    )
    CTLineDraw(line, context)

    // The cursor.
    let bar = CGRect(
        x: left + glyph.width + gap,
        y: tile.midY - cursor.height / 2,
        width: cursor.width,
        height: cursor.height
    )
    context.addPath(CGPath(roundedRect: bar, cornerWidth: cursor.width / 2, cornerHeight: cursor.width / 2, transform: nil))
    context.setFillColor(color(0xE2AE57))
    context.fillPath()
    context.restoreGState()
}

func png(pixels: Int) -> Data {
    let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels,
        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
        colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
    )!
    rep.size = NSSize(width: pixels, height: pixels)
    NSGraphicsContext.saveGraphicsState()
    let graphics = NSGraphicsContext(bitmapImageRep: rep)!
    NSGraphicsContext.current = graphics
    let context = graphics.cgContext
    context.interpolationQuality = .high
    let scale = CGFloat(pixels) / 1024
    context.scaleBy(x: scale, y: scale)
    draw(in: context)
    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

let iconset = FileManager.default.temporaryDirectory
    .appendingPathComponent("GDesk-\(UUID().uuidString).iconset", isDirectory: true)
try FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: iconset) }

for points in [16, 32, 128, 256, 512] {
    try png(pixels: points).write(to: iconset.appendingPathComponent("icon_\(points)x\(points).png"))
    try png(pixels: points * 2).write(to: iconset.appendingPathComponent("icon_\(points)x\(points)@2x.png"))
}
if let preview {
    try png(pixels: 1024).write(to: preview)
}

let tool = Process()
tool.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
tool.arguments = ["-c", "icns", iconset.path, "-o", output.path]
try tool.run()
tool.waitUntilExit()
guard tool.terminationStatus == 0 else {
    FileHandle.standardError.write(Data("iconutil failed\n".utf8))
    exit(1)
}
print("Wrote \(output.path)")
