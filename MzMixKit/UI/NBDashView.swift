import SwiftUI
import UIKit

/// b65：网页版同款主仪表（NinebotDash v1.6.6 主题引擎 + 快捷切换条 + 模拟骑行）。
/// b70：移除下方 8 要素卡（与仪表面板信息层完整重复），要素统一由主题画布呈现。
/// 数据双源：NBSession.shared 实车遥测（连续刷新） / 模拟骑行种子引擎，与 web app.js 同口径。

// MARK: - 仪表视图模型（聚合 NB 实车 / 模拟两路数据源）

final class NBDashVM: ObservableObject {
    static let shared = NBDashVM()

    let nb: NBSession
    @Published var themeId: String
    @Published var recent: [String]
    @Published var dayTheme: String
    @Published var nightTheme: String
    @Published var demo = false
    @Published var dashImage: UIImage?
    @Published var canvasSize: CGSize = CGSize(width: 848, height: 480)
    @Published var thumbs: [String: UIImage] = [:]
    private var thumbsBuilt = false

    // 聚合状态（对齐 web onTelemetry）
    private var maxSpeed: Double = 0
    private var peakPower: Double = 0
    private var peakRegen: Double = 0
    private var lastSpeed: Double?
    private var lastSpeedAt: Date?
    private var speedHistory: [Double] = []
    private var rideStartAt = Date()
    private var longitudinalG: Double = 0

    // 模拟骑行状态
    private var demoTele: [String: Double] = [:]
    private var demoTimer: Timer?
    private var renderTimer: Timer?
    private let clockFmt: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    init(nb: NBSession = .shared) {
        self.nb = nb
        let d = UserDefaults.standard
        themeId = d.string(forKey: "mzmix.ndash.theme") ?? "hyper"
        dayTheme = d.string(forKey: "mzmix.ndash.dayTheme") ?? "daylight"
        nightTheme = d.string(forKey: "mzmix.ndash.nightTheme") ?? "hyper"
        recent = (try? JSONDecoder().decode([String].self, from: d.data(forKey: "mzmix.ndash.recent") ?? Data())) ?? []
        startRenderLoop()
    }

    func applyTheme(_ id: String) {
        guard NBDashThemes.byId(id) != nil else { return }
        themeId = id
        UserDefaults.standard.set(id, forKey: "mzmix.ndash.theme")
        if NBDashThemes.byId(id)?.light == true { dayTheme = id; UserDefaults.standard.set(id, forKey: "mzmix.ndash.dayTheme") }
        else { nightTheme = id; UserDefaults.standard.set(id, forKey: "mzmix.ndash.nightTheme") }
        var r = recent.filter { $0 != id }
        r.insert(id, at: 0)
        if r.count > 3 { r = Array(r.prefix(3)) }
        recent = r
        if let data = try? JSONEncoder().encode(r) { UserDefaults.standard.set(data, forKey: "mzmix.ndash.recent") }
    }

    func applyDay() { applyTheme(dayTheme) }
    func applyNight() { applyTheme(nightTheme) }

    // MARK: 主题缩略图（b79，对齐 web-b125：静态样例数据每主题渲染一次，点图即切换）

    func buildThumbs() {
        guard !thumbsBuilt else { return }
        thumbsBuilt = true
        var d = NBDashData()
        d.speed = 32; d.maxSpeed = 45; d.battery = 68; d.voltage = 70.7; d.power = 620
        d.range = 32; d.trip = 12.3; d.odometer = 1286.4; d.avgSpeed = 19.5
        d.peakPower = 980; d.peakRegen = -240; d.longitudinalG = 0.12
        d.speedHistory = [8, 14, 22, 30, 26, 34, 32, 28, 36, 40, 32, 24, 18, 26, 32]
        d.tireFront = 2.4; d.tireRear = 2.35; d.tireTempF = 31; d.tireTempR = 33
        d.durationSec = 1420; d.connected = true; d.clockSec = "12:00:00"; d.t = 0
        // b132：模拟骑行也给出档位/氮气，避免演示时徽章缺失
        d.gear = "D"; d.nos = 0; d.locked = false
        for t in NBDashThemes.THEMES {
            // b82 修复：主题主视觉字号/坐标按 848×480 主画布的绝对像素设计（速度数字 116~168px），
            // 直接在 232×132 缩略图分辨率渲染会变成"速度数字占满整张缩略图"。
            // 改为先按原尺寸渲染一帧，再等比缩小到 232×132——与主仪表观感一致。对齐 web-b128。
            let full = NBDashThemes.renderImage(848, 480, t.id, d, scale: 1)
            let fmt = UIGraphicsImageRendererFormat()
            fmt.scale = 1
            fmt.opaque = true
            let r = UIGraphicsImageRenderer(size: CGSize(width: 232, height: 132), format: fmt)
            thumbs[t.id] = r.image { _ in
                full.draw(in: CGRect(x: 0, y: 0, width: 232, height: 132))
            }
        }
    }

    // MARK: 模拟骑行（对齐 web seedDemoTelemetry + toggleDemo，b119 全舍入口径）

    func toggleDemo() {
        demo.toggle()
        if demo {
            seedDemo()
            demoTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
                self?.demoTick()
            }
        } else {
            demoTimer?.invalidate(); demoTimer = nil
        }
    }

    private func seedDemo() {
        demoTele = [:]
        demoTele["batteryPercent"] = 88
        demoTele["voltage"] = 67.2
        demoTele["voltageAlt"] = 66.8
        demoTele["powerWatts"] = 0
        demoTele["rangeKm"] = 32
        demoTele["trip"] = 0
        demoTele["odometer"] = 1286.4
        demoTele["avgSpeed"] = 0
        demoTele["speedKmh"] = 0
        demoTele["speedLock"] = 25
        rideStartAt = Date()
        maxSpeed = 0; peakPower = 0; peakRegen = 0
        speedHistory = []; lastSpeed = 0; longitudinalG = 0
        // 胎压种子（web tele.tireFront 等价字段）
        demoTireFront = 2.4; demoTireRear = 2.35
    }

    var demoTireFront: Double?
    var demoTireRear: Double?

    private func demoTick() {
        let prev = demoTele["speedKmh"] ?? 0
        let speed = max(0, min(45, prev + (Double.random(in: 0..<1) - 0.45) * 4))
        demoTele["speedKmh"] = speed
        maxSpeed = max(maxSpeed, speed)
        speedHistory.append(speed)
        if speedHistory.count > 60 { speedHistory.removeFirst(speedHistory.count - 60) }
        let power = (speed * 12 + (Double.random(in: 0..<1) - 0.5) * 60).rounded()
        demoTele["powerWatts"] = power
        peakPower = max(peakPower, power)
        peakRegen = min(peakRegen, power)
        let g = ((speed - prev) / 3.6) / 0.5 / 9.81
        longitudinalG = max(-1.2, min(1.2, (g * 100).rounded() / 100))
        let trip = ((demoTele["trip"] ?? 0) + speed / 3600 * 0.5)
        demoTele["trip"] = (trip * 100).rounded() / 100
        demoTele["odometer"] = (((demoTele["odometer"] ?? 0) + speed / 3600 * 0.5) * 100).rounded() / 100
        let rideH = Date().timeIntervalSince(rideStartAt) / 3600000
        if rideH > 0.002 { demoTele["avgSpeed"] = (demoTele["trip"]! / rideH * 10).rounded() / 10 }
        demoTele["rangeKm"] = max(0, ((32 - demoTele["trip"]! * 1.1) * 10).rounded() / 10)
        let battery = max(1, (88 - demoTele["trip"]! * 0.45).rounded())
        demoTele["batteryPercent"] = battery
        demoTele["voltage"] = ((60 + battery * 0.084) * 10).rounded() / 10
        demoTele["voltageAlt"] = ((demoTele["voltage"]! - 0.4) * 10).rounded() / 10
    }

    // MARK: 数据聚合（对齐 web renderDash 的 d 组装）

    private var currentSpeed: Double? {
        if demo { return demoTele["speedKmh"] }
        if nb.authenticated || (nb.tele["speedKmh"] ?? 0) > 0 { return nb.tele["speedKmh"] }
        return nil
    }

    private func assemble() -> NBDashData {
        let src = demo ? demoTele : nb.tele
        let speed = currentSpeed
        // 聚合：速度历史/极速/峰值/G（实车与模拟统一在此累计）
        if let v = speed, v != lastSpeed {
            let now = Date()
            if let last = lastSpeedAt, let lv = lastSpeed, lv != v {
                let dt = now.timeIntervalSince(last)
                if dt > 0.05, dt < 3 {
                    let g = ((v - lv) / 3.6) / dt / 9.81
                    longitudinalG = max(-1.2, min(1.2, (g * 100).rounded() / 100))
                }
            }
            speedHistory.append(v)
            if speedHistory.count > 60 { speedHistory.removeFirst(speedHistory.count - 60) }
            maxSpeed = max(maxSpeed, v)
            lastSpeed = v; lastSpeedAt = now
        }
        let power = src["powerWatts"]
        if let p = power { peakPower = max(peakPower, p); peakRegen = min(peakRegen, p) }
        let trip: Double? = demo ? demoTele["trip"] : (nb.tripKm > 0 ? nb.tripKm : nil)
        let durationSec = Date().timeIntervalSince(rideStartAt)
        let rideH = durationSec / 3600
        // b132：均速优先用车机单程均速（0x27），无值时退回本地累计行程 / 骑行时长
        let carAvg = src["tripAvgSpeed"]
        let avg: Double? = (carAvg != nil) ? carAvg
            : ((trip ?? 0) > 0 && rideH > 0.002 ? ((trip! / rideH * 10).rounded() / 10) : nil)
        // b132：极速优先用车机单程极速（0x24），无值时用本地会话峰值
        let carMax = src["tripMaxSpeed"]
        let maxShown: Double? = (carMax != nil && carMax! > 0) ? carMax : (maxSpeed > 0 ? maxSpeed : nil)
        // b132：时长优先用车机单程运行时长（0xBA，秒）
        let carDur = src["tripDurationSec"]
        let durShown: Double = carDur ?? durationSec
        // b132：续航口径——「精准」= 0xAF（动态精准），「常规」= 0x25（标准预估）；两者都常读
        let rangeMode = UserDefaults.standard.string(forKey: "mzmix.nb.rangemode") ?? "precise"
        let preciseRange = src["rangeKm"]
        let coarseRange = src["rangeCoarseKm"]
        let rangeVal: Double? = rangeMode == "standard" ? (coarseRange ?? preciseRange) : (preciseRange ?? coarseRange)

        var d = NBDashData()
        d.speed = speed
        d.maxSpeed = maxShown
        d.battery = src["batteryPercent"]
        d.voltage = src["voltage"]
        d.power = power
        d.range = rangeVal
        d.trip = trip
        d.odometer = src["odometer"]
        d.avgSpeed = avg
        d.gear = demo ? "D" : nb.gearLabel
        d.locked = demo ? false : nb.vehicleLocked
        d.nos = src["nos"]
        d.rangeMode = rangeMode
        d.peakPower = peakPower != 0 ? peakPower : nil
        d.peakRegen = peakRegen != 0 ? peakRegen : nil
        d.longitudinalG = longitudinalG
        d.speedHistory = speedHistory
        d.tireFront = demo ? demoTireFront : nb.tireFront
        d.tireRear = demo ? demoTireRear : nb.tireRear
        d.tireTempF = src["tireTempF"]; d.tireTempR = src["tireTempR"]
        d.connected = nb.authenticated
        d.demo = demo
        d.durationSec = durShown
        d.clockSec = clockFmt.string(from: Date())
        d.t = Date().timeIntervalSince1970
        return d
    }

    /// 竖屏判定：对齐 web（innerWidth<720 && innerHeight>innerWidth*1.05；≥400 大屏档）
    private func targetCanvas() -> (CGSize, Bool) {
        let bounds = UIScreen.main.bounds.size
        let portrait = bounds.width < 720 && bounds.height > bounds.width * 1.05
        let bigPhone = portrait && bounds.width >= 400
        if portrait {
            return (bigPhone ? CGSize(width: 440, height: 760) : CGSize(width: 420, height: 900), true)
        }
        return (CGSize(width: 848, height: 480), false)
    }

    private func startRenderLoop() {
        // b76 省电：0.25s→0.5s（仪表数据 2.5Hz 更新，2fps 重绘足够；减少 CoreGraphics 全量绘制一半）
        renderTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            self?.renderTick()
        }
    }

    /// b76 省电：App 进后台停仪表重绘，回前台恢复并立即补画一帧。
    func setRenderActive(_ active: Bool) {
        if active {
            if renderTimer == nil { startRenderLoop() }
            renderTick()
        } else {
            renderTimer?.invalidate()
            renderTimer = nil
        }
    }

    private func renderTick() {
        let (size, portrait) = targetCanvas()
        canvasSize = size
        var d = assemble()
        d.portrait = portrait
        let scale = UIScreen.main.scale
        dashImage = NBDashThemes.renderImage(size.width, size.height, themeId, d, scale: scale)
    }

    deinit {
        renderTimer?.invalidate()
        demoTimer?.invalidate()
    }
}

// MARK: - 仪表画布

struct NBDashCanvas: View {
    @ObservedObject var vm: NBDashVM

    var body: some View {
        Group {
            if let img = vm.dashImage {
                Image(uiImage: img)
                    .resizable()
                    .aspectRatio(vm.canvasSize.width / vm.canvasSize.height, contentMode: .fit)
            } else {
                Rectangle().fill(Color(hex: 0x05070d))
                    .aspectRatio(848 / 480, contentMode: .fit)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12)
            .stroke(Color(hex: 0x94a3b8).opacity(0.2), lineWidth: 1))
        .shadow(color: .black.opacity(0.5), radius: 8, y: 3)
    }
}

// MARK: - 主题快捷切换条（对齐 web b121：☀/☾ + 最近 3 + 全部下拉兜底）

struct NBThemeQuickBar: View {
    @ObservedObject var vm: NBDashVM

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                quickBtn("☀ 白天", tint: Color(hex: 0xf59e0b)) { vm.applyDay() }
                quickBtn("☾ 夜间", tint: Color(hex: 0x38bdf8)) { vm.applyNight() }
                ForEach(vm.recent, id: \.self) { id in
                    if let t = NBDashThemes.byId(id) {
                        chip(t.name, active: id == vm.themeId) { vm.applyTheme(id) }
                    }
                }
                // b79：缩略图墙已列出全部主题，原主题下拉菜单不再需要
            }
            .padding(.horizontal, 2)
        }
    }

    private func quickBtn(_ title: String, tint: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(Color(hex: 0x1f2937))
                .padding(.horizontal, 12).padding(.vertical, 7)
                .background(Capsule().fill(tint))
        }
    }

    private func chip(_ title: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.caption)
                .foregroundStyle(active ? Color(hex: 0x0ea5e9) : Color(hex: 0xf1f5f9))
                .padding(.horizontal, 10).padding(.vertical, 7)
                .background(Capsule().fill(Color(hex: 0x111827)))
                .overlay(Capsule().stroke(active ? Color(hex: 0x0ea5e9).opacity(0.6)
                                          : Color(hex: 0x94a3b8).opacity(0.2), lineWidth: 1))
        }
    }
}

// MARK: - 主题缩略图墙（b79，对齐 web-b125：全部主题横向滚动，点图即切换）

struct NBThemeThumbStrip: View {
    @ObservedObject var vm: NBDashVM

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 10) {
                ForEach(NBDashThemes.THEMES, id: \.id) { t in
                    Button { vm.applyTheme(t.id) } label: {
                        VStack(spacing: 4) {
                            Group {
                                if let img = vm.thumbs[t.id] {
                                    Image(uiImage: img).resizable().aspectRatio(contentMode: .fit)
                                } else {
                                    Rectangle().fill(Color(hex: 0x05070d))
                                        .aspectRatio(232 / 132, contentMode: .fit)
                                }
                            }
                            .frame(width: 116, height: 66)
                            .clipShape(RoundedRectangle(cornerRadius: 6))
                            .overlay(RoundedRectangle(cornerRadius: 6)
                                .stroke(t.id == vm.themeId ? Color(hex: 0x0ea5e9)
                                        : Color(hex: 0x94a3b8).opacity(0.2), lineWidth: t.id == vm.themeId ? 1.5 : 1))
                            Text(t.name)
                                .font(.caption2)
                                .lineLimit(1)
                                .foregroundStyle(t.id == vm.themeId ? Color(hex: 0x0ea5e9) : Color(hex: 0x94a3b8))
                        }
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 2)
        }
        .onAppear { vm.buildThumbs() }
    }
}

// MARK: - 主仪表区（画布 + 切换条 + 要素卡，网页版仪表区块的 iOS 对应物）

struct NBDashSection: View {
    @ObservedObject var vm = NBDashVM.shared

    var body: some View {
        VStack(spacing: 10) {
            NBDashCanvas(vm: vm)
            NBThemeQuickBar(vm: vm)
            NBThemeThumbStrip(vm: vm)
            // b70：移除下方 8 要素卡——仪表面板对所有主题、横竖屏都已完整覆盖
            // 车速/电量/电压/功率/续航/单程/极速/胎压，下方网格属完整重复且挤占仪表空间。
        }
    }
}
