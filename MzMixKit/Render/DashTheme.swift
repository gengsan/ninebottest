import Foundation
import CoreGraphics

/// 主题标识。对齐 NinebotDash v1.4.1 的 10 套主题
/// （cyber / track / daylight / bmw / hyper / firefly / blade / kinetik / cockpit / navhud）。
enum DashboardTheme: String, Codable, CaseIterable {
    case daylight
    case hyperdrive
    case aeroNav = "aero_nav"
    case cyber
    case track
    case bmw
    case firefly
    case blade
    case kinetik
    case cockpit

    var displayName: String {
        switch self {
        case .daylight: return "日光清晰"
        case .hyperdrive: return "超驰"
        case .aeroNav: return "导航竞速"
        case .cyber: return "赛博"
        case .track: return "赛道"
        case .bmw: return "运动蓝"
        case .firefly: return "萤火"
        case .blade: return "刀锋"
        case .kinetik: return "动能"
        case .cockpit: return "虚拟座舱"
        }
    }

    /// 1.4.1 视觉规范（从原包面板与主题函数提取的设计语言）：
    /// 深海军蓝底 / 面板色 / 天蓝 accent / 绿 / 琥珀。
    var spec: ThemeSpec {
        switch self {
        case .daylight:
            return ThemeSpec(palette: .daylight, composition: .clean, showTicks: false,
                             showGrid: false, showSparkline: false, glow: 0)
        case .hyperdrive:
            return ThemeSpec(palette: ThemePalette(
                bg: .hex(0x000000), text: .white, muted: .hex(0x969696),
                accent: .hex(0x10b981), accent2: .hex(0x0ea5e9), danger: .hex(0xff3c28),
                glow: .hex(0x10b981), arcTrack: .hex(0x2d3237), tick: .hex(0x464b50)),
                composition: .centerGauge, showTicks: true, showGrid: false,
                showSparkline: true, glow: 0.22)
        case .aeroNav:
            return ThemeSpec(palette: ThemePalette(
                bg: .hex(0x080c14), text: .white, muted: .hex(0x94a3b8),
                accent: .hex(0x0ea5e9), accent2: .hex(0xf59e0b), danger: .hex(0xff503c),
                glow: .hex(0x13203b), arcTrack: .hex(0x1e293b), tick: .hex(0x334155)),
                composition: .rightSpeed, showTicks: false, showGrid: false,
                showSparkline: true, glow: 0.85)
        case .cyber:
            return ThemeSpec(palette: ThemePalette(
                bg: .hex(0x000000), text: .white, muted: .hex(0x8aa0b8),
                accent: .hex(0x22d3ee), accent2: .hex(0xf472b6), danger: .hex(0xf43f5e),
                glow: .hex(0xf472b6), arcTrack: .hex(0x1b2330), tick: .hex(0x3b2f4a)),
                composition: .centerGauge, showTicks: true, showGrid: true,
                showSparkline: true, glow: 0.30)
        case .track:
            return ThemeSpec(palette: ThemePalette(
                bg: .hex(0x0c0c0e), text: .white, muted: .hex(0x9ca3af),
                accent: .hex(0xf59e0b), accent2: .hex(0xef4444), danger: .hex(0xef4444),
                glow: .hex(0xf59e0b), arcTrack: .hex(0x26262b), tick: .hex(0x3f3f46)),
                composition: .centerGauge, showTicks: true, showGrid: false,
                showSparkline: true, glow: 0.18)
        case .bmw:
            return ThemeSpec(palette: ThemePalette(
                bg: .hex(0x0b1c33), text: .white, muted: .hex(0x9fb3cc),
                accent: .hex(0x16b0e0), accent2: .hex(0xe63946), danger: .hex(0xe63946),
                glow: .hex(0x16b0e0), arcTrack: .hex(0x14304f), tick: .hex(0x1f4468)),
                composition: .rightSpeed, showTicks: false, showGrid: false,
                showSparkline: true, glow: 0.50)
        case .firefly:
            return ThemeSpec(palette: ThemePalette(
                bg: .hex(0x060810), text: .hex(0xfffbeb), muted: .hex(0xa8a29e),
                accent: .hex(0xfbbf24), accent2: .hex(0xfde68a), danger: .hex(0xf87171),
                glow: .hex(0xfbbf24), arcTrack: .hex(0x292018), tick: .hex(0x4a3a22)),
                composition: .rightSpeed, showTicks: false, showGrid: false,
                showSparkline: true, glow: 0.55)
        case .blade:
            return ThemeSpec(palette: ThemePalette(
                bg: .hex(0x0a0e12), text: .white, muted: .hex(0x94a3b8),
                accent: .hex(0x7dd3fc), accent2: .hex(0xcbd5e1), danger: .hex(0xfb7185),
                glow: .hex(0x7dd3fc), arcTrack: .hex(0x1c242c), tick: .hex(0x2f3a45)),
                composition: .rightSpeed, showTicks: false, showGrid: false,
                showSparkline: true, glow: 0.40)
        case .kinetik:
            return ThemeSpec(palette: ThemePalette(
                bg: .hex(0x05070a), text: .white, muted: .hex(0x86a3a0),
                accent: .hex(0xa3e635), accent2: .hex(0x10b981), danger: .hex(0xf87171),
                glow: .hex(0xa3e635), arcTrack: .hex(0x1d2417), tick: .hex(0x33402a)),
                composition: .centerGauge, showTicks: true, showGrid: false,
                showSparkline: true, glow: 0.25)
        case .cockpit:
            return ThemeSpec(palette: ThemePalette(
                bg: .hex(0x08090c), text: .white, muted: .hex(0x94a3b8),
                accent: .hex(0xfb923c), accent2: .hex(0x60a5fa), danger: .hex(0xef4444),
                glow: .hex(0xfb923c), arcTrack: .hex(0x22262e), tick: .hex(0x3a4149)),
                composition: .centerGauge, showTicks: true, showGrid: false,
                showSparkline: false, glow: 0.30)
        }
    }
}

// MARK: - 调色板与构图

struct ThemePalette {
    var bg: DashColor
    var text: DashColor
    var muted: DashColor
    var accent: DashColor
    var accent2: DashColor
    var danger: DashColor
    /// 顶部径向光的内圈色
    var glow: DashColor
    /// 表盘轨道色
    var arcTrack: DashColor
    var tick: DashColor

    static let daylight = ThemePalette(
        bg: .white, text: .hex(0x141414), muted: .hex(0x5a5a5a),
        accent: .hex(0x0ea5e9), accent2: .hex(0xf59e0b), danger: .hex(0xe63946),
        glow: .hex(0x13203b), arcTrack: .hex(0xe2e8f0), tick: .hex(0x94a3b8))
}

enum GaugeComposition {
    /// 中央表盘环，速度在环心（hyper / cyber / track / kinetik / cockpit）
    case centerGauge
    /// 大字速度靠右，左侧电量环 + 速度曲线（aero_nav / bmw / firefly / blade）
    case rightSpeed
    /// 高对比白天简洁版（daylight）
    case clean
}

struct ThemeSpec {
    var palette: ThemePalette
    var composition: GaugeComposition
    var showTicks: Bool
    var showGrid: Bool
    var showSparkline: Bool
    /// 顶部径向光强度 0~1
    var glow: CGFloat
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
/// v1.0.6 按 NinebotDash 1.4.1 的视觉规范重制：
/// 径向底光 / 表盘刻度环 / 电量环与分段条 / 速度曲线 / 渐变功率条。
struct DashboardRenderer {
    var theme: DashboardTheme
    var layout: MzMixLayout
    var navHUD: NavigationHUDState?
    var navSimpleMode: Bool = false

    func render(snapshot: TelemetrySnapshot, on canvas: DashCanvas) {
        switch theme.spec.composition {
        case .clean: drawDaylight(snapshot: snapshot, on: canvas)
        case .centerGauge: drawCenterGauge(snapshot: snapshot, on: canvas)
        case .rightSpeed: drawRightSpeed(snapshot: snapshot, on: canvas)
        }

        if let nav = navHUD, nav.isActive {
            if navSimpleMode {
                drawAeroSimpleNavViewport(canvas: canvas, nav: nav, snapshot: snapshot)
            } else {
                drawNavHUD(canvas: canvas, nav: nav)
            }
        }
    }

    // MARK: - 公共底景

    /// 1.4.1 签名底色：深底 + 顶部径向光（panel 同款 radial-gradient）。
    private func drawBackdrop(_ p: ThemePalette, spec: ThemeSpec, w: CGFloat, h: CGFloat, on c: DashCanvas) {
        c.clear(color: p.bg)
        if spec.glow > 0 {
            c.drawRadialGlow(cx: w / 2, cy: 0, radius: h * 1.0,
                             inner: p.glow.withAlpha(spec.glow * 0.6), outer: .clear)
        }
        if spec.showGrid {
            // 赛博网格：横向基准线 + 斜向扫描线，低透明度
            let g = p.accent2.withAlpha(0.10)
            for i in 1...5 {
                let y = h * 0.22 + (h - h * 0.22) * CGFloat(i) / 6
                c.drawLine(x1: 0, y1: y, x2: w, y2: y, color: g, width: 1)
            }
            let diag = p.accent.withAlpha(0.08)
            for i in 0...6 {
                let x = w * CGFloat(i) / 6
                c.drawLine(x1: x, y1: h, x2: x + w * 0.25, y2: h * 0.18, color: diag, width: 1)
            }
        }
    }

    /// 电量色阶：>50 accent、20-50 amber、<20 danger
    private func batteryColor(_ p: ThemePalette, percent: Int?) -> DashColor {
        guard let percent else { return p.muted }
        if percent <= 20 { return p.danger }
        if percent <= 50 { return p.accent2 }
        return p.accent
    }

    // MARK: - 中央表盘构图

    private func drawCenterGauge(snapshot: TelemetrySnapshot, on c: DashCanvas) {
        let spec = theme.spec
        let p = spec.palette
        let w = layout.writableRect.width
        let h = layout.writableRect.height
        drawBackdrop(p, spec: spec, w: w, h: h, on: c)

        let cx = w / 2
        let cy = h * 0.50
        let radius = min(w, h) * 0.34

        // 表盘轨道 240°（-210° → 30°）
        c.drawArc(cx: cx, cy: cy, radius: radius, startDeg: -210, endDeg: 30,
                  color: p.arcTrack, width: 10)

        // 刻度：每 20km/h 一根主刻度线
        if spec.showTicks {
            let maxScale = max(snapshot.maxScaleKmh, 40)
            let tickCount = 6
            for i in 0...tickCount {
                let deg = -210 + 240 * CGFloat(i) / CGFloat(tickCount)
                let rad = deg * .pi / 180
                let inner = radius + 10
                let outer = radius + 20
                let x1 = cx + inner * cos(rad), y1 = cy + inner * sin(rad)
                let x2 = cx + outer * cos(rad), y2 = cy + outer * sin(rad)
                c.drawLine(x1: x1, y1: y1, x2: x2, y2: y2, color: p.tick, width: 2)
                let label = Int(maxScale * CGFloat(i) / CGFloat(tickCount))
                let lx = cx + (outer + 14) * cos(rad)
                let ly = cy + (outer + 14) * sin(rad)
                c.drawText("\(label)", x: lx, y: ly + 5, size: 12, color: p.muted, align: .center, weight: .regular)
            }
        }

        // 速度进度弧
        let maxScale = max(snapshot.maxScaleKmh, 40)
        let fraction = min(max(snapshot.speedKmh / maxScale, 0), 1)
        if fraction > 0.005 {
            let color: DashColor = fraction > 0.9 ? p.danger : p.accent
            c.drawArc(cx: cx, cy: cy, radius: radius, startDeg: -210,
                      endDeg: -210 + 240 * fraction, color: color, width: 10)
        }

        // 中央速度大字
        let speed = Int(snapshot.speedKmh.rounded())
        c.drawText("\(speed)", x: cx, y: cy + 6, size: h * 0.26,
                   color: p.text, align: .center, weight: .bold)
        c.drawText("km/h", x: cx, y: cy + h * 0.14, size: 17,
                   color: p.muted, align: .center, weight: .regular)

        if spec.showSparkline {
            drawSparkline(snapshot: snapshot, p: p, w: w, h: h, on: c)
        }
        drawPowerBar(snapshot: snapshot, p: p, w: w, h: h, on: c)
        drawStatusStrip(snapshot: snapshot, p: p, w: w, h: h, on: c)
    }

    // MARK: - 右侧大字速度构图

    private func drawRightSpeed(snapshot: TelemetrySnapshot, on c: DashCanvas) {
        let spec = theme.spec
        let p = spec.palette
        let w = layout.writableRect.width
        let h = layout.writableRect.height
        drawBackdrop(p, spec: spec, w: w, h: h, on: c)

        if theme == .firefly { drawFireflyStars(w: w, h: h, on: c) }

        // 左侧电量环
        let rcx = w * 0.17
        let rcy = h * 0.36
        let rr = min(w, h) * 0.19
        c.drawArc(cx: rcx, cy: rcy, radius: rr, startDeg: -210, endDeg: 30,
                  color: p.arcTrack, width: 9)
        let batFraction = (snapshot.vehicleBatteryPercent.map { Double($0) / 100 } ?? 0)
        if batFraction > 0.005 {
            c.drawArc(cx: rcx, cy: rcy, radius: rr, startDeg: -210,
                      endDeg: -210 + 240 * CGFloat(batFraction),
                      color: batteryColor(p, percent: snapshot.vehicleBatteryPercent), width: 9)
        }
        let batText = snapshot.vehicleBatteryPercent.map { "\($0)%" } ?? "--"
        c.drawText(batText, x: rcx, y: rcy + 6, size: 22,
                   color: p.text, align: .center, weight: .bold)
        c.drawText("电量", x: rcx, y: rcy + rr + 24, size: 13,
                   color: p.muted, align: .center, weight: .regular)

        // 右侧速度大字
        let speed = Int(snapshot.speedKmh.rounded())
        c.drawText("\(speed)", x: w * 0.66, y: h * 0.50, size: h * 0.34,
                   color: p.text, align: .center, weight: .bold)
        c.drawText("km/h", x: w * 0.66, y: h * 0.66, size: 18,
                   color: p.muted, align: .center, weight: .regular)
        if snapshot.maxSpeedKmh > 0.5 {
            c.drawText(String(format: "MAX %.0f", snapshot.maxSpeedKmh),
                       x: w * 0.66, y: h * 0.74, size: 14,
                       color: p.muted, align: .center, weight: .regular)
        }

        if spec.showSparkline {
            drawSparkline(snapshot: snapshot, p: p, w: w, h: h, on: c)
        }
        drawPowerBar(snapshot: snapshot, p: p, w: w, h: h, on: c)
        drawStatusStrip(snapshot: snapshot, p: p, w: w, h: h, on: c)
    }

    /// 萤火主题：暖金色星点（近 1.4.1 firefly 的光斑氛围）
    private func drawFireflyStars(w: CGFloat, h: CGFloat, on c: DashCanvas) {
        let pts: [(CGFloat, CGFloat, CGFloat)] = [
            (0.08, 0.15, 2.5), (0.30, 0.10, 1.5), (0.45, 0.22, 2.0), (0.60, 0.12, 1.5),
            (0.75, 0.20, 2.2), (0.88, 0.14, 1.5), (0.20, 0.55, 1.5), (0.52, 0.62, 2.0),
            (0.85, 0.48, 1.8), (0.38, 0.80, 1.5), (0.70, 0.86, 2.0),
        ]
        for (fx, fy, r) in pts {
            let x = w * fx, y = h * fy
            c.drawRadialGlow(cx: x, cy: y, radius: r * 6,
                             inner: .hex(0xfbbf24).withAlpha(0.30), outer: .clear)
            c.drawLine(x1: x, y1: y, x2: x + 0.4, y2: y, color: .hex(0xfde68a).withAlpha(0.9), width: r)
        }
    }

    // MARK: - 公共组件

    /// 速度曲线（近 30 拍），底部窄幅折线
    private func drawSparkline(snapshot: TelemetrySnapshot, p: ThemePalette,
                               w: CGFloat, h: CGFloat, on c: DashCanvas) {
        let history = snapshot.speedHistory
        guard history.count >= 2 else { return }
        let x0 = w * 0.06
        let x1 = w * 0.44
        let yBase = h * 0.88
        let amplitude = h * 0.12
        let peak = max(history.max() ?? 1, 5)
        for i in 1..<history.count {
            let f0 = CGFloat(i - 1) / CGFloat(history.count - 1)
            let f1 = CGFloat(i) / CGFloat(history.count - 1)
            let xa = x0 + (x1 - x0) * f0
            let xb = x0 + (x1 - x0) * f1
            let ya = yBase - amplitude * CGFloat(history[i - 1] / peak)
            let yb = yBase - amplitude * CGFloat(history[i] / peak)
            c.drawLine(x1: xa, y1: ya, x2: xb, y2: yb, color: p.accent.withAlpha(0.85), width: 2)
        }
    }

    /// 功率条：正向 accent→accent2 渐变，回收绿色
    private func drawPowerBar(snapshot: TelemetrySnapshot, p: ThemePalette,
                              w: CGFloat, h: CGFloat, on c: DashCanvas) {
        let x0: CGFloat = 20
        let y0 = h - layout.bottomSafeInset * 0.9
        let barW = w - 40
        c.fillRect(DashRect(x0, y0, barW, 8), color: p.arcTrack)
        let power = snapshot.powerReading.watts
        let fraction = min(max(abs(power) / 3000, 0), 1)
        guard fraction > 0.005 else { return }
        if power < 0 {
            c.fillRect(DashRect(x0, y0, barW * fraction, 8), color: .hex(0x10b981))
        } else {
            c.fillLinearGradient(
                DashRect(x0, y0, barW * fraction, 8),
                from: p.accent, to: fraction > 0.75 ? p.danger : p.accent2)
        }
    }

    /// 底部状态条：电量% / 续航 / 电压
    private func drawStatusStrip(snapshot: TelemetrySnapshot, p: ThemePalette,
                                 w: CGFloat, h: CGFloat, on c: DashCanvas) {
        let y = h - layout.bottomSafeInset * 0.4
        let battery = snapshot.vehicleBatteryPercent.map { "\($0)%" } ?? "--"
        c.drawText(battery, x: 16, y: y, size: 18,
                   color: batteryColor(p, percent: snapshot.vehicleBatteryPercent),
                   align: .left, weight: .medium)
        if let range = snapshot.vehicleRangeKm {
            c.drawText("\(Int(range)) km", x: w * 0.5, y: y, size: 18,
                       color: p.text, align: .center, weight: .medium)
        }
        if let voltage = snapshot.vehicleBatteryVoltage {
            c.drawText(String(format: "%.1f V", voltage), x: w - 16, y: y, size: 18,
                       color: p.muted, align: .right, weight: .medium)
        }
    }

    // MARK: - Daylight（高对比白天可读）

    private func drawDaylight(snapshot: TelemetrySnapshot, on c: DashCanvas) {
        let p = ThemePalette.daylight
        let w = layout.writableRect.width
        let h = layout.writableRect.height
        c.clear(color: p.bg)
        c.fillRect(DashRect(0, 0, w, h * 0.22), color: .hex(0x141414))
        c.drawText("Mz MIX", x: 20, y: h * 0.10, size: 22,
                   color: .white, align: .left, weight: .medium)
        // 顶部电量条
        let bat = (snapshot.vehicleBatteryPercent.map { Double($0) / 100 } ?? 0)
        c.fillRect(DashRect(w - 150, h * 0.10, 120, 8), color: p.arcTrack)
        if bat > 0 {
            c.fillRect(DashRect(w - 150, h * 0.10, 120 * CGFloat(bat), 8),
                       color: batteryColor(p, percent: snapshot.vehicleBatteryPercent))
        }

        let speed = Int(snapshot.speedKmh.rounded())
        c.drawText("\(speed)", x: w / 2, y: h * 0.55, size: h * 0.30,
                   color: .hex(0x141414), align: .center, weight: .bold)
        c.drawText("km/h", x: w / 2, y: h * 0.70, size: 20,
                   color: p.muted, align: .center, weight: .regular)

        drawPowerBar(snapshot: snapshot, p: p, w: w, h: h, on: c)
        drawStatusStrip(snapshot: snapshot, p: p, w: w, h: h, on: c)
    }

    // MARK: - 导航 HUD（普通模式）

    private func drawNavHUD(canvas: DashCanvas, nav: NavigationHUDState) {
        let w = layout.writableRect.width
        let h = layout.writableRect.height
        let box = DashRect(12, layout.topSafeInset, w * 0.42, h * 0.30)

        canvas.fillRect(box, color: .hex(0x000000).withAlpha(0.72))
        canvas.drawText(nav.maneuverText, x: box.x + 16, y: box.y + 36,
                        size: 28, color: .white, align: .left, weight: .bold)
        canvas.drawText(nav.nextTurnDistanceText, x: box.x + 16, y: box.y + 76,
                        size: 34, color: .hex(0x78c8ff), align: .left, weight: .bold)
        if !nav.nextRoadName.isEmpty {
            canvas.drawText(nav.nextRoadName, x: box.x + 16, y: box.y + 106,
                            size: 16, color: .hex(0xc8c8c8), align: .left, weight: .regular)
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
                        color: .hex(0x78d2ff), align: .center, weight: .bold)

        canvas.drawText(nav.nextTurnDistanceText, x: box.x + box.width / 2,
                        y: box.y + box.height * 0.68, size: box.height * 0.24,
                        color: .white, align: .center, weight: .bold)

        canvas.drawText(String(format: "剩余 %.1f km", nav.remainingDistanceMeters / 1000),
                        x: box.x + box.width / 2,
                        y: box.y + box.height - 26, size: 20,
                        color: .hex(0xb4b4b4), align: .center, weight: .medium)
    }
}
