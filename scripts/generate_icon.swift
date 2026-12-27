import AppKit
import CoreGraphics
import Foundation

guard CommandLine.arguments.count >= 2 else {
    fputs("Usage: swift generate_icon.swift <output_icns_path> [preview_png_path]\n", stderr)
    exit(1)
}

let icnsURL = URL(fileURLWithPath: CommandLine.arguments[1])
let previewURL: URL? = CommandLine.arguments.count >= 3 ? URL(fileURLWithPath: CommandLine.arguments[2]) : nil

func renderIconPNG(size px: Int) -> Data? {
    let s = CGFloat(px)
    let cs = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    guard let ctx = CGContext(
        data: nil,
        width: px,
        height: px,
        bitsPerComponent: 8,
        bytesPerRow: px * 4,
        space: cs,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else { return nil }

    ctx.setAllowsAntialiasing(true)
    ctx.setShouldAntialias(true)

    let inset = s * 0.085
    let rect = CGRect(x: inset, y: inset, width: s - inset * 2, height: s - inset * 2)
    let cornerRadius = rect.width * 0.225
    let squircle = CGPath(roundedRect: rect, cornerWidth: cornerRadius, cornerHeight: cornerRadius, transform: nil)

    ctx.saveGState()
    ctx.addPath(squircle)
    ctx.clip()

    // Deep midnight aerospace slate gradient
    let bgColors = [
        CGColor(colorSpace: cs, components: [0.06, 0.08, 0.13, 1.0])!,
        CGColor(colorSpace: cs, components: [0.09, 0.14, 0.22, 1.0])!,
        CGColor(colorSpace: cs, components: [0.04, 0.06, 0.10, 1.0])!
    ] as CFArray
    if let grad = CGGradient(colorsSpace: cs, colors: bgColors, locations: [0.0, 0.55, 1.0]) {
        ctx.drawLinearGradient(
            grad,
            start: CGPoint(x: rect.minX, y: rect.maxY),
            end: CGPoint(x: rect.maxX, y: rect.minY),
            options: []
        )
    }

    // Center HUD radial glow
    let center = CGPoint(x: s * 0.5, y: s * 0.5)
    let glowColors = [
        CGColor(colorSpace: cs, components: [0.16, 0.72, 0.98, 0.30])!,
        CGColor(colorSpace: cs, components: [0.16, 0.72, 0.98, 0.0])!
    ] as CFArray
    if let rGrad = CGGradient(colorsSpace: cs, colors: glowColors, locations: [0.0, 1.0]) {
        ctx.drawRadialGradient(rGrad, startCenter: center, startRadius: 0, endCenter: center, endRadius: rect.width * 0.48, options: [])
    }

    // Dashed radar ring
    let ringR = rect.width * 0.36
    ctx.setStrokeColor(CGColor(colorSpace: cs, components: [0.22, 0.78, 0.98, 0.48])!)
    ctx.setLineWidth(max(1.0, s * 0.012))
    ctx.setLineDash(phase: 0, lengths: [s * 0.035, s * 0.022])
    ctx.strokeEllipse(in: CGRect(x: center.x - ringR, y: center.y - ringR, width: ringR * 2, height: ringR * 2))
    ctx.setLineDash(phase: 0, lengths: [])

    // 4 Corner Lock-On Tracking Brackets
    let bSize = rect.width * 0.58
    let bRect = CGRect(x: center.x - bSize * 0.5, y: center.y - bSize * 0.5, width: bSize, height: bSize)
    let bLen = bSize * 0.22
    ctx.setStrokeColor(CGColor(colorSpace: cs, components: [0.25, 0.84, 1.0, 0.96])!)
    ctx.setLineWidth(max(1.5, s * 0.024))
    ctx.setLineCap(.round)
    ctx.setLineJoin(.round)

    let brackets: [(CGPoint, CGPoint, CGPoint)] = [
        (CGPoint(x: bRect.minX, y: bRect.maxY - bLen), CGPoint(x: bRect.minX, y: bRect.maxY), CGPoint(x: bRect.minX + bLen, y: bRect.maxY)),
        (CGPoint(x: bRect.maxX - bLen, y: bRect.maxY), CGPoint(x: bRect.maxX, y: bRect.maxY), CGPoint(x: bRect.maxX, y: bRect.maxY - bLen)),
        (CGPoint(x: bRect.maxX, y: bRect.minY + bLen), CGPoint(x: bRect.maxX, y: bRect.minY), CGPoint(x: bRect.maxX - bLen, y: bRect.minY)),
        (CGPoint(x: bRect.minX + bLen, y: bRect.minY), CGPoint(x: bRect.minX, y: bRect.minY), CGPoint(x: bRect.minX, y: bRect.minY + bLen))
    ]
    for (p1, p2, p3) in brackets {
        ctx.move(to: p1); ctx.addLine(to: p2); ctx.addLine(to: p3)
    }
    ctx.strokePath()

    // Pure X/Y Axis Ticks (Amber)
    let tickIn = ringR * 0.84
    let tickOut = ringR * 1.13
    ctx.setStrokeColor(CGColor(colorSpace: cs, components: [0.98, 0.68, 0.16, 0.94])!)
    ctx.setLineWidth(max(1.2, s * 0.018))
    let ticks: [(CGPoint, CGPoint)] = [
        (CGPoint(x: center.x - tickOut, y: center.y), CGPoint(x: center.x - tickIn, y: center.y)),
        (CGPoint(x: center.x + tickIn, y: center.y), CGPoint(x: center.x + tickOut, y: center.y)),
        (CGPoint(x: center.x, y: center.y - tickOut), CGPoint(x: center.x, y: center.y - tickIn)),
        (CGPoint(x: center.x, y: center.y + tickIn), CGPoint(x: center.x, y: center.y + tickOut))
    ]
    for (a, b) in ticks { ctx.move(to: a); ctx.addLine(to: b) }
    ctx.strokePath()

    // Crisp Delta-Wing Fighter Jet Silhouette
    ctx.saveGState()
    ctx.translateBy(x: center.x, y: center.y)
    ctx.rotate(by: -0.35)
    let j = rect.width * 0.255
    let jet = CGMutablePath()
    jet.move(to: CGPoint(x: 0, y: j * 1.05))
    jet.addLine(to: CGPoint(x: j * 0.16, y: j * 0.42))
    jet.addLine(to: CGPoint(x: j * 0.92, y: -j * 0.26))
    jet.addLine(to: CGPoint(x: j * 0.86, y: -j * 0.46))
    jet.addLine(to: CGPoint(x: j * 0.24, y: -j * 0.36))
    jet.addLine(to: CGPoint(x: j * 0.48, y: -j * 0.78))
    jet.addLine(to: CGPoint(x: j * 0.40, y: -j * 0.92))
    jet.addLine(to: CGPoint(x: j * 0.14, y: -j * 0.76))
    jet.addLine(to: CGPoint(x: 0, y: -j * 0.84))
    jet.addLine(to: CGPoint(x: -j * 0.14, y: -j * 0.76))
    jet.addLine(to: CGPoint(x: -j * 0.40, y: -j * 0.92))
    jet.addLine(to: CGPoint(x: -j * 0.48, y: -j * 0.78))
    jet.addLine(to: CGPoint(x: -j * 0.24, y: -j * 0.36))
    jet.addLine(to: CGPoint(x: -j * 0.86, y: -j * 0.46))
    jet.addLine(to: CGPoint(x: -j * 0.92, y: -j * 0.26))
    jet.addLine(to: CGPoint(x: -j * 0.16, y: j * 0.42))
    jet.closeSubpath()

    ctx.setFillColor(CGColor(colorSpace: cs, components: [0.95, 0.98, 1.0, 0.97])!)
    ctx.addPath(jet)
    ctx.fillPath()

    let canopy = CGRect(x: -j * 0.065, y: j * 0.18, width: j * 0.13, height: j * 0.36)
    ctx.setFillColor(CGColor(colorSpace: cs, components: [0.10, 0.56, 0.86, 0.95])!)
    ctx.fillEllipse(in: canopy)
    ctx.restoreGState()

    // Subtle 10-bit Log S-curve ribbon tucked cleanly along bottom edge
    if px >= 64 {
        let curvePath = CGMutablePath()
        let x0 = rect.minX + rect.width * 0.18
        let x1 = rect.maxX - rect.width * 0.18
        let yBase = rect.minY + rect.height * 0.055
        curvePath.move(to: CGPoint(x: x0, y: yBase))
        curvePath.addCurve(
            to: CGPoint(x: x1, y: yBase + rect.height * 0.038),
            control1: CGPoint(x: x0 + (x1 - x0) * 0.35, y: yBase),
            control2: CGPoint(x: x0 + (x1 - x0) * 0.65, y: yBase + rect.height * 0.038)
        )
        ctx.setStrokeColor(CGColor(colorSpace: cs, components: [0.98, 0.68, 0.16, 0.72])!)
        ctx.setLineWidth(max(1.2, s * 0.013))
        ctx.setLineCap(.round)
        ctx.addPath(curvePath)
        ctx.strokePath()
    }

    ctx.restoreGState()
    ctx.addPath(squircle)
    ctx.setStrokeColor(CGColor(colorSpace: cs, components: [1.0, 1.0, 1.0, 0.18])!)
    ctx.setLineWidth(max(1.0, s * 0.01))
    ctx.strokePath()

    guard let cgImg = ctx.makeImage() else { return nil }
    let rep = NSBitmapImageRep(cgImage: cgImg)
    return rep.representation(using: .png, properties: [:])
}

// Assemble native Apple ICNS container directly (PNG-backed chunks supported since macOS 10.7+)
let icnsEntries: [(String, Int)] = [
    ("icp4", 16),
    ("icp5", 32),
    ("ic11", 32),   // 16x16@2x
    ("icp6", 64),
    ("ic12", 64),   // 32x32@2x
    ("ic07", 128),
    ("ic13", 256),  // 128x128@2x
    ("ic08", 256),
    ("ic14", 512),  // 256x256@2x
    ("ic09", 512),
    ("ic10", 1024)  // 512x512@2x
]

var pngCache: [Int: Data] = [:]
var body = Data()

for (fourCC, px) in icnsEntries {
    let png: Data
    if let cached = pngCache[px] {
        png = cached
    } else {
        guard let rendered = renderIconPNG(size: px) else {
            fputs("Failed to render \(px)px icon\n", stderr)
            exit(1)
        }
        pngCache[px] = rendered
        png = rendered
    }
    var chunkLen = UInt32(png.count + 8).bigEndian
    body.append(fourCC.data(using: .ascii)!)
    withUnsafeBytes(of: &chunkLen) { body.append(contentsOf: $0) }
    body.append(png)
}

var icns = Data()
icns.append("icns".data(using: .ascii)!)
var totalLen = UInt32(body.count + 8).bigEndian
withUnsafeBytes(of: &totalLen) { icns.append(contentsOf: $0) }
icns.append(body)

try FileManager.default.createDirectory(at: icnsURL.deletingLastPathComponent(), withIntermediateDirectories: true)
try icns.write(to: icnsURL)

if let previewURL, let p512 = pngCache[512] {
    try p512.write(to: previewURL)
}

print("Generated native AppIcon.icns (\(icns.count) bytes) at \(icnsURL.path)")
