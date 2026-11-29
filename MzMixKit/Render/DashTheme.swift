import Foundation
import CoreGraphics

/// 主题标识。IPA 内置 8 套，这里实现可验证闭环需要的 3 套 + 简易导航叠加层。
enum DashboardTheme: String, Codable, CaseIterable {
    case daylight = "daylight"
    case hyperdrive = "hyperdrive"
    case aeroNav = "aero_nav"

    var displayName: String {
        switch self {
        case .daylight: return "日光清晰"
        case .hyperdrive: return "超驰"
        case .aeroNav: return "导航竞速"
        }
    }
}

/// Mz MIX 2024 是拼接屏：左侧可投区 + 右侧原厂自绘区。
/// 渲染只写左区，避让右区与顶栏，避免与原厂 UI 打架。
struct MzMixLayout {
    /// 整屏逻辑尺寸（IPA 5 寸仪表为 848×480；Mz MIX 左区为可写子矩形）。
    let canvasWidth: CGFloat
    let canvasHeight: CGFloat
    /// 左侧可写区占整屏宽度比例。需实车截图校准，默认 0.62。
    let writableRatio: CGFloat = 0.62

    var writableRect: DashRect {
        DashRect(0, 0, canvasWidth * writableRatio, canvasHeight)
    }

    /// 顶栏避让高度
    var topSafeInset: CGFloat { canvasHeight * 0.10 }
    /// 底部巡航弹窗避让
    var bottomSafeInset: CGFloat { canvasHeight * 0.12 }

    init(width: CGFloat = 848, height: CGFloat = 480) {
        canvasWidth = width
        canvasHeight = height
    }
}

/// 主题渲染器：把 TelemetrySnapshot 画到 DashCanvas。
struct DashboardRenderer {
    var theme: DashboardTheme
    var layout: MzMixLayout
    var navHUD: NavigationHUDState?
    var navSimpleMode: Bool = false

    func render(snapshot: TelemetrySnapshot, on canvas: DashCanvas) {
        switch theme {
        case .daylight: drawDaylight(snapshot: snapshot, on: canvas)
        case .hyperdrive: drawHyperdrive(snapshot: snapshot, on: canvas)
        case .aeroNav: drawAeroNav(snapshot: snapshot, on: canvas)
        }

        if let nav = navHUD, nav.isActive {
            if navSimpleMode {
                drawAeroSimpleNavViewport(canvas: canvas, nav: nav, snapshot: snapshot)
            } else {
                drawNavHUD(canvas: canvas, nav: nav)
            }
        }
    }

    // MARK: - Daylight（高对比白天可读）

    private func drawDaylight(snapshot: TelemetrySnapshot, on c: DashCanvas) {
        let w = layout.writableRect.width
        let h = layout.writableRect.height
        c.clear(color: .white)
        c.fillRect(DashRect(0, 0, w, h * 0.22), color: .rgb(20, 20, 20))
        c.drawText("Mz MIX", x: 20, y: h * 0.10, size: 22,
                   color: .white, align: .left, weight: .medium)

        let speed = Int(snapshot.speedKmh.rounded())
        c.drawText("\(speed)", x: w / 2, y: h * 0.55, size: h * 0.30,
                   color: .black, align: .center, weight: .bold)
        c.drawText("km/h", x: w / 2, y: h * 0.70, size: 20,
                   color: .rgb(90, 90, 90), align: .center, weight: .regular)

        drawStatusStrip(snapshot: snapshot, on: c, dark: false)
    }

    // MARK: - Hyperdrive（深色功率环）

    private func drawHyperdrive(snapshot: TelemetrySnapshot, on c: DashCanvas) {
        let w = layout.writableRect.width
        let h = layout.writableRect.height
        c.clear(color: .black)

        let cx = w / 2
        let cy = h * 0.52
        let radius = min(w, h) * 0.34
        c.drawArc(cx: cx, cy: cy, radius: radius,
                  startDeg: -210, endDeg: 30, color: .rgb(50, 50, 50), width: 12)

        let power = snapshot.powerReading.watts
        let fraction = min(max(power / 3000, 0), 1)
        if fraction > 0 {
            c.drawArc(cx: cx, cy: cy, radius: radius,
                      startDeg: -210, endDeg: -210 + 240 * CGFloat(fraction),
                      color: fraction > 0.8 ? .rgb(255, 60, 40) : .rgb(0, 200, 160), width: 12)
        }

        let speed = Int(snapshot.speedKmh.rounded())
        c.drawText("\(speed)", x: cx, y: cy + 10, size: h * 0.26,
                   color: .white, align: .center, weight: .bold)
        c.drawText("km/h", x: cx, y: cy + h * 0.13, size: 18,
                   color: .rgb(150, 150, 150), align: .center, weight: .regular)

        drawStatusStrip(snapshot: snapshot, on: c, dark: true)
    }

    // MARK: - Aero Nav（导航竞速，v1.4.1 主题）

    private func drawAeroNav(snapshot: TelemetrySnapshot, on c: DashCanvas) {
        let w = layout.writableRect.width
        let h = layout.writableRect.height
        c.clear(color: .rgb(10, 12, 16))

        c.drawRadialGlow(cx: w * 0.5, cy: h * 0.45, radius: h * 0.5,
                         inner: .rgb(30, 60, 90).withAlpha(0.5),
                         outer: .clear)

        let speed = Int(snapshot.speedKmh.rounded())
        c.drawText("\(speed)", x: w * 0.72, y: h * 0.52, size: h * 0.34,
                   color: .white, align: .center, weight: .bold)
        c.drawText("km/h", x: w * 0.72, y: h * 0.68, size: 18,
                   color: .rgb(140, 160, 180), align: .center, weight: .regular)

        drawPowerBar(snapshot: snapshot, on: c)
        drawStatusStrip(snapshot: snapshot, on: c, dark: true)
    }

    // MARK: - 公共组件

    private func drawStatusStrip(snapshot: TelemetrySnapshot, on c: DashCanvas, dark: Bool) {
        let w = layout.writableRect.width
        let h = layout.writableRect.height
        let fg = dark ? DashColor.white : .rgb(20, 20, 20)
        let y = h - layout.bottomSafeInset * 0.55

        let battery = snapshot.vehicleBatteryPercent.map { "\($0)%" } ?? "--"
        c.drawText(battery, x: 16, y: y, size: 18, color: fg, align: .left, weight: .medium)

        if let range = snapshot.vehicleRangeKm {
            c.drawText("\(Int(range)) km", x: w * 0.5, y: y, size: 18,
                       color: fg, align: .center, weight: .medium)
        }
        if let voltage = snapshot.vehicleBatteryVoltage {
            c.drawText(String(format: "%.1f V", voltage), x: w - 16, y: y, size: 18,
                       color: fg, align: .right, weight: .medium)
        }
    }

    private func drawPowerBar(snapshot: TelemetrySnapshot, on c: DashCanvas) {
        let w = layout.writableRect.width
        let h = layout.writableRect.height
        let x0: CGFloat = 20
        let y0 = h - layout.bottomSafeInset * 0.9
        let barW = w - 40
        c.fillRect(DashRect(x0, y0, barW, 8), color: .rgb(40, 45, 55))
        let fraction = min(max(snapshot.powerReading.watts / 3000, 0), 1)
        c.fillRect(DashRect(x0, y0, barW * CGFloat(fraction), 8),
                   color: snapshot.powerReading.watts < 0 ? .rgb(0, 200, 160) : .rgb(255, 120, 40))
    }

    // MARK: - 导航 HUD（普通模式）

    private func drawNavHUD(canvas: DashCanvas, nav: NavigationHUDState) {
        let w = layout.writableRect.width
        let h = layout.writableRect.height
        let box = DashRect(12, layout.topSafeInset, w * 0.42, h * 0.30)

        canvas.fillRect(box, color: .rgb(0, 0, 0).withAlpha(0.72))
        canvas.drawText(nav.maneuverText, x: box.x + 16, y: box.y + 36,
                        size: 28, color: .white, align: .left, weight: .bold)
        canvas.drawText(nav.nextTurnDistanceText, x: box.x + 16, y: box.y + 76,
                        size: 34, color: .rgb(120, 200, 255), align: .left, weight: .bold)
        if !nav.nextRoadName.isEmpty {
            canvas.drawText(nav.nextRoadName, x: box.x + 16, y: box.y + 106,
                            size: 16, color: .rgb(200, 200, 200), align: .left, weight: .regular)
        }
    }

    // MARK: - v1.4.1 简易导航视口
    //
    // IPA 实证新增：`drawAeroSimpleNavViewport(canvas, box, nav, s, isActive, accent, pal)`
    // 纯黑画布 + 超大发光转向箭头 + 巨幅下个转向距离 + 底部总剩余公里数。
    // 临近终点时合并为「即将到达终点」，避免双行重复数字。

    private func drawAeroSimpleNavViewport(canvas: DashCanvas,
                                            nav: NavigationHUDState,
                                            snapshot: TelemetrySnapshot) {
        let w = layout.writableRect.width
        let h = layout.writableRect.height
        let box = DashRect(8, layout.topSafeInset, w * 0.46, h - layout.topSafeInset - layout.bottomSafeInset)

        canvas.fillRect(box, color: .black)

        if nav.isArriving {
            canvas.drawText("即将到达终点", x: box.x + box.width / 2,
                            y: box.y + box.height * 0.45, size: 36,
                            color: .white, align: .center, weight: .bold)
            return
        }

        // 超大转向箭头（用文字字形近似 IPA 的矢量箭头，避免依赖字体资源）
        canvas.drawText(nav.arrowGlyph, x: box.x + box.width / 2,
                        y: box.y + box.height * 0.38, size: box.height * 0.34,
                        color: .rgb(120, 210, 255), align: .center, weight: .bold)

        canvas.drawText(nav.nextTurnDistanceText, x: box.x + box.width / 2,
                        y: box.y + box.height * 0.68, size: box.height * 0.24,
                        color: .white, align: .center, weight: .bold)

        canvas.drawText(String(format: "剩余 %.1f km", nav.remainingDistanceMeters / 1000),
                        x: box.x + box.width / 2,
                        y: box.y + box.height - 26, size: 20,
                        color: .rgb(180, 180, 180), align: .center, weight: .medium)
    }
}
