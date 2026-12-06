import SwiftUI
import UIKit

/// b65：网页版同款主仪表（NinebotDash v1.6.6 主题引擎 + 快捷切换条 + 8 要素卡 + 模拟骑行）。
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
    @Published var cards: [NBDashCard] = []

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

    struct NBDashCard {
        let label: String, value: String, color: Color
    }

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
        let avg: Double? = (trip ?? 0) > 0 && rideH > 0.002 ? ((trip! / rideH * 10).rounded() / 10) : nil

        var d = NBDashData()
        d.speed = speed
        d.maxSpeed = maxSpeed > 0 ? maxSpeed : nil
        d.battery = src["batteryPercent"]
        d.voltage = src["voltage"]
        d.power = power
        d.range = src["rangeKm"]
        d.trip = trip
        d.odometer = src["odometer"]
        d.avgSpeed = avg
        d.peakPower = peakPower != 0 ? peakPower : nil
        d.peakRegen = peakRegen != 0 ? peakRegen : nil
        d.longitudinalG = longitudinalG
        d.speedHistory = speedHistory
        d.tireFront = demo ? demoTireFront : nb.tireFront
        d.tireRear = demo ? demoTireRear : nb.tireRear
        d.tireTempF = src["tireTempF"]; d.tireTempR = src["tireTempR"]
        d.connected = nb.authenticated
        d.demo = demo
        d.durationSec = durationSec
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
        renderTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            self?.renderTick()
        }
    }

    private func renderTick() {
        let (size, portrait) = targetCanvas()
        canvasSize = size
        var d = assemble()
        d.portrait = portrait
        let scale = UIScreen.main.scale
        dashImage = NBDashThemes.renderImage(size.width, size.height, themeId, d, scale: scale)
        rebuildCards(d)
    }

    /// 8 要素卡（对齐 web b120 4 列网格：车速/电量/电压/功率/续航/单程/极速/胎压）
    private func rebuildCards(_ d: NBDashData) {
        let green = Color(hex: 0x10b981), amber = Color(hex: 0xf59e0b)
        let red = Color(hex: 0xf87171), main = Color(hex: 0xf1f5f9)
        let muted = Color(hex: 0x94a3b8)
        let battery = d.battery
        let bColor = battery == nil ? muted : battery! <= 20 ? red : battery! <= 50 ? amber : green
        let pColor = (d.power ?? 0) < 0 ? green : amber
        let speedSrc = d.speed != nil ? String(Int(d.speed!.rounded())) : "--"
        let tire = (d.tireFront == nil && d.tireRear == nil) ? "--"
            : String(format: "%.2f/%.2f", d.tireFront ?? 0, d.tireRear ?? 0)
        cards = [
            NBDashCard(label: "车速", value: speedSrc + " km/h", color: Color(hex: 0x0ea5e9)),
            NBDashCard(label: "电量", value: battery.map { String(format: "%.0f%%", $0) } ?? "--", color: bColor),
            NBDashCard(label: "电压", value: d.voltage.map { String(format: "%.1f V", $0) } ?? "--", color: main),
            NBDashCard(label: "功率", value: d.power.map { "\(Int($0.rounded())) W" } ?? "--", color: pColor),
            NBDashCard(label: "续航", value: d.range.map { String(format: "%.1f km", $0) } ?? "--", color: green),
            NBDashCard(label: "单程", value: d.trip.map { String(format: "%.2f km", $0) } ?? "--", color: main),
            NBDashCard(label: "极速", value: d.maxSpeed.map { "\(Int($0.rounded())) km/h" } ?? "--", color: amber),
            NBDashCard(label: "胎压", value: tire + " bar", color: main),
        ]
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
                Menu {
                    ForEach(Array(NBDashThemes.THEMES.filter { $0.tier == "official" }), id: \.id) { t in
                        Button(t.name) { vm.applyTheme(t.id) }
                    }
                    Divider()
                    ForEach(Array(NBDashThemes.THEMES.filter { $0.tier == "community" }), id: \.id) { t in
                        Button(t.name) { vm.applyTheme(t.id) }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Text("全部 20 套")
                        Image(systemName: "chevron.down").font(.caption2)
                    }
                    .font(.caption.weight(.medium))
                    .foregroundStyle(Color(hex: 0xf1f5f9))
                    .padding(.horizontal, 12).padding(.vertical, 7)
                    .background(Capsule().fill(Color(hex: 0x111827)))
                    .overlay(Capsule().stroke(Color(hex: 0x94a3b8).opacity(0.2), lineWidth: 1))
                }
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

// MARK: - 主仪表区（画布 + 切换条 + 要素卡，网页版仪表区块的 iOS 对应物）

struct NBDashSection: View {
    @ObservedObject var vm = NBDashVM.shared
    let textMuted = Color(hex: 0x94a3b8)
    let panelColor = Color(hex: 0x111827)
    let panelBorder = Color(hex: 0x94a3b8).opacity(0.2)

    private let columns = [GridItem(.adaptive(minimum: 150), spacing: 8)]

    var body: some View {
        VStack(spacing: 10) {
            NBDashCanvas(vm: vm)
            NBThemeQuickBar(vm: vm)
            LazyVGrid(columns: columns, spacing: 8) {
                ForEach(Array(vm.cards.enumerated()), id: \.offset) { _, card in
                    VStack(spacing: 3) {
                        Text(card.label).font(.caption2).foregroundStyle(textMuted)
                        Text(card.value)
                            .font(.system(.subheadline, design: .monospaced))
                            .fontWeight(.semibold)
                            .foregroundStyle(card.color)
                            .lineLimit(1)
                            .minimumScaleFactor(0.6)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
                    .background(RoundedRectangle(cornerRadius: 10).fill(panelColor))
                    .overlay(RoundedRectangle(cornerRadius: 10).stroke(panelBorder, lineWidth: 1))
                }
            }
        }
    }
}
