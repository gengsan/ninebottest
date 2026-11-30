import Foundation
import CoreGraphics
import UIKit

/// 渲染画布抽象。对齐 IPA 的 `DashCanvas` 协议（drawArc / drawLine /
/// drawGradientText / drawRadialGlow / fillLinearGradient 等）。
/// CoreGraphics 实现让主题代码与 UIKit 解耦，也便于单元测试。
protocol DashCanvas {
    func clear(color: DashColor)
    func fillRect(_ rect: DashRect, color: DashColor)
    func fillRoundRect(_ rect: DashRect, radius: CGFloat, color: DashColor)
    func strokeRect(_ rect: DashRect, radius: CGFloat, color: DashColor, width: CGFloat)
    func fillLinearGradient(_ rect: DashRect, from: DashColor, to: DashColor)
    func drawLine(x1: CGFloat, y1: CGFloat, x2: CGFloat, y2: CGFloat, color: DashColor, width: CGFloat)
    func drawPolyline(_ points: [CGPoint], color: DashColor, width: CGFloat)
    func drawArc(cx: CGFloat, cy: CGFloat, radius: CGFloat,
                 startDeg: CGFloat, endDeg: CGFloat, color: DashColor, width: CGFloat)
    func fillCircle(cx: CGFloat, cy: CGFloat, radius: CGFloat, color: DashColor)
    func drawTriangle(_ a: CGPoint, _ b: CGPoint, _ c: CGPoint, color: DashColor)
    func drawText(_ text: String, x: CGFloat, y: CGFloat, size: CGFloat,
                  color: DashColor, align: DashTextAlign, weight: DashFontWeight)
    func drawRadialGlow(cx: CGFloat, cy: CGFloat, radius: CGFloat,
                        inner: DashColor, outer: DashColor)
}

struct DashRect {
    var x: CGFloat
    var y: CGFloat
    var width: CGFloat
    var height: CGFloat

    init(_ x: CGFloat, _ y: CGFloat, _ width: CGFloat, _ height: CGFloat) {
        self.x = x; self.y = y; self.width = width; self.height = height
    }

    var cgRect: CGRect { CGRect(x: x, y: y, width: width, height: height) }
}

struct DashColor {
    var r: CGFloat
    var g: CGFloat
    var b: CGFloat
    var a: CGFloat

    static let black = DashColor(r: 0, g: 0, b: 0, a: 1)
    static let white = DashColor(r: 1, g: 1, b: 1, a: 1)
    static let clear = DashColor(r: 0, g: 0, b: 0, a: 0)

    static func rgb(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat) -> DashColor {
        DashColor(r: r / 255, g: g / 255, b: b / 255, a: 1)
    }

    /// 0xRRGGBB 工厂（1.4.1 设计语言里的十六进制色板直译）。
    static func hex(_ value: UInt32) -> DashColor {
        DashColor(r: CGFloat((value >> 16) & 0xFF) / 255,
                  g: CGFloat((value >> 8) & 0xFF) / 255,
                  b: CGFloat(value & 0xFF) / 255,
                  a: 1)
    }

    var cgColor: CGColor {
        CGColor(red: r, green: g, blue: b, alpha: a)
    }

    func withAlpha(_ alpha: CGFloat) -> DashColor {
        DashColor(r: r, g: g, b: b, a: alpha)
    }
}

enum DashTextAlign {
    case left, center, right
}

enum DashFontWeight {
    case regular, medium, bold
}

/// CoreGraphics 实现。
final class CoreGraphicsDashCanvas: DashCanvas {
    let context: CGContext
    let size: CGSize

    init(context: CGContext, size: CGSize) {
        self.context = context
        self.size = size
    }

    func clear(color: DashColor) {
        context.setFillColor(color.cgColor)
        context.fill(CGRect(origin: .zero, size: size))
    }

    func fillRect(_ rect: DashRect, color: DashColor) {
        context.setFillColor(color.cgColor)
        context.fill(rect.cgRect)
    }

    func fillRoundRect(_ rect: DashRect, radius: CGFloat, color: DashColor) {
        context.setFillColor(color.cgColor)
        let path = CGPath(roundedRect: rect.cgRect, cornerWidth: radius,
                          cornerHeight: radius, transform: nil)
        context.addPath(path)
        context.fillPath()
    }

    func strokeRect(_ rect: DashRect, radius: CGFloat, color: DashColor, width: CGFloat) {
        context.setStrokeColor(color.cgColor)
        context.setLineWidth(width)
        let path = CGPath(roundedRect: rect.cgRect, cornerWidth: radius,
                          cornerHeight: radius, transform: nil)
        context.addPath(path)
        context.strokePath()
    }

    func fillCircle(cx: CGFloat, cy: CGFloat, radius: CGFloat, color: DashColor) {
        context.setFillColor(color.cgColor)
        context.fillEllipse(in: CGRect(x: cx - radius, y: cy - radius,
                                       width: radius * 2, height: radius * 2))
    }

    func drawTriangle(_ a: CGPoint, _ b: CGPoint, _ c: CGPoint, color: DashColor) {
        context.setFillColor(color.cgColor)
        context.beginPath()
        context.move(to: a)
        context.addLine(to: b)
        context.addLine(to: c)
        context.closePath()
        context.fillPath()
    }

    func drawPolyline(_ points: [CGPoint], color: DashColor, width: CGFloat) {
        guard points.count >= 2 else { return }
        context.setStrokeColor(color.cgColor)
        context.setLineWidth(width)
        context.setLineJoin(.round)
        context.setLineCap(.round)
        context.beginPath()
        context.move(to: points[0])
        for p in points.dropFirst() { context.addLine(to: p) }
        context.strokePath()
    }

    func fillLinearGradient(_ rect: DashRect, from: DashColor, to: DashColor) {
        let colors = [from.cgColor, to.cgColor] as CFArray
        guard let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(),
                                        colors: colors, locations: nil) else { return }
        context.drawLinearGradient(gradient,
                                   start: CGPoint(x: rect.x, y: rect.y),
                                   end: CGPoint(x: rect.x + rect.width, y: rect.y + rect.height),
                                   options: [])
    }

    func drawLine(x1: CGFloat, y1: CGFloat, x2: CGFloat, y2: CGFloat,
                  color: DashColor, width: CGFloat) {
        context.setStrokeColor(color.cgColor)
        context.setLineWidth(width)
        context.setLineCap(.round)
        context.beginPath()
        context.move(to: CGPoint(x: x1, y: y1))
        context.addLine(to: CGPoint(x: x2, y: y2))
        context.strokePath()
    }

    func drawArc(cx: CGFloat, cy: CGFloat, radius: CGFloat,
                 startDeg: CGFloat, endDeg: CGFloat, color: DashColor, width: CGFloat) {
        context.setStrokeColor(color.cgColor)
        context.setLineWidth(width)
        context.setLineCap(.round)
        context.addArc(center: CGPoint(x: cx, y: cy), radius: radius,
                       startAngle: startDeg * .pi / 180,
                       endAngle: endDeg * .pi / 180,
                       clockwise: false)
        context.strokePath()
    }

    func drawText(_ text: String, x: CGFloat, y: CGFloat, size: CGFloat,
                  color: DashColor, align: DashTextAlign, weight: DashFontWeight) {
        let uiFont: UIFont
        switch weight {
        case .bold: uiFont = UIFont.boldSystemFont(ofSize: size)
        case .medium: uiFont = UIFont.systemFont(ofSize: size, weight: .medium)
        case .regular: uiFont = UIFont.systemFont(ofSize: size)
        }
        let paragraph = NSMutableParagraphStyle()
        switch align {
        case .left: paragraph.alignment = .left
        case .center: paragraph.alignment = .center
        case .right: paragraph.alignment = .right
        }
        let attrs: [NSAttributedString.Key: Any] = [
            .font: uiFont,
            .foregroundColor: UIColor(red: color.r, green: color.g, blue: color.b, alpha: color.a),
            .paragraphStyle: paragraph,
        ]
        // UIKit 字符串绘制在当前 CGContext 上，坐标系与 UIView 一致，无需手动翻转。
        let textSize = (text as NSString).size(withAttributes: attrs)
        let drawRect: CGRect
        switch align {
        case .left: drawRect = CGRect(x: x, y: y - size, width: textSize.width + 4, height: size * 1.4)
        case .center: drawRect = CGRect(x: x - textSize.width / 2 - 2, y: y - size,
                                        width: textSize.width + 4, height: size * 1.4)
        case .right: drawRect = CGRect(x: x - textSize.width - 2, y: y - size,
                                       width: textSize.width + 4, height: size * 1.4)
        }
        (text as NSString).draw(in: drawRect, withAttributes: attrs)
    }

    func drawRadialGlow(cx: CGFloat, cy: CGFloat, radius: CGFloat,
                        inner: DashColor, outer: DashColor) {
        let colors = [inner.cgColor, outer.cgColor] as CFArray
        guard let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(),
                                        colors: colors, locations: [0, 1]) else { return }
        context.drawRadialGradient(gradient,
                                   startCenter: CGPoint(x: cx, y: cy), startRadius: 0,
                                   endCenter: CGPoint(x: cx, y: cy), endRadius: radius,
                                   options: [])
    }
}
