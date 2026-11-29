// 生成 Hearth 的 App 图标 PNG（1024×1024）。用法：swiftc make_icon.swift HearthGlyph.swift -o make_icon && ./make_icon out.png
import AppKit

let S: CGFloat = 1024
let out = CommandLine.arguments.dropFirst().first ?? "icon_1024.png"

let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(S), pixelsHigh: Int(S), bitsPerSample: 8,
                           samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                           bytesPerRow: 0, bitsPerPixel: 0)!
NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
let ctx = NSGraphicsContext.current!.cgContext

func hex(_ v: UInt32, _ a: CGFloat = 1) -> NSColor {
    NSColor(srgbRed: CGFloat((v >> 16) & 0xff) / 255, green: CGFloat((v >> 8) & 0xff) / 255, blue: CGFloat(v & 0xff) / 255, alpha: a)
}

// macOS 图标网格：824×824 的圆角方块，四周留白，带一点投影
let tile = CGRect(x: 100, y: 100, width: 824, height: 824)
let tilePath = NSBezierPath(roundedRect: tile, xRadius: 185, yRadius: 185)

ctx.saveGState()
let shadow = NSShadow()
shadow.shadowColor = hex(0x000000, 0.35)
shadow.shadowOffset = NSSize(width: 0, height: -12)
shadow.shadowBlurRadius = 28
shadow.set()
hex(0x1A2136).setFill()
tilePath.fill()
ctx.restoreGState()

// 背景：深夜蓝到暖紫的渐变
ctx.saveGState()
tilePath.addClip()
NSGradient(colors: [hex(0x2B2F55), hex(0x1B1F38), hex(0x14172A)], atLocations: [0, 0.55, 1], colorSpace: .sRGB)!
    .draw(in: tile, angle: -90)
// 炉火在画面下方投出的暖光
let glowCenter = NSPoint(x: tile.midX, y: tile.minY + tile.height * 0.30)
NSGradient(colors: [hex(0xFF8A3D, 0.45), hex(0xFF8A3D, 0.0)])!
    .draw(fromCenter: glowCenter, radius: 0, toCenter: glowCenter, radius: tile.width * 0.55, options: [])
// 顶部一道细高光
NSGradient(colors: [hex(0xFFFFFF, 0.10), hex(0xFFFFFF, 0.0)])!
    .draw(in: CGRect(x: tile.minX, y: tile.maxY - 220, width: tile.width, height: 220), angle: -90)
ctx.restoreGState()

// 图形区域：在方块里居中，略小一圈
let g = tile.insetBy(dx: 120, dy: 120).offsetBy(dx: 0, dy: 6)

// 房子：奶白色描边
let house = HearthGlyph.housePath(in: g)
house.lineWidth = g.width * 0.075
hex(0xF6EFE6).setStroke()
house.stroke()

// 火苗：外发光 + 橙到琥珀渐变
let flame = HearthGlyph.flamePath(in: g)
ctx.saveGState()
let glow = NSShadow()
glow.shadowColor = hex(0xFF9A3C, 0.85)
glow.shadowBlurRadius = 46
glow.shadowOffset = .zero
glow.set()
hex(0xFF8A2E).setFill()
flame.fill()
ctx.restoreGState()
ctx.saveGState()
flame.addClip()
NSGradient(colors: [hex(0xFF5E2B), hex(0xFF9A2E), hex(0xFFD36A)], atLocations: [0, 0.5, 1], colorSpace: .sRGB)!
    .draw(in: flame.bounds, angle: 90)
ctx.restoreGState()

NSGraphicsContext.restoreGraphicsState()
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: out))
print("wrote \(out)")
