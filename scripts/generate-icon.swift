#!/usr/bin/env swift
import AppKit
import Foundation

let outDir = URL(fileURLWithPath: CommandLine.arguments.dropFirst().first ?? "Resources/AppIcon.iconset")
try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

let sizes: [(String, Int)] = [
  ("icon_16x16.png", 16),
  ("icon_16x16@2x.png", 32),
  ("icon_32x32.png", 32),
  ("icon_32x32@2x.png", 64),
  ("icon_128x128.png", 128),
  ("icon_128x128@2x.png", 256),
  ("icon_256x256.png", 256),
  ("icon_256x256@2x.png", 512),
  ("icon_512x512.png", 512),
  ("icon_512x512@2x.png", 1024),
]

func renderIcon(size: Int) -> Data {
  let s = CGFloat(size)
  let rep = NSBitmapImageRep(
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
  )!
  NSGraphicsContext.saveGraphicsState()
  NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)

  // Rounded macOS squircle background
  let inset = s * 0.08
  let rect = NSRect(x: inset, y: inset, width: s - inset * 2, height: s - inset * 2)
  let path = NSBezierPath(roundedRect: rect, xRadius: s * 0.21, yRadius: s * 0.21)
  let gradient = NSGradient(
    starting: NSColor(calibratedRed: 0.16, green: 0.78, blue: 0.42, alpha: 1.0),
    ending: NSColor(calibratedRed: 0.08, green: 0.52, blue: 0.85, alpha: 1.0)
  )!
  gradient.draw(in: path, angle: -45)

  // Subtle top highlight
  NSColor.white.withAlphaComponent(0.16).setStroke()
  path.lineWidth = max(1, s * 0.015)
  path.stroke()

  // Crisp SF Symbol glyph (bubble + mail relay feel)
  let symbolConfig = NSImage.SymbolConfiguration(pointSize: s * 0.44, weight: .semibold)
  if let symbol = NSImage(
    systemSymbolName: "bubble.left.and.text.bubble.right.fill",
    accessibilityDescription: nil
  )?.withSymbolConfiguration(symbolConfig) {
    let tinted = NSImage(size: symbol.size)
    tinted.lockFocus()
    NSColor.white.set()
    let symRect = NSRect(origin: .zero, size: symbol.size)
    symbol.draw(in: symRect)
    symRect.fill(using: .sourceAtop)
    tinted.unlockFocus()

    let drawSize = tinted.size
    let origin = NSPoint(x: (s - drawSize.width) / 2, y: (s - drawSize.height) / 2)
    tinted.draw(in: NSRect(origin: origin, size: drawSize))
  }

  NSGraphicsContext.restoreGraphicsState()
  return rep.representation(using: .png, properties: [:])!
}

for (name, px) in sizes {
  let png = renderIcon(size: px)
  try png.write(to: outDir.appendingPathComponent(name))
}
print("Generated iconset at \(outDir.path)")
