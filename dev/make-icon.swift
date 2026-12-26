// Draws the DataArm app icon and writes dev/AppIcon.icns.
//
//   swift dev/make-icon.swift                 writes dev/AppIcon.icns
//   swift dev/make-icon.swift --preview DIR   also writes 1024, 128, 32 and 16 px PNGs into DIR
//
// The drawing between BEGIN and END is the one source of truth. `make icon` copies that part to
// Sources/DataArm/App/IconArt.swift, so the welcome logo and the code-drawn fallback icon use the same
// colours and shapes. Edit it here, never in the copy.
//
// Only CoreGraphics and Foundation are used, so it runs with the Command Line Tools alone.

import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

// BEGIN ICON ART
enum IconArt {
    struct RGBA {
        var r: CGFloat, g: CGFloat, b: CGFloat, a: CGFloat
        init(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1) { self.r = r; self.g = g; self.b = b; self.a = a }
        var cg: CGColor { CGColor(srgbRed: r, green: g, blue: b, alpha: a) }
        func with(alpha: CGFloat) -> RGBA { RGBA(r, g, b, alpha) }
    }

    // MARK: Colours

    /// Deep indigo, electric blue, violet: top-left to bottom-right.
    static let tileStops: [(location: CGFloat, color: RGBA)] = [
        (0.0, RGBA(0.11, 0.08, 0.42)),
        (0.5, RGBA(0.16, 0.37, 0.98)),
        (1.0, RGBA(0.55, 0.25, 0.95)),
    ]
    /// Warm bloom in the bottom-left corner, cool glow top-right.
    static let bloomWarm = RGBA(1.0, 0.42, 0.32, 0.95)
    static let bloomCool = RGBA(0.22, 0.85, 1.0, 0.45)
    static let ink = RGBA(0.10, 0.07, 0.36)            // separations and shadows
    static let discTop = RGBA(1.0, 1.0, 1.0)
    static let discBottom = RGBA(0.80, 0.85, 0.99)
    static let lidTop = RGBA(1.0, 1.0, 1.0)
    static let lidBottom = RGBA(0.90, 0.93, 1.0)

    // MARK: Shapes (unit square, origin bottom-left, y up)

    static let discWidth: CGFloat = 0.52
    static let lidHeight: CGFloat = 0.16
    static let bodyHeight: CGFloat = 0.105
    static let pitch: CGFloat = 0.13
    /// Extra room between the top disc and the middle one: the top disc is lifted.
    static let lift: CGFloat = 0.04
    static var discHeight: CGFloat { lidHeight + bodyHeight }
    static var markHeight: CGFloat { 2 * pitch + lift + discHeight }
    static let separation: CGFloat = 0.009
    static let separationSmall: CGFloat = 0.032

    /// Where disc `i` (0 is the top) sits: lower-left corner of its box, and its tilt in radians.
    static func discPlacement(_ i: Int) -> (x: CGFloat, y: CGFloat, tilt: CGFloat) {
        let y0 = (1 - markHeight) / 2 + 0.012
        let xs: [CGFloat] = [0.016, 0, -0.010]
        let tilts: [CGFloat] = [-0.075, 0, 0]
        let ys = [y0 + 2 * pitch + lift, y0 + pitch, y0]
        return ((1 - discWidth) / 2 + xs[i], ys[i], tilts[i])
    }

    /// One disc seen slightly from above: rounded bottom, straight sides, rounded top. Box is `w` by `h`.
    static func discPath(w: CGFloat, lid: CGFloat, body: CGFloat) -> CGPath {
        let path = CGMutablePath()
        let squash = lid / w
        path.move(to: CGPoint(x: 0, y: body + lid / 2))
        path.addLine(to: CGPoint(x: 0, y: lid / 2))
        path.addArc(center: .zero, radius: w / 2, startAngle: .pi, endAngle: 2 * .pi, clockwise: false,
                    transform: CGAffineTransform(translationX: w / 2, y: lid / 2).scaledBy(x: 1, y: squash))
        path.addLine(to: CGPoint(x: w, y: body + lid / 2))
        path.addArc(center: .zero, radius: w / 2, startAngle: 0, endAngle: .pi, clockwise: false,
                    transform: CGAffineTransform(translationX: w / 2, y: body + lid / 2).scaledBy(x: 1, y: squash))
        path.closeSubpath()
        return path
    }

    static func lidPath(w: CGFloat, lid: CGFloat, body: CGFloat) -> CGPath {
        CGPath(ellipseIn: CGRect(x: 0, y: body, width: w, height: lid), transform: nil)
    }

    /// The tile outline: a superellipse, close to the macOS icon shape.
    static func tilePath(in rect: CGRect) -> CGPath {
        let n: CGFloat = 5
        let path = CGMutablePath()
        let steps = 360
        for k in 0...steps {
            let t = CGFloat(k) / CGFloat(steps) * 2 * .pi
            let c = cos(t), s = sin(t)
            let x = rect.midX + rect.width / 2 * (c < 0 ? -1 : 1) * pow(abs(c), 2 / n)
            let y = rect.midY + rect.height / 2 * (s < 0 ? -1 : 1) * pow(abs(s), 2 / n)
            if k == 0 { path.move(to: CGPoint(x: x, y: y)) } else { path.addLine(to: CGPoint(x: x, y: y)) }
        }
        path.closeSubpath()
        return path
    }

    // MARK: Drawing

    private static let space = CGColorSpace(name: CGColorSpace.sRGB)!

    private static func gradient(_ stops: [(CGFloat, RGBA)]) -> CGGradient {
        CGGradient(colorsSpace: space, colors: stops.map { $0.1.cg } as CFArray, locations: stops.map { $0.0 })!
    }

    /// The tile: linear gradient, two soft blooms, a light top edge and a faint bottom shade.
    static func drawTile(_ c: CGContext, rect: CGRect) {
        c.saveGState()
        c.addPath(tilePath(in: rect))
        c.clip()
        c.drawLinearGradient(gradient(tileStops.map { ($0.location, $0.color) }),
                             start: CGPoint(x: rect.minX, y: rect.maxY), end: CGPoint(x: rect.maxX, y: rect.minY), options: [])
        let w = rect.width
        c.drawRadialGradient(gradient([(0, bloomWarm), (1, bloomWarm.with(alpha: 0))]),
                             startCenter: CGPoint(x: rect.minX + 0.10 * w, y: rect.minY + 0.04 * w), startRadius: 0,
                             endCenter: CGPoint(x: rect.minX + 0.10 * w, y: rect.minY + 0.04 * w), endRadius: 0.90 * w, options: [])
        c.drawRadialGradient(gradient([(0, bloomCool), (1, bloomCool.with(alpha: 0))]),
                             startCenter: CGPoint(x: rect.maxX - 0.10 * w, y: rect.maxY - 0.04 * w), startRadius: 0,
                             endCenter: CGPoint(x: rect.maxX - 0.10 * w, y: rect.maxY - 0.04 * w), endRadius: 0.60 * w, options: [])
        // Light on the top edge, shade at the bottom.
        c.drawLinearGradient(gradient([(0, RGBA(1, 1, 1, 0.16)), (1, RGBA(1, 1, 1, 0))]),
                             start: CGPoint(x: 0, y: rect.maxY), end: CGPoint(x: 0, y: rect.maxY - 0.45 * w), options: [])
        c.drawLinearGradient(gradient([(0, RGBA(0, 0, 0.1, 0.14)), (1, RGBA(0, 0, 0.1, 0))]),
                             start: CGPoint(x: 0, y: rect.minY), end: CGPoint(x: 0, y: rect.minY + 0.30 * w), options: [])
        c.restoreGState()
        // A hairline of light just inside the edge.
        c.saveGState()
        c.addPath(tilePath(in: rect.insetBy(dx: 0.004 * w, dy: 0.004 * w)))
        c.setStrokeColor(RGBA(1, 1, 1, 0.16).cg)
        c.setLineWidth(max(0.6, 0.004 * w))
        c.strokePath()
        c.restoreGState()
    }

    /// Three stacked discs, near white, with soft shading and thin separations. Small sizes get thicker
    /// separations and no shadow or inner shading.
    static func drawMark(_ c: CGContext, tile rect: CGRect, simplified: Bool) {
        let w = rect.width
        let dw = discWidth * w, lid = lidHeight * w, body = bodyHeight * w
        let h = lid + body
        let sep = (simplified ? separationSmall : separation) * w
        for i in [2, 1, 0] {
            let p = discPlacement(i)
            c.saveGState()
            c.translateBy(x: rect.minX + p.x * w + dw / 2, y: rect.minY + p.y * w + h / 2)
            c.rotate(by: p.tilt)
            c.translateBy(x: -dw / 2, y: -h / 2)
            let outline = discPath(w: dw, lid: lid, body: body)

            if !simplified {
                c.saveGState()
                c.setShadow(offset: CGSize(width: 0, height: -0.018 * w), blur: 0.045 * w, color: ink.with(alpha: 0.45).cg)
                c.addPath(outline)
                c.setFillColor(discBottom.cg)
                c.fillPath()
                c.restoreGState()
            }
            c.saveGState()
            c.addPath(outline)
            c.clip()
            if simplified {
                c.setFillColor(discTop.cg)
                c.fill(CGRect(x: 0, y: 0, width: dw, height: h))
            } else {
                c.drawLinearGradient(gradient([(0, discTop), (1, discBottom)]),
                                     start: CGPoint(x: 0, y: h), end: CGPoint(x: 0, y: 0), options: [])
            }
            c.restoreGState()
            c.addPath(outline)
            c.setStrokeColor(ink.with(alpha: 0.55).cg)
            c.setLineWidth(sep)
            c.setLineJoin(.round)
            c.strokePath()

            if i == 0 {
                let lidShape = lidPath(w: dw, lid: lid, body: body)
                c.saveGState()
                c.addPath(lidShape)
                c.clip()
                if simplified {
                    c.setFillColor(lidTop.cg)
                    c.fill(CGRect(x: 0, y: body, width: dw, height: lid))
                } else {
                    c.drawLinearGradient(gradient([(0, lidTop), (1, lidBottom)]),
                                         start: CGPoint(x: 0, y: body + lid), end: CGPoint(x: 0, y: body), options: [])
                }
                c.restoreGState()
                c.addPath(lidShape)
                c.setStrokeColor(ink.with(alpha: 0.55).cg)
                c.setLineWidth(sep)
                c.strokePath()
            }
            c.restoreGState()
        }
    }

    /// The whole icon on a square canvas of `size` pixels: tile with the usual margin and a soft drop shadow.
    static func drawCanvas(_ c: CGContext, size: CGFloat) {
        let simplified = size <= 48
        let fraction: CGFloat = size < 64 ? 0.92 : 824.0 / 1024.0
        let side = size * fraction
        let rect = CGRect(x: (size - side) / 2, y: (size - side) / 2, width: side, height: side)
        if size >= 64 {
            c.saveGState()
            c.setShadow(offset: CGSize(width: 0, height: -size * 0.010), blur: size * 0.028, color: RGBA(0, 0, 0.05, 0.32).cg)
            c.addPath(tilePath(in: rect))
            c.setFillColor(tileStops[1].color.cg)
            c.fillPath()
            c.restoreGState()
        }
        drawTile(c, rect: rect)
        drawMark(c, tile: rect, simplified: simplified)
    }
}
// END ICON ART

// MARK: Rendering

func render(pixels: Int) -> CGImage {
    let ctx = CGContext(data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: 0,
                        space: CGColorSpace(name: CGColorSpace.sRGB)!,
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.interpolationQuality = .high
    ctx.setAllowsAntialiasing(true)
    IconArt.drawCanvas(ctx, size: CGFloat(pixels))
    return ctx.makeImage()!
}

func writePNG(_ image: CGImage, to url: URL) {
    guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
        fatalError("cannot write \(url.path)")
    }
    CGImageDestinationAddImage(dest, image, nil)
    guard CGImageDestinationFinalize(dest) else { fatalError("cannot finish \(url.path)") }
}

let devDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
let work = FileManager.default.temporaryDirectory.appendingPathComponent("DataArm-\(UUID().uuidString).iconset")
try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)

let entries: [(String, Int)] = [
    ("icon_16x16", 16), ("icon_16x16@2x", 32),
    ("icon_32x32", 32), ("icon_32x32@2x", 64),
    ("icon_128x128", 128), ("icon_128x128@2x", 256),
    ("icon_256x256", 256), ("icon_256x256@2x", 512),
    ("icon_512x512", 512), ("icon_512x512@2x", 1024),
]
for (name, pixels) in entries {
    writePNG(render(pixels: pixels), to: work.appendingPathComponent("\(name).png"))
}

let output = devDir.appendingPathComponent("AppIcon.icns")
let iconutil = Process()
iconutil.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
iconutil.arguments = ["-c", "icns", work.path, "-o", output.path]
try iconutil.run()
iconutil.waitUntilExit()
guard iconutil.terminationStatus == 0 else { fatalError("iconutil failed") }
print("wrote \(output.path)")

if let i = CommandLine.arguments.firstIndex(of: "--preview"), i + 1 < CommandLine.arguments.count {
    let dir = URL(fileURLWithPath: CommandLine.arguments[i + 1], isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    for px in [1024, 128, 32, 16] {
        writePNG(render(pixels: px), to: dir.appendingPathComponent("icon-\(px).png"))
    }
    print("previews in \(dir.path)")
}
try? FileManager.default.removeItem(at: work)
