import AppKit
import CoreGraphics

let size: CGFloat = 1024
let cs = CGColorSpace(name: CGColorSpace.sRGB)!
let ctx = CGContext(data: nil, width: Int(size), height: Int(size), bitsPerComponent: 8, bytesPerRow: 0, space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
func color(_ hex: UInt32, _ a: CGFloat = 1) -> CGColor {
    CGColor(colorSpace: cs, components: [CGFloat((hex >> 16) & 255) / 255, CGFloat((hex >> 8) & 255) / 255, CGFloat(hex & 255) / 255, a])!
}
// Base no formato dos ícones do macOS: quadrado arredondado de 824 pt com margem.
let base = CGRect(x: 100, y: 100, width: 824, height: 824)
let basePath = CGPath(roundedRect: base, cornerWidth: 185, cornerHeight: 185, transform: nil)
ctx.saveGState()
ctx.setShadow(offset: CGSize(width: 0, height: -10), blur: 24, color: color(0x000000, 0.30))
ctx.addPath(basePath); ctx.setFillColor(color(0x1B2A4A)); ctx.fillPath()
ctx.restoreGState()
ctx.saveGState()
ctx.addPath(basePath); ctx.clip()
let bg = CGGradient(colorsSpace: cs, colors: [color(0x2B4C8C), color(0x16203A)] as CFArray, locations: [0, 1])!
ctx.drawLinearGradient(bg, start: CGPoint(x: 512, y: 924), end: CGPoint(x: 512, y: 100), options: [])
ctx.restoreGState()

// Uma foto: moldura branca com uma paisagem simples.
func card(center: CGPoint, angle: CGFloat, w: CGFloat, h: CGFloat, front: Bool) {
    ctx.saveGState()
    ctx.translateBy(x: center.x, y: center.y)
    ctx.rotate(by: angle * .pi / 180)
    let rect = CGRect(x: -w / 2, y: -h / 2, width: w, height: h)
    ctx.setShadow(offset: CGSize(width: 0, height: -8), blur: 22, color: color(0x000000, 0.35))
    ctx.addPath(CGPath(roundedRect: rect, cornerWidth: 34, cornerHeight: 34, transform: nil))
    ctx.setFillColor(color(front ? 0xFFFFFF : 0xDDE4F2)); ctx.fillPath()
    ctx.setShadow(offset: .zero, blur: 0, color: nil)
    let inner = rect.insetBy(dx: 26, dy: 26)
    ctx.addPath(CGPath(roundedRect: inner, cornerWidth: 16, cornerHeight: 16, transform: nil)); ctx.clip()
    if front {
        let sky = CGGradient(colorsSpace: cs, colors: [color(0xFFB45C), color(0xFF7A6B), color(0xB85BA8)] as CFArray, locations: [0, 0.55, 1])!
        ctx.drawLinearGradient(sky, start: CGPoint(x: 0, y: inner.minY), end: CGPoint(x: 0, y: inner.maxY), options: [])
        // sol
        ctx.setFillColor(color(0xFFF1C2)); ctx.fillEllipse(in: CGRect(x: inner.minX + inner.width * 0.58, y: inner.minY + inner.height * 0.50, width: 92, height: 92))
        // montanhas
        ctx.setFillColor(color(0x3A2E6B))
        ctx.move(to: CGPoint(x: inner.minX, y: inner.minY)); ctx.addLine(to: CGPoint(x: inner.minX, y: inner.minY + inner.height * 0.30))
        ctx.addLine(to: CGPoint(x: inner.minX + inner.width * 0.30, y: inner.minY + inner.height * 0.62))
        ctx.addLine(to: CGPoint(x: inner.minX + inner.width * 0.52, y: inner.minY + inner.height * 0.34))
        ctx.addLine(to: CGPoint(x: inner.minX + inner.width * 0.72, y: inner.minY + inner.height * 0.50))
        ctx.addLine(to: CGPoint(x: inner.maxX, y: inner.minY + inner.height * 0.24))
        ctx.addLine(to: CGPoint(x: inner.maxX, y: inner.minY)); ctx.closePath(); ctx.fillPath()
        ctx.setFillColor(color(0x241B4A))
        ctx.move(to: CGPoint(x: inner.minX, y: inner.minY)); ctx.addLine(to: CGPoint(x: inner.minX, y: inner.minY + inner.height * 0.14))
        ctx.addLine(to: CGPoint(x: inner.minX + inner.width * 0.45, y: inner.minY + inner.height * 0.26))
        ctx.addLine(to: CGPoint(x: inner.maxX, y: inner.minY + inner.height * 0.10))
        ctx.addLine(to: CGPoint(x: inner.maxX, y: inner.minY)); ctx.closePath(); ctx.fillPath()
    } else {
        ctx.setFillColor(color(0x9FB0D0)); ctx.fill(inner)
    }
    ctx.restoreGState()
}
card(center: CGPoint(x: 440, y: 540), angle: 14, w: 470, h: 380, front: false)
card(center: CGPoint(x: 590, y: 545), angle: -11, w: 470, h: 380, front: false)
card(center: CGPoint(x: 512, y: 520), angle: 0, w: 520, h: 420, front: true)

// Estrela: a escolhida.
func star(center: CGPoint, outer: CGFloat, inner: CGFloat) -> CGPath {
    let p = CGMutablePath()
    for i in 0..<10 {
        let r = i % 2 == 0 ? outer : inner
        let a = CGFloat(i) * .pi / 5 + .pi / 2
        let pt = CGPoint(x: center.x + cos(a) * r, y: center.y + sin(a) * r)
        if i == 0 { p.move(to: pt) } else { p.addLine(to: pt) }
    }
    p.closeSubpath(); return p
}
let badge = CGPoint(x: 742, y: 318)
ctx.saveGState()
ctx.setShadow(offset: CGSize(width: 0, height: -6), blur: 18, color: color(0x000000, 0.4))
ctx.setFillColor(color(0x16203A)); ctx.fillEllipse(in: CGRect(x: badge.x - 112, y: badge.y - 112, width: 224, height: 224))
ctx.restoreGState()
ctx.setFillColor(color(0xFFC83D)); ctx.fillEllipse(in: CGRect(x: badge.x - 96, y: badge.y - 96, width: 192, height: 192))
ctx.setLineJoin(.round)
let s = star(center: CGPoint(x: badge.x, y: badge.y - 2), outer: 62, inner: 27)
ctx.addPath(s); ctx.setFillColor(color(0xFFFFFF)); ctx.setStrokeColor(color(0xFFFFFF)); ctx.setLineWidth(10); ctx.drawPath(using: .fillStroke)

let image = ctx.makeImage()!
let out = CommandLine.arguments[1]
func write(_ px: Int, _ name: String) {
    let c = CGContext(data: nil, width: px, height: px, bitsPerComponent: 8, bytesPerRow: 0, space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    c.interpolationQuality = .high
    c.draw(image, in: CGRect(x: 0, y: 0, width: px, height: px))
    let rep = NSBitmapImageRep(cgImage: c.makeImage()!)
    try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: out + "/" + name))
}
for px in [16, 32, 64, 128, 256, 512, 1024] { write(px, "icon_\(px).png") }
