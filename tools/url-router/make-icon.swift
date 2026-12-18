import AppKit
import CoreGraphics
import Foundation

// Renders a crisp macOS-style squircle app icon for URL Router at the requested pixel size.
func renderIcon(size: Int, to path: String) throws {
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
    ) else {
        throw NSError(domain: "make-icon", code: 1)
    }

    NSGraphicsContext.saveGraphicsState()
    guard let ctx = NSGraphicsContext(bitmapImageRep: rep)?.cgContext else {
        throw NSError(domain: "make-icon", code: 2)
    }
    NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)

    ctx.setAllowsAntialiasing(true)
    ctx.setShouldAntialias(true)

    let inset = s * 0.088
    let rect = CGRect(x: inset, y: inset, width: s - inset * 2, height: s - inset * 2)
    let radius = rect.width * 0.225
    let squircle = CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)

    // Outer drop shadow
    ctx.saveGState()
    ctx.setShadow(
        offset: CGSize(width: 0, height: -s * 0.018),
        blur: s * 0.045,
        color: CGColor(red: 0, green: 0, blue: 0, alpha: 0.35)
    )
    ctx.addPath(squircle)
    ctx.setFillColor(CGColor(red: 0.05, green: 0.10, blue: 0.22, alpha: 1.0))
    ctx.fillPath()
    ctx.restoreGState()

    // Clip to squircle
    ctx.saveGState()
    ctx.addPath(squircle)
    ctx.clip()

    let cs = CGColorSpaceCreateDeviceRGB()
    let bgColors = [
        CGColor(red: 0.05, green: 0.09, blue: 0.21, alpha: 1.0),
        CGColor(red: 0.08, green: 0.21, blue: 0.44, alpha: 1.0),
        CGColor(red: 0.06, green: 0.46, blue: 0.58, alpha: 1.0)
    ] as CFArray
    if let grad = CGGradient(colorsSpace: cs, colors: bgColors, locations: [0.0, 0.52, 1.0]) {
        ctx.drawLinearGradient(
            grad,
            start: CGPoint(x: rect.minX, y: rect.minY),
            end: CGPoint(x: rect.maxX, y: rect.maxY),
            options: []
        )
    }

    // Soft top-right radial glow behind GFE destination arrow
    let glowColors = [
        CGColor(red: 0.22, green: 0.94, blue: 0.86, alpha: 0.34),
        CGColor(red: 0.22, green: 0.94, blue: 0.86, alpha: 0.0)
    ] as CFArray
    if let glow = CGGradient(colorsSpace: cs, colors: glowColors, locations: [0.0, 1.0]) {
        let center = CGPoint(x: rect.minX + rect.width * 0.72, y: rect.minY + rect.height * 0.73)
        ctx.drawRadialGradient(
            glow,
            startCenter: center,
            startRadius: 0,
            endCenter: center,
            endRadius: rect.width * 0.52,
            options: []
        )
    }

    // Subtle concentric compass rings
    ctx.setStrokeColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.08))
    ctx.setLineWidth(max(1.0, s * 0.004))
    let mid = CGPoint(x: s * 0.5, y: s * 0.5)
    for frac in [0.23, 0.36] as [CGFloat] {
        let r = rect.width * frac
        ctx.strokeEllipse(in: CGRect(x: mid.x - r, y: mid.y - r, width: r * 2, height: r * 2))
    }

    func pt(_ nx: CGFloat, _ ny: CGFloat) -> CGPoint {
        CGPoint(x: rect.minX + rect.width * nx, y: rect.minY + rect.height * ny)
    }

    // Draw entire forked-route symbol inside ONE transparency layer so shadow is unified & zero seams!
    let strokeW = rect.width * 0.072
    ctx.saveGState()
    ctx.setShadow(
        offset: CGSize(width: 0, height: -s * 0.014),
        blur: s * 0.032,
        color: CGColor(red: 0, green: 0.03, blue: 0.12, alpha: 0.45)
    )
    ctx.beginTransparencyLayer(auxiliaryInfo: nil)

    ctx.setLineCap(.round)
    ctx.setLineJoin(.round)
    ctx.setLineWidth(strokeW)

    // Left branch (local Safari — crisp ice-white, solid alpha so zero internal overlap)
    ctx.setStrokeColor(CGColor(red: 0.90, green: 0.96, blue: 1.0, alpha: 1.0))
    let leftPath = CGMutablePath()
    leftPath.move(to: pt(0.50, 0.23))
    leftPath.addLine(to: pt(0.50, 0.44))
    leftPath.addCurve(to: pt(0.28, 0.72), control1: pt(0.50, 0.56), control2: pt(0.35, 0.65))
    // Arrowhead aligned neatly to upper-left (~135 deg)
    leftPath.move(to: pt(0.27, 0.58))
    leftPath.addLine(to: pt(0.27, 0.73))
    leftPath.addLine(to: pt(0.42, 0.73))
    ctx.addPath(leftPath)
    ctx.strokePath()

    // Right branch (GFE — vivid mint-cyan, starts smoothly from fork point)
    ctx.setStrokeColor(CGColor(red: 0.34, green: 0.98, blue: 0.85, alpha: 1.0))
    let rightPath = CGMutablePath()
    rightPath.move(to: pt(0.50, 0.44))
    rightPath.addCurve(to: pt(0.72, 0.72), control1: pt(0.50, 0.56), control2: pt(0.65, 0.65))
    // Arrowhead aligned neatly to upper-right (~45 deg)
    rightPath.move(to: pt(0.58, 0.73))
    rightPath.addLine(to: pt(0.73, 0.73))
    rightPath.addLine(to: pt(0.73, 0.58))
    ctx.addPath(rightPath)
    ctx.strokePath()

    // Clean white origin ring at bottom of trunk
    let origin = pt(0.50, 0.23)
    let outerR = rect.width * 0.068
    let innerR = rect.width * 0.028
    ctx.setFillColor(CGColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 1.0))
    ctx.fillEllipse(in: CGRect(x: origin.x - outerR, y: origin.y - outerR, width: outerR * 2, height: outerR * 2))
    ctx.setFillColor(CGColor(red: 0.08, green: 0.22, blue: 0.44, alpha: 1.0))
    ctx.fillEllipse(in: CGRect(x: origin.x - innerR, y: origin.y - innerR, width: innerR * 2, height: innerR * 2))

    ctx.endTransparencyLayer()
    ctx.restoreGState()

    // Glass rim highlight
    ctx.addPath(squircle)
    ctx.setLineWidth(max(1.0, s * 0.008))
    ctx.setStrokeColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.22))
    ctx.strokePath()

    ctx.restoreGState()
    NSGraphicsContext.restoreGraphicsState()

    guard let png = rep.representation(using: .png, properties: [:]) else {
        throw NSError(domain: "make-icon", code: 3)
    }
    try png.write(to: URL(fileURLWithPath: path))
}

let args = Array(CommandLine.arguments.dropFirst())
guard args.count == 1 else {
    fputs("Usage: make-icon.swift <output-iconset-dir>\n", stderr)
    exit(2)
}

let outDir = args[0]
try FileManager.default.createDirectory(atPath: outDir, withIntermediateDirectories: true)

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
    try renderIcon(size: px, to: "\(outDir)/\(name)")
}
