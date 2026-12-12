import UIKit
import CoreGraphics

/// NBDashThemes — NinebotDash v1.6.6 主题引擎 CoreGraphics 移植（b65）
/// 源：MzMixKitWeb ndash-themes.js（web-b121），配色/构图/信息层逐一对齐。
/// 20 套主题：14 官方 + 6 社区；横屏 848×480、竖屏 440×760 / 420×900 两档自适应。
/// 数据结构 NBDashData 由 NBDashView 聚合（NB 实车遥测 / 模拟骑行）。

// MARK: - 颜色工具（对齐 web rgbOf/rgba/mix）

func nbRGBOf(_ s: String) -> (CGFloat, CGFloat, CGFloat) {
    var str = s.trimmingCharacters(in: .whitespaces)
    if str.hasPrefix("rgba") || str.hasPrefix("rgb") {
        let nums = str.components(separatedBy: CharacterSet(charactersIn: "0123456789.").inverted)
        let v = nums.compactMap { Double($0) }.map { CGFloat($0) }
        if v.count >= 3 { return (min(255, v[0]) / 255, min(255, v[1]) / 255, min(255, v[2]) / 255) }
        return (1, 1, 1)
    }
    if str.hasPrefix("#") { str.removeFirst() }
    if str.count == 3 {
        str = str.map { "\($0)\($0)" }.joined()
    }
    guard str.count >= 6, let v = UInt32(str.prefix(6), radix: 16) else { return (1, 1, 1) }
    return (CGFloat((v >> 16) & 0xFF) / 255, CGFloat((v >> 8) & 0xFF) / 255, CGFloat(v & 0xFF) / 255)
}

func nbColor(_ s: String, _ a: CGFloat = 1) -> UIColor {
    let (r, g, b) = nbRGBOf(s)
    return UIColor(red: r, green: g, blue: b, alpha: a)
}

func nbMix(_ a: String, _ b: String, _ t: CGFloat) -> String {
    let x = nbRGBOf(a), y = nbRGBOf(b)   // nbRGBOf 返回 0~1 归一化值
    // b77 修复：hx 收的是 0~1，必须乘回 255 再转 hex。
    // 旧版直接 Int(n.rounded()) 把 0~1 当 0~255，导致所有经 nbMix 的颜色变近黑 #010101，
    // hyper 主题速度数字因此黑底黑字。网页版 rgbOf 返回 0~255 故无此问题。
    func hx(_ n: CGFloat) -> String {
        let v = max(0, min(255, Int((n * 255).rounded())))
        return String(format: "%02x", v)
    }
    return "#" + hx(x.0 + (y.0 - x.0) * t) + hx(x.1 + (y.1 - x.1) * t) + hx(x.2 + (y.2 - x.2) * t)
}

// MARK: - 主题清单（源 NinebotDash v1.6.6）

struct NBTheme {
    let id: String, name: String, en: String, tier: String, author: String, tags: String
    let light: Bool
    let palette: [String]
}

// MARK: - 仪表数据（对齐 web renderDash 组装的 d 对象）

struct NBDashData {
    var portrait = false
    var speed: Double?
    var maxSpeed: Double?
    var battery: Double?
    var voltage: Double?
    var power: Double?
    var range: Double?
    var trip: Double?
    var odometer: Double?
    var avgSpeed: Double?
    var kers: Double?
    var peakPower: Double?
    var peakRegen: Double?
    var longitudinalG: Double?
    var speedHistory: [Double] = []
    var tireFront: Double?
    var tireRear: Double?
    var tireTempF: Double?
    var tireTempR: Double?
    var gpsActive = false
    var gpsSpeed: Double?
    var gpsHeading: Double?
    var durationSec: Double = 0
    var connected = false
    var demo = false
    var clockSec = "--:--"
    var t: Double = 0
    // b132：NinebotDash v1.6.7~v1.7.1 移植——车机实时档位（DIS 0x09）、锁车态（0xB2）、
    // 氮气（0x5E）、续航口径（0x25 常规 / 0xAF 精准）
    var gear: String?
    var locked: Bool?
    var nos: Double?
    var rangeMode: String = "precise"
}

// MARK: - 数字/文本格式化（对齐 web num/compassLabel/fmtDur/fmtG）

func nbNum(_ v: Double?, _ d: Int = 0) -> String {
    guard let v = v, v.isFinite else { return "--" }
    return d > 0 ? String(format: "%.\(d)f", v) : String(Int(v.rounded()))
}

func nbCompassLabel(_ deg: Double?) -> String {
    guard let deg = deg, deg.isFinite else { return "--" }
    let dirs = ["N", "NE", "E", "SE", "S", "SW", "W", "NW"]
    let n = ((deg.truncatingRemainder(dividingBy: 360)) + 360).truncatingRemainder(dividingBy: 360)
    return dirs[Int((n / 45).rounded()) % 8]
}

func nbFmtDur(_ sec: Double) -> String {
    guard sec.isFinite, sec >= 0 else { return "--:--" }
    let t = Int(sec), h = t / 3600, m = (t % 3600) / 60, s = t % 60
    if h > 0 { return String(format: "%d:%02d:%02d", h, m, s) }
    return String(format: "%02d:%02d", m, s)
}

func nbFmtG(_ g: Double?) -> String {
    guard let g = g, g.isFinite else { return "0.00 G" }
    let a = abs(g) < 0.03 ? "0.00" : (g > 0 ? "+" : "") + String(format: "%.2f", g)
    return a + " G"
}

// MARK: - 绘制原语（对齐 web txt/roundRect/arcSeg/linear/radial）

/// 画布逻辑高（渲染入口设置），txt 用它换算翻转坐标
fileprivate var nbCanvasH: CGFloat = 480

func nbFont(_ spec: String) -> UIFont {
    // spec 形如 "italic 800 150px ui-monospace,monospace" / "600 11px ui-sans-serif..."
    var italic = false, weight: CGFloat = 400, size: CGFloat = 16
    var mono = true
    for tok in spec.split(separator: " ") {
        let t = String(tok)
        if t == "italic" { italic = true }
        else if t.hasSuffix("px") { size = CGFloat(Double(t.dropLast(2)) ?? 16) }
        else if let w = UInt(t), w >= 100 { weight = CGFloat(w) }
        else if t.contains("sans") || t.contains("serif") && !t.contains("mono") { mono = false }
    }
    let w: UIFont.Weight = weight >= 800 ? .heavy : weight >= 700 ? .bold : weight >= 600 ? .semibold : weight >= 500 ? .medium : .regular
    return mono ? UIFont.monospacedSystemFont(ofSize: size, weight: w)
                : UIFont.systemFont(ofSize: size, weight: w)
}

/// 文本：y 为基线（canvas 语义），align = left/center/right，glow 可选辉光
func nbTxt(_ ctx: CGContext, _ s: String, _ x: CGFloat, _ y: CGFloat,
           _ font: String, _ color: UIColor, _ align: String = "center", _ glow: UIColor? = nil) {
    nbTxtFont(ctx, s, x, y, nbFont(font), color, align, glow, italic: font.hasPrefix("italic"))
}

/// 直接以 UIFont 绘制（nbFitTxt 缩字后使用）
func nbTxtFont(_ ctx: CGContext, _ s: String, _ x: CGFloat, _ y: CGFloat,
               _ f: UIFont, _ color: UIColor, _ align: String = "center", _ glow: UIColor? = nil,
               italic: Bool = false) {
    let att = NSMutableAttributedString(string: s, attributes: [
        .font: f, .foregroundColor: color, .obliqueness: italic ? 0.22 : 0.0,
    ])
    let line = CTLineCreateWithAttributedString(att)
    let w = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
    let dx: CGFloat = align == "left" ? x : align == "right" ? x - w : x - w / 2
    ctx.saveGState()
    // b67 修复：context 为 UIKit 语义（原点左上、y 向下），与网页 canvas 一致。
    // CoreText 字形按 y-up 定义，若翻转整个 CTM（det=-1）会让字形上下颠倒；
    // 改为只翻转 textMatrix（不动 CTM），字形正立且基线落在 web 坐标 y 处。
    // CGAffineTransform(a:1,b:0,c:0,d:-1,tx:dx,ty:y)：点 →(x+dx, -y+ty)，即先翻字形再平移。
    ctx.textMatrix = CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: dx, ty: y)
    if let g = glow {
        ctx.setShadow(offset: .zero, blur: 14, color: g.cgColor)
    }
    CTLineDraw(line, ctx)
    ctx.restoreGState()
}

/// b82：数值自适应缩字——总里程等大数字（如 12345.6 km）右对齐时按可用宽度逐步缩小字号，
/// 避免溢出格子/迷你卡与左侧标签叠字。对齐 web fitTxt。
func nbFitTxt(_ ctx: CGContext, _ s: String, _ x: CGFloat, _ y: CGFloat, _ maxW: CGFloat,
              _ weight: UInt, _ baseSize: CGFloat, mono: Bool,
              _ color: UIColor, _ align: String = "center", _ glow: UIColor? = nil) {
    let w: UIFont.Weight = weight >= 800 ? .heavy : weight >= 700 ? .bold : weight >= 600 ? .semibold : .regular
    var size = baseSize
    var f = mono ? UIFont.monospacedSystemFont(ofSize: size, weight: w) : UIFont.systemFont(ofSize: size, weight: w)
    while size > 9 {
        let width = (s as NSString).size(withAttributes: [.font: f]).width
        if width <= maxW { break }
        size -= 1
        f = mono ? UIFont.monospacedSystemFont(ofSize: size, weight: w) : UIFont.systemFont(ofSize: size, weight: w)
    }
    nbTxtFont(ctx, s, x, y, f, color, align, glow)
}

func nbRoundRectPath(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat, _ r0: CGFloat) -> CGPath {
    let r = min(r0, w / 2, h / 2)
    return CGPath(roundedRect: CGRect(x: x, y: y, width: w, height: h), cornerWidth: r, cornerHeight: r, transform: nil)
}

func nbFillRound(_ ctx: CGContext, _ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat, _ r: CGFloat, _ color: UIColor) {
    ctx.setFillColor(color.cgColor)
    ctx.addPath(nbRoundRectPath(x, y, w, h, r))
    ctx.fillPath()
}

func nbStrokeRound(_ ctx: CGContext, _ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat, _ r: CGFloat, _ color: UIColor, _ width: CGFloat = 1) {
    ctx.setStrokeColor(color.cgColor)
    ctx.setLineWidth(width)
    ctx.addPath(nbRoundRectPath(x, y, w, h, r))
    ctx.strokePath()
}

/// 分段环：a0 起、span 扫，segs 段按 frac 点亮，colorFn(i, f, on) 返回色
func nbArcSeg(_ ctx: CGContext, _ cx: CGFloat, _ cy: CGFloat, _ r: CGFloat,
              _ a0: CGFloat, _ span: CGFloat, _ segs: Int, _ frac: Double, _ width: CGFloat,
              _ colorFn: (Int, Double, Bool) -> UIColor, gap: Double = 0.02) {
    ctx.setLineCap(.round)
    ctx.setLineWidth(width)
    let step = span / Double(segs)
    let lit: Int = frac > 0 ? max(1, Int((frac * Double(segs)).rounded(.up))) : 0
    for i in 0..<segs {
        let on = i < lit
        ctx.setStrokeColor(colorFn(i, Double(i) / Double(segs), on).cgColor)
        let s = a0 + Double(i) * step + gap, e = a0 + Double(i + 1) * step - gap
        ctx.addArc(center: CGPoint(x: cx, y: cy), radius: r,
                   startAngle: CGFloat(s), endAngle: CGFloat(e), clockwise: false)
        ctx.strokePath()
    }
}

func nbLinearGradient(_ ctx: CGContext, _ x0: CGFloat, _ y0: CGFloat, _ x1: CGFloat, _ y1: CGFloat,
                      _ stops: [(CGFloat, UIColor)]) {
    var locs: [CGFloat] = [], cols: [CGColor] = []
    for s in stops { locs.append(s.0); cols.append(s.1.cgColor) }
    if let g = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: cols as CFArray, locations: locs) {
        ctx.drawLinearGradient(g, start: CGPoint(x: x0, y: y0), end: CGPoint(x: x1, y: y1), options: [])
    }
}

func nbRadialFill(_ ctx: CGContext, _ cx: CGFloat, _ cy: CGFloat, _ r0: CGFloat, _ r1: CGFloat,
                  _ stops: [(CGFloat, UIColor)]) {
    var locs: [CGFloat] = [], cols: [CGColor] = []
    for s in stops { locs.append(s.0); cols.append(s.1.cgColor) }
    if let g = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: cols as CFArray, locations: locs) {
        ctx.drawRadialGradient(g, startCenter: CGPoint(x: cx, y: cy), startRadius: r0,
                               endCenter: CGPoint(x: cx, y: cy), endRadius: r1, options: [])
    }
}

func nbFill(_ ctx: CGContext, _ color: UIColor, _ rect: CGRect) {
    ctx.setFillColor(color.cgColor)
    ctx.fill(rect)
}

/// 速度趋势折线（对齐 web sparkline）
private func nbSparkline(_ ctx: CGContext, _ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat,
                         _ hist: [Double], _ color: UIColor, _ labelColor: UIColor) {
    guard hist.count >= 2 else { return }
    nbFillRound(ctx, x, y, w, h, 8, nbColor("rgba(120,140,170,0.10)"))
    nbTxt(ctx, "速度趋势", x + 10, y + 14, "600 10px ui-sans-serif", labelColor, "left")
    var mx: Double = 1
    for v in hist { if v > mx { mx = v } }
    ctx.setStrokeColor(color.cgColor)
    ctx.setLineWidth(2)
    ctx.setLineJoin(.round)
    ctx.beginPath()
    for (i, v) in hist.enumerated() {
        let px = x + 6 + (w - 12) * CGFloat(i) / CGFloat(hist.count - 1)
        let py = y + h - 6 - (h - 18) * CGFloat(v / mx)
        if i == 0 { ctx.move(to: CGPoint(x: px, y: py)) } else { ctx.addLine(to: CGPoint(x: px, y: py)) }
    }
    ctx.strokePath()
}

// MARK: - 主题引擎

enum NBDashThemes {
    static let THEMES: [NBTheme] = [
        NBTheme(id: "cyber", name: "运动霓虹", en: "Cyber Sport", tier: "official", author: "@Fancy", tags: "霓虹·竞速", light: false, palette: ["#00e5ff", "#a855f7", "#ec4899"]),
        NBTheme(id: "track", name: "赛道遥测", en: "Track Telemetry", tier: "official", author: "@Fancy", tags: "赛道·横条", light: false, palette: ["#f43f5e", "#fbbf24", "#22d3ee"]),
        NBTheme(id: "daylight", name: "极简高亮", en: "Daylight Clean", tier: "official", author: "@Fancy", tags: "白底·强光", light: true, palette: ["#111827", "#dc2626", "#2563eb"]),
        NBTheme(id: "motosport", name: "Moto Sport", en: "Moto Sport", tier: "official", author: "@Fancy", tags: "机车·TFT", light: false, palette: ["#f97316", "#ef4444", "#facc15"]),
        NBTheme(id: "hyper", name: "超维引擎", en: "Hyperdrive", tier: "official", author: "@Fancy", tags: "科幻·反应堆", light: false, palette: ["#00ecff", "#8a5cff", "#ff2eb0"]),
        NBTheme(id: "firefly", name: "流萤·萨姆", en: "Firefly Sam", tier: "official", author: "@Fancy", tags: "二次元·光翼", light: false, palette: ["#22d3ee", "#a3e635", "#f0abfc"]),
        NBTheme(id: "blade", name: "锋线竞速", en: "Blade Sport", tier: "official", author: "@Fancy", tags: "橙黑·折线", light: false, palette: ["#fb923c", "#f43f5e", "#fbbf24"]),
        NBTheme(id: "kinetik", name: "动能竞速", en: "Kinetik Race", tier: "official", author: "@Fancy", tags: "红白·功率环", light: false, palette: ["#ef4444", "#f8fafc", "#fca5a5"]),
        NBTheme(id: "cockpit", name: "超跑座舱", en: "Virtual Cockpit", tier: "official", author: "@Fancy", tags: "机械·红针", light: false, palette: ["#e2e8f0", "#ef4444", "#38bdf8"]),
        NBTheme(id: "navhud", name: "战机导航", en: "Nav HUD", tier: "official", author: "@Fancy", tags: "HUD·导航", light: false, palette: ["#38bdf8", "#22d3ee", "#f8fafc"]),
        NBTheme(id: "warp", name: "曲速穿梭", en: "Warp Tunnel", tier: "official", author: "@Fancy", tags: "科幻·隧道", light: false, palette: ["#818cf8", "#22d3ee", "#f0abfc"]),
        NBTheme(id: "apex", name: "钛曜巨盘", en: "Apex Dial", tier: "official", author: "@Fancy", tags: "极简·大盘", light: true, palette: ["#1c1917", "#dc2626", "#6b7280"]),
        NBTheme(id: "aurorachord", name: "极光弦澜", en: "Aurora Chord", tier: "official", author: "@Fancy", tags: "极简·光幕", light: false, palette: ["#5eead4", "#a78bfa", "#f0abfc"]),
        NBTheme(id: "puremap", name: "全屏地图", en: "Pure Map", tier: "official", author: "@Fancy", tags: "导航·地图", light: true, palette: ["#1d4ed8", "#dc2626", "#334155"]),
        NBTheme(id: "windline", name: "风切线", en: "Windline", tier: "community", author: "cixiangtao", tags: "赛道·弯线", light: false, palette: ["#6366f1", "#f43f5e", "#e0e7ff"]),
        NBTheme(id: "orbitalpost", name: "星轨邮局", en: "Orbital Post", tier: "community", author: "cixiangtao", tags: "星河·月牙", light: false, palette: ["#60a5fa", "#f472b6", "#fde68a"]),
        NBTheme(id: "moon", name: "月球", en: "Moon", tier: "community", author: "@shaun071212-cell", tags: "月面·光环", light: false, palette: ["#38bdf8", "#fb923c", "#4ade80"]),
        NBTheme(id: "lightdots", name: "光点", en: "Light Dots", tier: "community", author: "@shaun071212-cell", tags: "点阵·脉冲", light: false, palette: ["#fbbf24", "#fde68a", "#f59e0b"]),
        NBTheme(id: "pocketarcade", name: "掌上街机", en: "Pocket Arcade", tier: "community", author: "cixiangtao", tags: "街机·像素", light: false, palette: ["#fb923c", "#facc15", "#fef08a"]),
        NBTheme(id: "coinop", name: "投币乐园", en: "Coin Op", tier: "community", author: "cixiangtao", tags: "街机·棋盘", light: false, palette: ["#c084fc", "#f43f5e", "#fbbf24"]),
    ]

    static func byId(_ id: String) -> NBTheme? { THEMES.first { $0.id == id } }
    static func name(_ id: String) -> String { byId(id)?.name ?? id }

    // MARK: 统一信息层（横屏，对齐 web drawInfoLayer）

    private static func infoCard(_ ctx: CGContext, _ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat, _ bg: UIColor, _ border: UIColor) {
        nbFillRound(ctx, x, y, w, h, 10, bg)
        nbStrokeRound(ctx, x, y, w, h, 10, border, 1)
    }

    private static func infoRows(_ ctx: CGContext, _ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ rh: CGFloat,
                                 _ rows: [(String, String, UIColor)], _ muted: UIColor) {
        for (i, row) in rows.enumerated() {
            let ry = y + 15 + CGFloat(i) * rh
            nbTxt(ctx, row.0, x + 12, ry, "600 11px ui-sans-serif", muted, "left")
            nbTxt(ctx, row.1, x + w - 12, ry, "700 15px ui-monospace", row.2, "right")
        }
    }

    static func drawInfoLayer(_ ctx: CGContext, _ W: CGFloat, _ H: CGFloat, _ d: NBDashData,
                              _ P: [String], _ light: Bool) {
        let c = P[0]
        let fg = nbColor(light ? "#16202e" : "#eaf4ff")
        let muted = nbColor(light ? "rgba(22,32,46,0.60)" : "rgba(206,226,248,0.60)")
        let accentTxt = nbColor(light ? "#b91c1c" : c)
        let cardBg = nbColor(light ? "rgba(255,255,255,0.70)" : "rgba(4,10,20,0.52)")
        let borderColor = light ? nbColor("rgba(20,30,45,0.14)") : nbColor(c, 0.22)
        let green = nbColor(light ? "#15803d" : "#34d399")
        let neg = (d.power ?? 0) < -20

        // 顶部状态栏
        nbTxt(ctx, d.clockSec, 16, 26, "700 17px ui-monospace", fg, "left")
        let htxt = (d.gpsHeading != nil && d.gpsHeading!.isFinite)
            ? nbCompassLabel(d.gpsHeading) + " " + String(Int(d.gpsHeading!.rounded())) + "°" : "航向 --"
        nbTxt(ctx, htxt, W / 2, 26, "700 15px ui-monospace", accentTxt, "center")
        let src = d.gpsActive ? "GPS " + nbNum(d.gpsSpeed, 1) + " km/h"
            : (d.demo ? "模拟骑行" : (d.connected ? "BLE 实车" : "未连接"))
        nbTxt(ctx, src, W - 16, 26, "700 14px ui-monospace", muted, "right")
        // b132：车机实时档位（DIS 0x09）/ 氮气（0x5E）/ 锁车态（0xB2）——NinebotDash v1.6.7+ 原厂只读
        var badges: [String] = []
        if let g = d.gear, !g.isEmpty { badges.append("档 " + g) }
        if let nos = d.nos, nos.isFinite { badges.append("NOS " + String(Int(nos.rounded())) + "%") }
        if d.locked == true { badges.append("已锁") }
        if !badges.isEmpty {
            let srcW = (src as NSString).size(withAttributes: [.font: nbFont("700 14px ui-monospace")]).width
            nbTxt(ctx, badges.joined(separator: " · "), W - 16 - srcW - 14, 26, "700 14px ui-monospace",
                  d.locked == true ? nbColor("#ef4444") : accentTxt, "right")
        }
        ctx.setStrokeColor(borderColor.cgColor); ctx.setLineWidth(1)
        ctx.move(to: CGPoint(x: 14, y: 36)); ctx.addLine(to: CGPoint(x: W - 14, y: 36)); ctx.strokePath()

        // 左右信息卡
        let cardW: CGFloat = 176, rowH: CGFloat = 40, topY: CGFloat = 48
        let cardH = rowH * 5 + 10
        infoCard(ctx, 14, topY, cardW, cardH, cardBg, borderColor)
        infoCard(ctx, W - 14 - cardW, topY, cardW, cardH, cardBg, borderColor)
        let leftRows: [(String, String, UIColor)] = [
            ("里程", nbNum(d.trip, 2) + " km", fg),
            ("续航", nbNum(d.range) + " km", green),
            ("均速", nbNum(d.avgSpeed, 1) + " km/h", muted),
            ("极速", nbNum(d.maxSpeed) + " km/h", accentTxt),
            ("时长", nbFmtDur(d.durationSec), muted),
        ]
        let rightRows: [(String, String, UIColor)] = [
            ("功率", nbNum(d.power) + " W", neg ? green : fg),
            ("峰值", nbNum(d.peakPower) + " W", accentTxt),
            ("回收", nbNum(d.peakRegen) + " W", green),
            ("总里程", nbNum(d.odometer, 1) + " km", fg),
            ("电压", nbNum(d.voltage, 1) + " V", muted),
        ]
        infoRows(ctx, 14, topY, cardW, rowH, leftRows, muted)
        infoRows(ctx, W - 14 - cardW, topY, cardW, rowH, rightRows, muted)

        // 速度趋势
        nbSparkline(ctx, 14, topY + cardH + 10, cardW, 52, d.speedHistory, accentTxt, muted)

        // 底部：SOC 条 + 胎压/胎温
        let by = H - 40, bx: CGFloat = 16, bw = min(280, W * 0.36)
        nbFillRound(ctx, bx, by, bw, 10, 5, nbColor(light ? "rgba(20,30,45,0.14)" : "rgba(255,255,255,0.12)"))
        let pct = d.battery ?? 0
        let socCol = pct <= 20 ? nbColor("#ef4444") : pct <= 50 ? nbColor("#fbbf24") : green
        nbFillRound(ctx, bx, by, max(2, bw * CGFloat(pct / 100)), 10, 5, socCol)
        nbTxt(ctx, "SOC " + nbNum(d.battery) + "%", bx, by - 6, "700 12px ui-monospace", muted, "left")
        let tp = (d.tireFront == nil && d.tireRear == nil)
            ? "TPMS --  |  胎温 --/--℃"
            : "胎压 " + nbNum(d.tireFront, 2) + "/" + nbNum(d.tireRear, 2) + " bar  |  胎温 " + nbNum(d.tireTempF) + "/" + nbNum(d.tireTempR) + "℃"
        nbTxt(ctx, tp, W - 16, by - 6, "700 12px ui-monospace", muted, "right")
    }

    // MARK: 竖屏信息层（对齐 web drawInfoLayerPortrait，b118 自适应两档）

    static func drawInfoLayerPortrait(_ ctx: CGContext, _ W: CGFloat, _ H: CGFloat, _ d: NBDashData,
                                      _ P: [String], _ light: Bool) {
        let c = P[0]
        let fg = nbColor(light ? "#16202e" : "#eaf4ff")
        let muted = nbColor(light ? "rgba(22,32,46,0.62)" : "rgba(206,226,248,0.62)")
        let accentTxt = nbColor(light ? "#b91c1c" : c)
        let cardBg = nbColor(light ? "rgba(255,255,255,0.9)" : "rgba(6,14,26,0.86)")
        let borderColor = light ? nbColor("rgba(20,30,45,0.16)") : nbColor(c, 0.26)
        let green = nbColor(light ? "#15803d" : "#34d399")
        let neg = (d.power ?? 0) < -20
        let compact = H <= 800
        let pad: CGFloat = compact ? 14 : 16, gap: CGFloat = compact ? 8 : 10
        let fTag: CGFloat = compact ? 18 : 20, fVal: CGFloat = compact ? 30 : 34
        let fTop: CGFloat = compact ? 26 : 30, fFoot: CGFloat = compact ? 18 : 20

        // 顶部状态栏
        let topY: CGFloat = compact ? 28 : 34, ruleY = topY + 16
        nbTxt(ctx, d.clockSec, pad, topY, "700 \(Int(fTop))px ui-monospace", fg, "left")
        let htxt = (d.gpsHeading != nil && d.gpsHeading!.isFinite)
            ? nbCompassLabel(d.gpsHeading) + " " + String(Int(d.gpsHeading!.rounded())) + "°" : "航向 --"
        nbTxt(ctx, htxt, W / 2, topY, "700 \(Int(fTop - 4))px ui-monospace", accentTxt, "center")
        let src = d.gpsActive ? "GPS " + nbNum(d.gpsSpeed, 1) : (d.demo ? "模拟" : (d.connected ? "BLE" : "待连"))
        nbTxt(ctx, src, W - pad, topY, "700 \(Int(fTop - 6))px ui-monospace", muted, "right")
        // b132：车机实时档位（DIS 0x09）/ 氮气（0x5E）/ 锁车态（0xB2）——NinebotDash v1.6.7+ 原厂只读
        var badges: [String] = []
        if let g = d.gear, !g.isEmpty { badges.append("档 " + g) }
        if let nos = d.nos, nos.isFinite { badges.append("NOS " + String(Int(nos.rounded())) + "%") }
        if d.locked == true { badges.append("已锁") }
        if !badges.isEmpty {
            let srcW = (src as NSString).size(withAttributes: [.font: nbFont("700 \(Int(fTop - 6))px ui-monospace")]).width
            nbTxt(ctx, badges.joined(separator: " · "), W - pad - srcW - 10, topY,
                  "700 \(Int(fTop - 6))px ui-monospace",
                  d.locked == true ? nbColor("#ef4444") : accentTxt, "right")
        }
        ctx.setStrokeColor(borderColor.cgColor); ctx.setLineWidth(1)
        ctx.move(to: CGPoint(x: pad, y: ruleY)); ctx.addLine(to: CGPoint(x: W - pad, y: ruleY)); ctx.strokePath()

        // b79：格子改单行（名称+数值同行），格子更矮 → 主视觉 visH 比例 0.45/0.47 → 0.59/0.578。
        // visH 必须与 render() 完全一致，否则主题裁剪区与格子区错位。
        // b82：visH 同时被下方侧卡块消费（贴底坐标），声明必须在此（gy 之前、Swift 无变量提升）。
        let visH = H * (compact ? 0.59 : 0.578)
        let gy = visH + (compact ? 10 : 14)
        let footerH: CGFloat = compact ? 92 : 120
        let footerTop = H - footerH
        let cellH = (footerTop - gy - gap * 3) / 4
        let cellW = (W - pad * 2 - gap) / 2
        let fValCell: CGFloat = compact ? 26 : 30

        // 速度两侧要素卡（b79 新增；b82 重排）：
        // 原两张卡垂直居中于主视觉（chipTop=visH*0.5-chipH-4），上下角落大片空置。
        // b82 改为「贴顶+贴底」分布——左上电量/左下电压、右上功率/右下续航，
        // 覆盖主视觉区上下角落；速度仍居中保持主地位。对齐 web-b128。
        // b83：卡片改单行布局——标签左、数值右、垂直居中（b82 的「标签上行/数值下行」
        // 被用户反馈为换行）。卡片同步压扁：chipH 40/46→34/38、chipW 92/100→96/104。
        let chipW: CGFloat = compact ? 96 : 104, chipH: CGFloat = compact ? 34 : 38
        let chipTag: CGFloat = compact ? 11 : 12, chipVal: CGFloat = compact ? 16 : 18
        let chipTopY = ruleY + 12                  // 上角落：紧贴顶部状态栏分隔线
        let chipBottomY = visH - chipH - 10        // 下角落：贴主视觉区底（gy 之上）
        func sideChip(_ x: CGFloat, _ y: CGFloat, _ tag: String, _ val: String, _ col: UIColor) {
            nbFillRound(ctx, x, y, chipW, chipH, 9, cardBg)
            nbStrokeRound(ctx, x, y, chipW, chipH, 9, borderColor, 1)
            let midY = y + chipH / 2
            let tagFont = nbFont("600 \(Int(chipTag))px sans-serif")
            let tagW = (tag as NSString).size(withAttributes: [.font: tagFont]).width
            nbTxt(ctx, tag, x + 10, midY + chipTag * 0.35, "600 \(Int(chipTag))px sans-serif", muted, "left")
            // 数值可用宽 = 卡宽 - 左右内边距 - 标签宽 - 间隙；超宽自动缩字（电压 70.7 V 等）
            nbFitTxt(ctx, val, x + chipW - 10, midY + chipVal * 0.35, chipW - 20 - tagW - 6,
                     700, chipVal, mono: true, col, "right")
        }
        let socColSide = d.battery == nil ? muted
            : (d.battery! <= 20 ? nbColor("#ef4444") : d.battery! <= 50 ? nbColor("#fbbf24") : green)
        sideChip(pad, chipTopY, "电量", nbNum(d.battery) + "%", socColSide)
        sideChip(pad, chipBottomY, "电压", nbNum(d.voltage, 1) + " V", muted)
        sideChip(W - pad - chipW, chipTopY, "功率", nbNum(d.power) + " W", neg ? green : accentTxt)
        sideChip(W - pad - chipW, chipBottomY, "续航", nbNum(d.range) + " km", green)

        let cells: [(String, String, UIColor)] = [
            ("里程", nbNum(d.trip, 2) + " km", fg),
            ("续航", nbNum(d.range) + " km", green),
            ("均速", nbNum(d.avgSpeed, 1), muted),
            ("极速", nbNum(d.maxSpeed) + " km/h", accentTxt),
            ("功率", nbNum(d.power) + " W", neg ? green : fg),
            ("峰值", nbNum(d.peakPower) + " W", accentTxt),
            ("回收", nbNum(d.peakRegen) + " W", green),
            ("总里程", nbNum(d.odometer, 1) + " km", fg),
        ]
        for (i, cell) in cells.enumerated() {
            let col = i % 2, row = i / 2
            let x = pad + CGFloat(col) * (cellW + gap)
            let y = gy + CGFloat(row) * (cellH + gap)
            nbFillRound(ctx, x, y, cellW, cellH, 12, cardBg)
            nbStrokeRound(ctx, x, y, cellW, cellH, 12, borderColor, 1)
            let midY = y + cellH / 2
            nbTxt(ctx, cell.0, x + 14, midY + fTag * 0.35, "700 \(Int(fTag))px sans-serif", muted, "left")
            // b82：数值自适应缩字——可用宽 = 格子宽 - 左右内边距 - 标签宽 - 间隙，
            // 总里程等大数字（12345.6 km）不再溢出格子或与标签叠字。对齐 web-b128。
            let tagW = (cell.0 as NSString).size(withAttributes: [.font: nbFont("700 \(Int(fTag))px sans-serif")]).width
            nbFitTxt(ctx, cell.1, x + cellW - 14, midY + fValCell * 0.35, cellW - 28 - tagW - 8,
                     800, fValCell, mono: true, cell.2, "right")
        }

        // 底部信息区：SOC + 电量条 + 时长/电压 + 胎压/胎温
        let bw = W - pad * 2
        let pct = d.battery ?? 0
        let socY = footerTop + (compact ? 18 : 24)
        let barY = footerTop + (compact ? 27 : 34)
        let tireY = footerTop + (compact ? 72 : 96)
        nbTxt(ctx, "SOC " + nbNum(d.battery) + "%", pad, socY, "700 \(Int(fFoot))px ui-monospace", muted, "left")
        nbTxt(ctx, nbFmtDur(d.durationSec) + "  |  " + nbNum(d.voltage, 1) + "V", W - pad, socY,
              "700 \(Int(fFoot))px ui-monospace", muted, "right")
        nbFillRound(ctx, pad, barY, bw, 12, 6, nbColor(light ? "rgba(20,30,45,0.14)" : "rgba(255,255,255,0.12)"))
        let socCol = pct <= 20 ? nbColor("#ef4444") : pct <= 50 ? nbColor("#fbbf24") : green
        nbFillRound(ctx, pad, barY, max(4, bw * CGFloat(pct / 100)), 12, 6, socCol)
        let tp = (d.tireFront == nil && d.tireRear == nil)
            ? "TPMS --  |  胎温 --/--℃"
            : "胎压 " + nbNum(d.tireFront, 2) + "/" + nbNum(d.tireRear, 2) + " bar | 胎温 " + nbNum(d.tireTempF) + "/" + nbNum(d.tireTempR) + "℃"
        nbTxt(ctx, tp, W / 2, tireY, "700 \(Int(compact ? 19 : 22))px ui-monospace", fg, "center")
    }

    // MARK: 通用环形仪表骨架（对齐 web drawRing）

    private static func drawRing(_ ctx: CGContext, _ W: CGFloat, _ H: CGFloat, _ d: NBDashData,
                                 _ P: [String], bg: String = "#05070d", cx0: CGFloat = 0.5,
                                 r0: CGFloat = 150, inner: Bool = false, mode: Bool = false) {
        let c = P[0], c2 = P[1], c3 = P[2]
        let cx = W * cx0, cy = H * 0.52, r = r0
        let frac = max(0, min(1, (d.speed ?? 0) / 80))
        nbFill(ctx, nbColor(bg), CGRect(x: 0, y: 0, width: W, height: H))
        nbRadialFill(ctx, cx, cy, 4, r * 1.7, [
            (0, nbColor(c, 0.10 + 0.16 * frac)), (0.6, nbColor(c2, 0.05)), (1, nbColor(bg, 0)),
        ])
        let a0 = Double.pi * 0.75, span = Double.pi * 1.5
        nbArcSeg(ctx, cx, cy, r, a0, span, 56, frac, 14) { i, f, on in
            if !on { return nbColor("rgba(255,255,255,0.06)") }
            return nbColor(Double(i) / 56 < 0.7 ? nbMix(c, c2, f / 0.7) : nbMix(c2, c3, (f - 0.7) / 0.3))
        }
        if inner {
            nbArcSeg(ctx, cx, cy, r - 26, a0, span, 24, min(1, abs(d.power ?? 0) / 2500), 5) { _, _, on in
                on ? ((d.power ?? 0) < 0 ? nbColor("#4ade80") : nbColor(c3)) : nbColor("rgba(255,255,255,0.05)")
            }
        }
        if mode {
            nbTxt(ctx, (d.speed ?? 0) < 1.5 ? "READY" : (frac > 0.78 ? "WARP" : "CRUISE"),
                  cx, cy - 66, "700 15px ui-monospace", nbColor(c), "center", nbColor(c))
        }
        nbTxt(ctx, nbNum(d.speed), cx, cy + 22, "800 116px ui-monospace", .white, "center", nbColor(c))
        nbTxt(ctx, "KM / H", cx, cy + 52, "700 16px sans-serif", nbColor(c, 0.85))
    }

    // MARK: 20 套主题主视觉（仅背景/构图/中央速度，信息要素由信息层叠加）

    private static func draw(_ ctx: CGContext, _ W: CGFloat, _ H: CGFloat, _ d: NBDashData, _ id: String) {
        let t = d.t
        switch id {
        case "cyber":
            drawRing(ctx, W, H, d, byId("cyber")!.palette, bg: "#080512", inner: true, mode: true)

        case "hyper":
            let c = "#00ecff", c2 = "#8a5cff", c3 = "#ff2eb0"
            let cx = W * 0.5, cy = H * 0.46, r: CGFloat = 140
            let frac = max(0, min(1, (d.speed ?? 0) / 80))
            nbFill(ctx, .black, CGRect(x: 0, y: 0, width: W, height: H))
            nbRadialFill(ctx, cx, cy, 6, r * 1.85, [
                (0, nbColor(c, 0.16 + 0.24 * frac)), (0.55, nbColor("rgba(10,5,26,0.55)")), (1, UIColor.clear),
            ])
            ctx.saveGState(); ctx.setLineCap(.round)
            for wi in 0..<56 {
                let th = (Double(wi) * 137.0).truncatingRemainder(dividingBy: 360) * .pi / 180
                let lane = 0.55 + 0.45 * Double((wi * 37) % 97) / 97
                let rr = Double(r) * 1.12 + Double((wi * 53) % 260)
                let drift = (t * (24 + 90 * frac) * lane + Double(wi * 17)).remainder(dividingBy: 260)
                let rad = rr + drift
                let len = 5 + (14 + 74 * lane) * frac
                let ca = min(0.9, (0.10 + 0.5 * frac) * lane)
                let base = wi % 3 == 0 ? c3 : (wi % 3 == 1 ? c : c2)
                ctx.setStrokeColor(nbColor(base, ca).cgColor)
                ctx.setLineWidth(1.4 + CGFloat(lane))
                let dx = cx + CGFloat(cos(th) * rad), dy = cy + CGFloat(sin(th) * rad)
                ctx.move(to: CGPoint(x: dx, y: dy))
                ctx.addLine(to: CGPoint(x: cx + CGFloat(cos(th) * (rad + len)), y: cy + CGFloat(sin(th) * (rad + len))))
                ctx.strokePath()
            }
            ctx.restoreGState()
            let a0 = Double.pi * 0.75, span = Double.pi * 1.5
            nbRadialFill(ctx, cx, cy, 4, r * 1.48, [
                (0, nbColor("rgba(10,5,26,0.96)")), (0.72, nbColor("rgba(10,5,26,0.86)")), (1, UIColor.clear),
            ])
            nbArcSeg(ctx, cx, cy, r, a0, span, 60, frac, 17) { _, f, on in
                on ? nbColor(nbMix(c, c3, f)) : nbColor("rgba(255,255,255,0.07)")
            }
            nbTxt(ctx, (d.speed ?? 0) < 1.5 ? "STANDBY" : (frac > 0.78 ? "WARP" : "CRUISE"),
                  cx, cy - 72, "800 16px ui-monospace", nbColor(c), "center", nbColor(c))
            // chrome 渐变文字以混合近似
            nbTxt(ctx, nbNum(d.speed), cx, cy + 20, "800 112px ui-monospace",
                  nbColor(nbMix("#ffffff", nbMix(c, c3, frac), 0.45)), "center", nbColor(nbMix(c, c2, frac)))
            nbTxt(ctx, "KM / H", cx, cy + 50, "800 16px ui-monospace", nbColor(c, 0.9))
            nbTxt(ctx, nbNum(d.power) + " W", cx, cy + 84, "800 28px ui-monospace",
                  (d.power ?? 0) < -35 ? nbColor("#28ffa8") : nbColor("#fafcff"))
            nbTxt(ctx, "HYPERDRIVE", cx, cy - 96, "italic 800 14px ui-monospace", nbColor(c), "center")

        case "track":
            nbFill(ctx, nbColor("#08080c"), CGRect(x: 0, y: 0, width: W, height: H))
            let frac = max(0, min(1, (d.speed ?? 0) / 80)), n = 40
            let gap: CGFloat = 4, bw = (W - 48 - gap * CGFloat(n - 1)) / CGFloat(n)
            for i in 0..<n {
                let on = Double(i) < (frac * Double(n)).rounded(.up), f = Double(i) / Double(n)
                let col = !on ? nbColor("rgba(255,255,255,0.06)")
                    : f > 0.85 ? nbColor("#f43f5e") : f > 0.6 ? nbColor("#fbbf24") : nbColor("#22d3ee")
                nbFill(ctx, col, CGRect(x: 24 + CGFloat(i) * (bw + gap), y: 40, width: bw, height: f > 0.85 ? 24 : 18))
            }
            nbTxt(ctx, nbNum(d.speed), W / 2, H * 0.56, "800 158px ui-monospace", nbColor("#f5f5f5"), "center", nbColor("#f43f5e", 0.5))
            nbTxt(ctx, "KM/H", W / 2, H * 0.56 + 38, "700 20px ui-monospace", nbColor("#94a3b8"))
            let pf = min(1, abs(d.power ?? 0) / 2500), mid = W / 2, pw: CGFloat = 240
            nbFill(ctx, nbColor("rgba(255,255,255,0.08)"), CGRect(x: mid - pw / 2, y: H - 92, width: pw, height: 12))
            let pcol = (d.power ?? 0) < 0 ? nbColor("#4ade80") : nbColor("#fbbf24")
            let startX = (d.power ?? 0) < 0 ? mid - pw / 2 * CGFloat(pf) : mid
            nbFill(ctx, pcol, CGRect(x: startX, y: H - 92, width: pw / 2 * CGFloat(pf), height: 12))
            nbTxt(ctx, ((d.power ?? 0) < 0 ? "回收 " : "") + nbNum(abs(d.power ?? 0)) + " W", mid, H - 106,
                  "700 20px ui-monospace", pcol)

        case "daylight":
            nbFill(ctx, .white, CGRect(x: 0, y: 0, width: W, height: H))
            nbTxt(ctx, nbNum(d.speed), W / 2, H * 0.54, "800 168px ui-monospace", nbColor("#0f172a"))
            nbTxt(ctx, "km/h", W / 2, H * 0.54 + 40, "700 24px sans-serif", nbColor("#475569"))
            // b78 修复：速度条固定坐标 H-150 按横屏(480)设计；竖屏 visH(357/405) 下条与 km/h
            // 文字重叠（用户报"km/h 上有粗横线"）。竖屏隐藏条+刻度（信息层已有速度/极速），横屏保留。
            if !d.portrait {
                let frac = max(0, min(1, (d.speed ?? 0) / 80))
                nbFill(ctx, nbColor("#e2e8f0"), CGRect(x: 210, y: H - 150, width: W - 420, height: 14))
                nbFill(ctx, nbColor("#0f172a"), CGRect(x: 210, y: H - 150, width: (W - 420) * CGFloat(frac), height: 14))
                for v in stride(from: 0, through: 80, by: 10) {
                    nbTxt(ctx, String(v), 210 + (W - 420) * CGFloat(v) / 80, H - 124,
                          "600 12px ui-monospace", nbColor("#64748b"))
                }
            }

        case "motosport":
            nbFill(ctx, nbColor("#090807"), CGRect(x: 0, y: 0, width: W, height: H))
            let frac = max(0, min(1, (d.speed ?? 0) / 80))
            ctx.saveGState()
            ctx.translateBy(x: W / 2, y: H * 0.5)
            ctx.concatenate(CGAffineTransform(a: 1, b: 0, c: -0.16, d: 1, tx: 0, ty: 0))
            nbTxt(ctx, nbNum(d.speed), 0, 24, "italic 800 150px ui-monospace", nbColor("#f97316"), "center", nbColor("#f97316", 0.6))
            ctx.restoreGState()
            nbTxt(ctx, "KM/H", W / 2, H * 0.5 + 70, "700 18px ui-monospace", nbColor("#fb923c"))
            for i in 0..<20 {
                let on = Double(i) < (frac * 20).rounded(.up), f = Double(i) / 20
                let col = !on ? nbColor("rgba(255,255,255,0.05)")
                    : f > 0.8 ? nbColor("#ef4444") : f > 0.5 ? nbColor("#f97316") : nbColor("#facc15")
                let yy = H - 70 - CGFloat(i) * 12, ww = 8 + (CGFloat(i) / 20) * 22
                let path = CGMutablePath()
                path.move(to: CGPoint(x: 206, y: yy))
                path.addLine(to: CGPoint(x: 206 + ww, y: yy - 8))
                path.addLine(to: CGPoint(x: 206 + ww, y: yy))
                path.closeSubpath()
                ctx.setFillColor(col.cgColor)
                ctx.addPath(path); ctx.fillPath()
            }

        case "firefly":
            nbFill(ctx, nbColor("#04070e"), CGRect(x: 0, y: 0, width: W, height: H))
            let cx = W / 2, cy = H * 0.5
            for w in 0..<5 {
                ctx.setStrokeColor(nbColor(w % 2 == 1 ? "#a3e635" : "#22d3ee", 0.10 + 0.05 * sin(t * 2 + Double(w))).cgColor)
                ctx.setLineWidth(3)
                ctx.beginPath()
                ctx.move(to: CGPoint(x: cx, y: cy + 80))
                ctx.addQuadCurve(to: CGPoint(x: cx - 150 - CGFloat(w) * 28, y: cy - 100 - CGFloat(w) * 8),
                                 control: CGPoint(x: cx - 110 - CGFloat(w) * 20, y: cy - 40 + 12 * CGFloat(sin(t + Double(w)))))
                ctx.strokePath()
                ctx.beginPath()
                ctx.move(to: CGPoint(x: cx, y: cy + 80))
                ctx.addQuadCurve(to: CGPoint(x: cx + 150 + CGFloat(w) * 28, y: cy - 100 - CGFloat(w) * 8),
                                 control: CGPoint(x: cx + 110 + CGFloat(w) * 20, y: cy - 40 + 12 * CGFloat(sin(t + Double(w)))))
                ctx.strokePath()
            }
            for p in 0..<40 {
                let px = (Double(p) * 97 + t * 22).remainder(dividingBy: Double(W))
                let py = (Double(p) * 53 - t * 30 + Double(H)).remainder(dividingBy: Double(H))
                ctx.setFillColor(nbColor(p % 3 == 0 ? "#f0abfc" : "#a3e635",
                                         0.25 + 0.35 * abs(sin(t + Double(p)))).cgColor)
                ctx.fillEllipse(in: CGRect(x: px, y: py, width: 3, height: 3))
            }
            nbTxt(ctx, nbNum(d.speed), cx, cy + 18, "800 120px ui-monospace", nbColor("#eafff6"), "center", nbColor("#22d3ee"))
            nbTxt(ctx, "KM / H", cx, cy + 48, "700 16px sans-serif", nbColor("#a3e635"))
            nbTxt(ctx, nbNum(d.power) + " W", cx, cy + 84, "800 26px ui-monospace", nbColor("#f0abfc"))

        case "blade":
            nbFill(ctx, nbColor("#0a0908"), CGRect(x: 0, y: 0, width: W, height: H))
            let frac = max(0, min(1, (d.speed ?? 0) / 80)), n = 24
            ctx.setLineWidth(14); ctx.setLineCap(.round)
            for i in 0..<n {
                let on = Double(i) < (frac * Double(n)).rounded(.up)
                ctx.setStrokeColor(on ? (Double(i) / Double(n) > 0.8 ? nbColor("#f43f5e") : nbColor("#fb923c")).cgColor
                                    : nbColor("rgba(255,255,255,0.05)").cgColor)
                let x = 40 + CGFloat(i) * (W - 80) / CGFloat(n)
                let y = H - 90 - CGFloat(sin(Double(i) / Double(n) * .pi)) * 34
                ctx.move(to: CGPoint(x: x, y: y))
                ctx.addLine(to: CGPoint(x: x + (W - 80) / CGFloat(n) - 6, y: y - 12))
                ctx.strokePath()
            }
            ctx.saveGState()
            ctx.translateBy(x: W / 2, y: H * 0.5)
            ctx.concatenate(CGAffineTransform(a: 1, b: 0, c: -0.14, d: 1, tx: 0, ty: 0))
            nbTxt(ctx, nbNum(d.speed), 0, 20, "italic 800 138px ui-monospace", nbColor("#fff7ed"), "center", nbColor("#fb923c", 0.6))
            ctx.restoreGState()
            nbTxt(ctx, "KM/H", W / 2, H * 0.5 + 62, "700 18px ui-monospace", nbColor("#fb923c"))

        case "kinetik":
            drawRing(ctx, W, H, d, byId("kinetik")!.palette, bg: "#0b0b0d", inner: true)
            let cx = W / 2, cy = H * 0.52
            nbArcSeg(ctx, cx, cy, 96, .pi * 0.6, .pi * 0.8, 28, min(1, abs(d.power ?? 0) / 2500), 8) { _, _, on in
                on ? ((d.power ?? 0) < 0 ? nbColor("#4ade80") : nbColor("#ef4444")) : nbColor("rgba(255,255,255,0.06)")
            }
            nbTxt(ctx, nbNum(d.power), cx, cy + 4, "800 36px ui-monospace",
                  (d.power ?? 0) < 0 ? nbColor("#4ade80") : nbColor("#ef4444"))

        case "cockpit":
            nbFill(ctx, nbColor("#050d10"), CGRect(x: 0, y: 0, width: W, height: H))
            let cx = W / 2, cy = H * 0.54, r: CGFloat = 150
            let a0 = Double.pi * 0.75, span = Double.pi * 1.5
            let frac = max(0, min(1, (d.speed ?? 0) / 80))
            nbRadialFill(ctx, cx, cy, 10, r * 1.3, [(0, nbColor("#0c2024")), (1, nbColor("#050d10"))])
            for ti in 0...40 {
                let ta = a0 + span * Double(ti) / 40, major = ti % 5 == 0
                let rin = r - (major ? 32 : 24)
                ctx.setStrokeColor(ti >= 34 ? nbColor("#ef4444").cgColor
                                    : major ? nbColor("#e2e8f0").cgColor : nbColor("rgba(226,232,240,0.4)").cgColor)
                ctx.setLineWidth(major ? 3 : 1.5)
                ctx.move(to: CGPoint(x: cx + CGFloat(cos(ta)) * rin, y: cy + CGFloat(sin(ta)) * rin))
                ctx.addLine(to: CGPoint(x: cx + CGFloat(cos(ta)) * (r - 16), y: cy + CGFloat(sin(ta)) * (r - 16)))
                ctx.strokePath()
                if major {
                    nbTxt(ctx, String(ti * 2), cx + CGFloat(cos(ta)) * (r - 52), cy + CGFloat(sin(ta)) * (r - 52) + 5,
                          "600 12px ui-monospace", nbColor("#94a3b8"))
                }
            }
            let na = a0 + span * frac
            ctx.setStrokeColor(nbColor("#ef4444").cgColor)
            ctx.setLineWidth(5); ctx.setLineCap(.round)
            ctx.setShadow(offset: .zero, blur: 12, color: nbColor("#ef4444").cgColor)
            ctx.move(to: CGPoint(x: cx - CGFloat(cos(na)) * 20, y: cy - CGFloat(sin(na)) * 20))
            ctx.addLine(to: CGPoint(x: cx + CGFloat(cos(na)) * (r - 40), y: cy + CGFloat(sin(na)) * (r - 40)))
            ctx.strokePath()
            ctx.setShadow(offset: .zero, blur: 0, color: nil)
            ctx.setFillColor(nbColor("#e2e8f0").cgColor)
            ctx.fillEllipse(in: CGRect(x: cx - 10, y: cy - 10, width: 20, height: 20))
            nbTxt(ctx, nbNum(d.speed), cx, cy + 78, "800 40px ui-monospace", nbColor("#e2e8f0"))
            nbTxt(ctx, "KM/H", cx, cy + 104, "600 13px sans-serif", nbColor("#64748b"))

        case "navhud":
            nbFill(ctx, nbColor("#02060d"), CGRect(x: 0, y: 0, width: W, height: H))
            let cx = W / 2, cy = H * 0.5
            ctx.setStrokeColor(nbColor("#38bdf8", 0.35).cgColor); ctx.setLineWidth(2)
            for b in [(cx - 250, cy - 150, CGFloat(60), CGFloat(-1)), (cx + 250, cy - 150, CGFloat(60), CGFloat(1))] {
                ctx.move(to: CGPoint(x: b.0, y: b.1 + b.3 * b.2))
                ctx.addLine(to: CGPoint(x: b.0, y: b.1))
                ctx.addLine(to: CGPoint(x: b.0 + b.3 * b.2, y: b.1))
                ctx.strokePath()
            }
            nbTxt(ctx, nbNum(d.speed), cx, cy + 16, "800 128px ui-monospace", nbColor("#e0f2fe"), "center", nbColor("#38bdf8"))
            nbTxt(ctx, "KM/H", cx, cy + 48, "700 16px ui-monospace", nbColor("#38bdf8"))
            nbTxt(ctx, nbNum(d.power) + " W", cx, cy + 92, "800 26px ui-monospace",
                  (d.power ?? 0) < 0 ? nbColor("#4ade80") : nbColor("#22d3ee"))
            nbTxt(ctx, "NAV HUD", cx, H - 62, "600 14px ui-monospace", nbColor("#38bdf8"))

        case "warp":
            nbFill(ctx, nbColor("#04081a"), CGRect(x: 0, y: 0, width: W, height: H))
            let cx = W / 2, cy = H * 0.5
            let frac = max(0, min(1, (d.speed ?? 0) / 80))
            for k in 0..<8 {
                let rr = 60 + (Double(k) * 46 + t * (20 + 120 * frac)).remainder(dividingBy: 360)
                ctx.setStrokeColor(nbColor(k % 2 == 1 ? "#818cf8" : "#22d3ee", 0.35 * (1 - rr / 420)).cgColor)
                ctx.setLineWidth(2)
                ctx.beginPath()
                ctx.move(to: CGPoint(x: cx + CGFloat(cos(.pi * 0.75)) * rr, y: cy + CGFloat(sin(.pi * 0.75)) * rr))
                for s in 1...8 {
                    let a = .pi * 0.75 + (.pi * 1.5) * Double(s) / 8
                    ctx.addLine(to: CGPoint(x: cx + CGFloat(cos(a)) * rr, y: cy + CGFloat(sin(a)) * rr))
                }
                ctx.strokePath()
            }
            nbTxt(ctx, nbNum(d.speed), cx, cy + 18, "800 124px ui-monospace", nbColor("#eef2ff"), "center", nbColor("#818cf8"))
            nbTxt(ctx, "KM / H", cx, cy + 48, "700 16px sans-serif", nbColor("#818cf8"))

        case "apex":
            nbFill(ctx, nbColor("#f4f4f5"), CGRect(x: 0, y: 0, width: W, height: H))
            let cx = W / 2, cy = H * 0.52, r: CGFloat = 150
            let a0 = Double.pi * 0.72, span = Double.pi * 1.56
            let frac = max(0, min(1, (d.speed ?? 0) / 80))
            nbArcSeg(ctx, cx, cy, r, a0, span, 50, frac, 18) { _, f, on in
                on ? (f > 0.85 ? nbColor("#dc2626") : nbColor("#1c1917")) : nbColor("rgba(28,25,23,0.08)")
            }
            nbTxt(ctx, nbNum(d.speed), cx, cy + 24, "800 120px ui-monospace", nbColor("#1c1917"))
            nbTxt(ctx, "km/h", cx, cy + 54, "700 18px sans-serif", nbColor("#6b7280"))

        case "aurorachord":
            nbFill(ctx, nbColor("#03080c"), CGRect(x: 0, y: 0, width: W, height: H))
            for layer in 0..<4 {
                ctx.setFillColor(nbColor(layer % 2 == 1 ? "#5eead4" : "#a78bfa", 0.05 + 0.03 * Double(layer)).cgColor)
                ctx.beginPath()
                ctx.move(to: CGPoint(x: 0, y: H))
                var x: CGFloat = 0
                while x <= W {
                    ctx.addLine(to: CGPoint(x: x, y: H * 0.62 + CGFloat(sin(Double(x) / 120 + t * 0.6 + Double(layer))) * (30 + CGFloat(layer) * 16)))
                    x += 20
                }
                ctx.addLine(to: CGPoint(x: W, y: H))
                ctx.closePath(); ctx.fillPath()
            }
            nbTxt(ctx, nbNum(d.speed), W / 2, H * 0.48, "800 145px ui-monospace", nbColor("#f0fdfa"), "center", nbColor("#5eead4"))
            nbTxt(ctx, "KM / H", W / 2, H * 0.48 + 40, "600 16px sans-serif", nbColor("#5eead4"))
            nbTxt(ctx, nbNum(d.power) + " W", W / 2, H * 0.48 + 82, "800 26px ui-monospace", nbColor("#f0abfc"))

        case "puremap":
            nbFill(ctx, nbColor("#eef2f0"), CGRect(x: 0, y: 0, width: W, height: H))
            ctx.setStrokeColor(nbColor("rgba(71,85,105,0.10)").cgColor); ctx.setLineWidth(1)
            var gx: CGFloat = 0
            while gx < W { ctx.move(to: CGPoint(x: gx, y: 0)); ctx.addLine(to: CGPoint(x: gx, y: H)); ctx.strokePath(); gx += 60 }
            var gy2: CGFloat = 0
            while gy2 < H { ctx.move(to: CGPoint(x: 0, y: gy2)); ctx.addLine(to: CGPoint(x: W, y: gy2)); ctx.strokePath(); gy2 += 60 }
            nbFillRound(ctx, W / 2 - 100, 48, 200, 130, 14, nbColor("#1d4ed8"))
            nbTxt(ctx, nbNum(d.speed), W / 2 - 88, 150, "800 82px ui-monospace", .white, "left")
            nbTxt(ctx, "km/h", W / 2 + 88, 150, "700 16px sans-serif", nbColor("#bfdbfe"), "right")

        case "windline":
            nbFill(ctx, nbColor("#060912"), CGRect(x: 0, y: 0, width: W, height: H))
            ctx.setStrokeColor(nbColor("#6366f1").cgColor); ctx.setLineWidth(4)
            ctx.beginPath()
            ctx.move(to: CGPoint(x: -20, y: H * 0.7))
            ctx.addCurve(to: CGPoint(x: W + 20, y: H * 0.45),
                         control1: CGPoint(x: W * 0.3, y: H * 0.4 + CGFloat(20 * sin(t))),
                         control2: CGPoint(x: W * 0.6, y: H * 0.9))
            ctx.strokePath()
            nbTxt(ctx, nbNum(d.speed), W / 2, H * 0.46, "800 138px ui-monospace", nbColor("#e0e7ff"), "center", nbColor("#6366f1"))
            nbTxt(ctx, "KM/H", W / 2, H * 0.46 + 36, "700 16px ui-monospace", nbColor("#818cf8"))

        case "orbitalpost":
            nbFill(ctx, nbColor("#02040f"), CGRect(x: 0, y: 0, width: W, height: H))
            for p in 0..<70 {
                let px = (Double(p) * 131 + t * 12).remainder(dividingBy: Double(W))
                let py = (Double(p) * 67 + t * 4).remainder(dividingBy: Double(H))
                ctx.setFillColor(nbColor("#fde68a", 0.2 + 0.5 * abs(sin(t + Double(p)))).cgColor)
                ctx.fill(CGRect(x: px, y: py, width: 1.6, height: 1.6))
            }
            let cx = W / 2, cy = H * 0.5, r: CGFloat = 140
            let frac = max(0, min(1, (d.speed ?? 0) / 80))
            ctx.setStrokeColor(nbColor("#60a5fa", 0.25).cgColor); ctx.setLineWidth(12)
            ctx.addArc(center: CGPoint(x: cx, y: cy), radius: r,
                       startAngle: CGFloat(.pi * 0.7), endAngle: CGFloat(.pi * 2.3), clockwise: false)
            ctx.strokePath()
            nbArcSeg(ctx, cx, cy, r, .pi * 0.7, .pi * 1.6, 40, frac, 12) { _, _, on in
                on ? nbColor("#f472b6") : nbColor("rgba(255,255,255,0.05)")
            }
            nbTxt(ctx, nbNum(d.speed), cx, cy + 18, "800 112px ui-monospace", nbColor("#eff6ff"), "center", nbColor("#60a5fa"))
            nbTxt(ctx, "KM / H", cx, cy + 48, "600 15px sans-serif", nbColor("#93c5fd"))
            nbTxt(ctx, nbNum(d.power) + " W", cx, cy + 86, "800 26px ui-monospace", nbColor("#f472b6"))

        case "moon":
            nbFill(ctx, nbColor("#03060d"), CGRect(x: 0, y: 0, width: W, height: H))
            let cx = W / 2, cy = H * 0.5, r: CGFloat = 118
            let frac = max(0, min(1, (d.speed ?? 0) / 80))
            let ringCol = (d.power ?? 0) < -35 ? "#4ade80" : (d.power ?? 0) > 200 ? "#fb923c" : "#38bdf8"
            nbRadialFill(ctx, cx - 30, cy - 30, 10, r, [(0, nbColor("#e2e8f0")), (0.7, nbColor("#94a3b8")), (1, nbColor("#334155"))])
            ctx.fillEllipse(in: CGRect(x: cx - r * 0.8, y: cy - r * 0.8, width: r * 1.6, height: r * 1.6))
            ctx.setFillColor(nbColor("rgba(71,85,105,0.35)").cgColor)
            for cr in [(-30, -20, CGFloat(18)), (34, 12, CGFloat(24)), (-10, 44, CGFloat(12)), (50, -40, CGFloat(10))] {
                ctx.fillEllipse(in: CGRect(x: cx + CGFloat(cr.0) - cr.2, y: cy + CGFloat(cr.1) - cr.2, width: cr.2 * 2, height: cr.2 * 2))
            }
            nbArcSeg(ctx, cx, cy, r + 14, .pi * 0.75, .pi * 1.5, 48, max(0.05, frac), 8) { _, _, on in
                on ? nbColor(ringCol) : nbColor("rgba(255,255,255,0.05)")
            }
            nbTxt(ctx, nbNum(d.speed), cx, cy + 16, "800 96px ui-monospace", nbColor("#0f172a"), "center", nbColor(ringCol, 0.5))
            nbTxt(ctx, "KM/H", cx, cy + 44, "700 14px ui-monospace", nbColor("#1e293b"))

        case "lightdots":
            nbFill(ctx, .black, CGRect(x: 0, y: 0, width: W, height: H))
            let cx = W / 2, cy = H * 0.5
            let frac = max(0, min(1, (d.speed ?? 0) / 80))
            let pulse = (t * 0.32).truncatingRemainder(dividingBy: 1)
            ctx.setStrokeColor(nbColor("#fbbf24", 0.4 * (1 - pulse)).cgColor); ctx.setLineWidth(3)
            ctx.addArc(center: CGPoint(x: cx, y: cy), radius: 90 + CGFloat(pulse) * 300,
                       startAngle: 0, endAngle: 2 * .pi, clockwise: false)
            ctx.strokePath()
            for i in 0..<48 {
                let a = Double(i) / 48 * 2 * .pi, on = Double(i) < (frac * 48).rounded(.up)
                ctx.setFillColor(on ? nbColor("#fbbf24").cgColor : nbColor("rgba(253,230,138,0.12)").cgColor)
                let rr = on ? 5 : 3
                ctx.fillEllipse(in: CGRect(x: cx + CGFloat(cos(a)) * 118 - CGFloat(rr) / 2,
                                           y: cy + CGFloat(sin(a)) * 118 - CGFloat(rr) / 2,
                                           width: CGFloat(rr), height: CGFloat(rr)))
            }
            if (d.speed ?? 0) < 0.5 {
                nbTxt(ctx, "READY", cx, cy + 10, "800 46px ui-monospace", nbColor("#fde68a"), "center", nbColor("#fbbf24"))
            } else {
                nbTxt(ctx, nbNum(d.speed), cx, cy + 16, "800 108px ui-monospace", nbColor("#fde68a"), "center", nbColor("#fbbf24"))
            }
            nbTxt(ctx, "KM/H", cx, cy + 48, "600 14px sans-serif", nbColor("#fbbf24"))

        case "pocketarcade":
            nbFill(ctx, nbColor("#160c04"), CGRect(x: 0, y: 0, width: W, height: H))
            var px: CGFloat = 0
            while px < W {
                var py: CGFloat = 0
                while py < H { nbFill(ctx, nbColor("rgba(251,146,60,0.03)"), CGRect(x: px, y: py, width: 22, height: 22)); py += 24 }
                px += 24
            }
            nbTxt(ctx, nbNum(d.speed), W / 2, H * 0.48, "800 140px ui-monospace", nbColor("#fb923c"), "center", nbColor("#facc15"))
            nbTxt(ctx, "KM/H", W / 2, H * 0.48 + 38, "700 18px ui-monospace", nbColor("#facc15"))

        case "coinop":
            nbFill(ctx, nbColor("#140820"), CGRect(x: 0, y: 0, width: W, height: H))
            var px: CGFloat = 0, cell = 0
            while px < W {
                var py: CGFloat = 0; var cy2 = 0
                while py < H {
                    if (cell / 10 + cy2 / 10) % 2 == 0 { nbFill(ctx, nbColor("rgba(192,132,252,0.06)"), CGRect(x: px, y: py, width: 40, height: 40)) }
                    py += 40; cy2 += 40
                }
                px += 40; cell += 40
            }
            nbTxt(ctx, nbNum(d.speed), W / 2, H * 0.47, "800 132px ui-monospace", nbColor("#fb7185"), "center", nbColor("#c084fc"))
            nbTxt(ctx, "KM/H", W / 2, H * 0.47 + 36, "700 18px ui-monospace", nbColor("#e879f9"))
            nbTxt(ctx, nbNum(d.power) + " W", W / 2, H * 0.47 + 76, "800 24px ui-monospace", nbColor("#fbbf24"))

        default:
            draw(ctx, W, H, d, "hyper")
        }
    }

    // MARK: 主渲染入口（对齐 web render：主视觉 + 统一信息层 + 竖屏分支 + 异常回退）

    static func render(_ ctx: CGContext, _ W: CGFloat, _ H: CGFloat, _ themeId: String, _ d: NBDashData) {
        nbCanvasH = H
        let th = byId(themeId) ?? byId("hyper")!
        let dd = d
        let portrait = d.portrait
        ctx.saveGState()
        // b66 修复：UIGraphicsImageRenderer 的 context 已是 UIKit 语义（原点左上、y 向下），
        // 与网页 canvas 一致；此处不得再翻转，否则整幅仪表上下颠倒（b65 引入的镜像 bug）。
        if portrait {
            // 竖屏：每帧整幅铺底色（防上一帧残影，对齐 web b119），主视觉 clip 上半区
            // b79：visH 比例上调（0.45/0.47 → 0.59/0.578）——竖屏格子单行化省出的高度给了主视觉。
            // 必须与 drawInfoLayerPortrait 的 visH 完全一致。
            let visH = H * (H <= 800 ? 0.59 : 0.578)
            nbFill(ctx, th.light ? nbColor("#f2f4f7") : nbColor("#05070d"), CGRect(x: 0, y: 0, width: W, height: H))
            ctx.saveGState()
            ctx.clip(to: CGRect(x: 0, y: 0, width: W, height: visH))
            draw(ctx, W, visH, dd, th.id)
            ctx.restoreGState()
            drawInfoLayerPortrait(ctx, W, H, dd, th.palette, th.light)
        } else {
            draw(ctx, W, H, dd, th.id)
            drawInfoLayer(ctx, W, H, dd, th.palette, th.light)
        }
        ctx.restoreGState()
    }

    /// 便捷入口：渲染为 UIImage（scale 对齐屏幕）
    static func renderImage(_ W: CGFloat, _ H: CGFloat, _ themeId: String, _ d: NBDashData, scale: CGFloat) -> UIImage {
        let fmt = UIGraphicsImageRendererFormat()
        fmt.scale = scale
        fmt.opaque = true
        let r = UIGraphicsImageRenderer(size: CGSize(width: W, height: H), format: fmt)
        return r.image { rc in
            render(rc.cgContext, W, H, themeId, d)
        }
    }
}
