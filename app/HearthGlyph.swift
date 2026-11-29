// Hearth 的标志：房子轮廓 + 中间一簇火苗。App 图标和菜单栏图标共用这套路径。
import AppKit

enum HearthGlyph {
    /// 房子轮廓（单位正方形坐标，y 向上），用描边绘制
    static func housePath(in r: CGRect) -> NSBezierPath {
        func p(_ x: CGFloat, _ y: CGFloat) -> NSPoint { NSPoint(x: r.minX + x * r.width, y: r.minY + y * r.height) }
        let path = NSBezierPath()
        path.move(to: p(0.27, 0.47))
        path.line(to: p(0.27, 0.15))
        path.line(to: p(0.73, 0.15))
        path.line(to: p(0.73, 0.47))
        path.move(to: p(0.12, 0.50))
        path.line(to: p(0.50, 0.84))
        path.line(to: p(0.88, 0.50))
        path.lineCapStyle = .round
        path.lineJoinStyle = .round
        return path
    }

    /// 火苗（填充）
    static func flamePath(in r: CGRect) -> NSBezierPath {
        func p(_ x: CGFloat, _ y: CGFloat) -> NSPoint { NSPoint(x: r.minX + x * r.width, y: r.minY + y * r.height) }
        let path = NSBezierPath()
        path.move(to: p(0.50, 0.22))
        path.curve(to: p(0.375, 0.335), controlPoint1: p(0.43, 0.22), controlPoint2: p(0.375, 0.265))
        path.curve(to: p(0.43, 0.46), controlPoint1: p(0.375, 0.39), controlPoint2: p(0.40, 0.425))
        path.curve(to: p(0.475, 0.405), controlPoint1: p(0.445, 0.44), controlPoint2: p(0.46, 0.42))
        path.curve(to: p(0.53, 0.60), controlPoint1: p(0.48, 0.48), controlPoint2: p(0.51, 0.55))
        path.curve(to: p(0.625, 0.34), controlPoint1: p(0.60, 0.53), controlPoint2: p(0.625, 0.43))
        path.curve(to: p(0.50, 0.22), controlPoint1: p(0.625, 0.265), controlPoint2: p(0.57, 0.22))
        path.close()
        return path
    }

    /// 菜单栏用的单色模板图标
    static func templateImage(size: CGFloat = 18) -> NSImage {
        let img = NSImage(size: NSSize(width: size, height: size), flipped: false) { rect in
            NSColor.black.setStroke()
            NSColor.black.setFill()
            let house = housePath(in: rect)
            house.lineWidth = size * 0.09
            house.stroke()
            flamePath(in: rect).fill()
            return true
        }
        img.isTemplate = true
        return img
    }
}
