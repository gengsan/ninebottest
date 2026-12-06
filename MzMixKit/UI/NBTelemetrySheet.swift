import SwiftUI

/// NB 车机遥测面板（v1.3.0）——Encryption2 直读 DIS 板，对齐网页版 b121 能力：
/// 身份读取 → 临时配对（按键确认）/ 密钥登录 → 认证 → 连续刷新（快层 2Hz/中层 2s/慢层 30s/胎压 2s）
/// 要素卡 + 限速快捷开关 + 运行日志。
struct NBTelemetrySheet: View {
    @StateObject private var nb = NBSession(deviceName: "0WDAB2416J4314")
    @Environment(\.dismiss) private var dismiss
    @State private var devices: [DiscoveredDevice] = []
    @State private var pairingNote = ""
    @State private var keyInput = ""
    @State private var busy = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 12) {
                    statusCard
                    if nb.identity == nil && !nb.connecting { deviceList }
                    if let id = nb.identity { identityCard(id) }
                    if !nb.authenticated { authActions }
                    if nb.authenticated { telemetryCards; speedLockCard }
                    logCard
                }
                .padding()
            }
            .navigationTitle("NB 车机遥测")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") {
                        nb.stopContinuous()
                        dismiss()
                    }
                }
            }
        }
        .preferredColorScheme(.dark)
        .onAppear {
            _ = NBSelfTest.run()
            loadStoredKey()
            nb.onDeviceDiscovered = { d in
                if !devices.contains(where: { $0.id == d.id }) { devices.append(d) }
            }
        }
    }

    /// 身份读取成功且有已存密钥时自动登录（v1.3.1：配对过/导入过即免按键免输入）
    private func autoLoginIfStored() async {
        guard nb.identity?.savedKey == true, let hex = storedKeyHex, !nb.authenticated else { return }
        pairingNote = "检测到已存密钥，自动登录中…"
        await doLogin(hex: hex)
    }

    // MARK: 状态卡

    private var statusCard: some View {
        HStack(spacing: 10) {
            Circle()
                .fill(nb.authenticated ? Color.green : (nb.connecting ? Color.orange : Color.gray))
                .frame(width: 9, height: 9)
            Text(nb.authenticated ? "已认证 · 连续刷新\(nb.contOn ? "中" : "停")" : nb.statusText)
                .font(.subheadline.weight(.semibold))
            Spacer()
            Button(nb.connecting || nb.identity != nil ? "断开" : "扫描车机") {
                if nb.connecting || nb.identity != nil {
                    nb.stopContinuous()
                    nb.transport.disconnect()
                    devices.removeAll()
                } else {
                    devices.removeAll()
                    nb.startDeviceScan()
                }
            }
            .font(.caption.weight(.semibold))
            .buttonStyle(.borderedProminent)
            .tint(.cyan)
            .disabled(busy)
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color(hex: 0x111827)))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color(hex: 0x94a3b8).opacity(0.2), lineWidth: 1))
    }

    // MARK: 设备列表

    private var deviceList: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("发现的车机（点选连接）").font(.caption).foregroundStyle(.gray)
            if devices.isEmpty {
                Text("扫描中…（车机需通电）").font(.caption2).foregroundStyle(.gray)
            }
            ForEach(devices) { d in
                Button {
                    busy = true
                    nb.connectSelected(id: d.id)
                    Task {
                        await nb.tryIdentifyWhenReady()
                        await autoLoginIfStored()
                        busy = false
                    }
                } label: {
                    HStack {
                        Text(d.name.isEmpty ? "(无名设备)" : d.name).font(.caption.monospaced())
                        Spacer()
                        Text("RSSI \(d.rssi)").font(.caption2).foregroundStyle(.gray)
                    }
                }
                .buttonStyle(.bordered)
                .disabled(busy)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color(hex: 0x111827)))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color(hex: 0x94a3b8).opacity(0.2), lineWidth: 1))
    }

    // MARK: 身份卡

    private func identityCard(_ id: NBSession.NBIdentity) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("SN \(id.serial)").font(.caption.monospaced())
            Text("savedKey \(id.savedKey ? "是（可登录）" : "否（需临时配对）")")
                .font(.caption2).foregroundStyle(.gray)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color(hex: 0x111827)))
    }

    // MARK: 认证操作

    private var authActions: some View {
        VStack(spacing: 8) {
            if nb.identity?.savedKey == true {
                Button {
                    loginWithStoredKey()
                } label: {
                    Text(storedKeyHex != nil ? "用已存密钥登录（\(String(storedKeyHex!.prefix(4)))…\(String(storedKeyHex!.suffix(4)))）" : "用已保存密钥登录")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .tint(.cyan)
                .disabled(busy || storedKeyHex == nil)
            }
            // v1.3.1：导入框常显——网页版配对密钥直接粘贴登录，免按车机按键
            TextField("粘贴网页版/其他端配对密钥（32 位 hex）", text: $keyInput)
                .font(.caption.monospaced())
                .textFieldStyle(.roundedBorder)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.characters)
            Button("导入密钥并登录") { loginWithKeyInput() }
                .buttonStyle(.bordered)
                .disabled(busy || keyInput.count != 32)
            Button {
                runPairing()
            } label: {
                Text("临时配对认证（按车机按键确认）").frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .tint(.orange)
            .disabled(busy)
            if !pairingNote.isEmpty {
                Text(pairingNote).font(.caption2).foregroundStyle(.orange)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color(hex: 0x111827)))
    }

    @State private var storedKeyHex: String?

    /// Keychain 优先，历史 UserDefaults 密钥自动迁移（v1.3.1）
    private func loadStoredKey() {
        if let k = NBKeyStore.loadHex() { storedKeyHex = k; return }
        if let legacy = UserDefaults.standard.string(forKey: "mzmix.nb.key16"), legacy.count == 32 {
            let bytes = hexBytes(legacy)
            if bytes.count == 16 {
                NBKeyStore.save(bytes)
                storedKeyHex = legacy.uppercased()
            }
        }
    }

    private func loginWithStoredKey() {
        guard let hex = storedKeyHex else {
            pairingNote = "本机未保存过密钥，请临时配对或从网页版导入"
            return
        }
        runLogin(hex: hex)
    }

    private func loginWithKeyInput() {
        runLogin(hex: keyInput)
    }

    private func runLogin(hex: String) {
        busy = true
        pairingNote = "密钥登录中…"
        Task {
            await doLogin(hex: hex)
            busy = false
        }
    }

    private func doLogin(hex: String) async {
        guard hex.count == 32 else { return }
        let bytes = hexBytes(hex)
        guard bytes.count == 16 else { return }
        do {
            try await nb.login(key16: bytes)
            pairingNote = ""
            storedKeyHex = nbHex(bytes)
            onAuthenticated()
        } catch {
            pairingNote = "登录失败：\(error.localizedDescription)"
        }
    }

    private func hexBytes(_ hex: String) -> [UInt8] {
        let u = hex.uppercased()
        return (0..<(u.count / 2)).compactMap { i -> UInt8? in
            let s = u.index(u.startIndex, offsetBy: i * 2)
            let e = u.index(s, offsetBy: 2)
            return UInt8(u[s..<e], radix: 16)
        }
    }

    private func runPairing() {
        busy = true
        pairingNote = "配对开始…"
        Task {
            do {
                let key = try await nb.pair { note in
                    DispatchQueue.main.async { pairingNote = note }
                }
                storedKeyHex = nbHex(key)
                pairingNote = "配对成功，密钥已存 Keychain"
                onAuthenticated()
            } catch {
                pairingNote = "配对失败：\(error.localizedDescription)"
            }
            busy = false
        }
    }

    private func onAuthenticated() {
        nb.startContinuous()
    }

    // MARK: 要素卡

    private var telemetryCards: some View {
        LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible()), GridItem(.flexible()), GridItem(.flexible())], spacing: 8) {
            teleCard("车速", fmt(nb.tele["speedKmh"], "%.0f") + " km/h", .cyan)
            teleCard("电量", nb.tele["batteryPercent"].map { "\(Int($0))%" } ?? "--", batteryTint)
            teleCard("电压", fmt(effectiveVoltage, "%.1f") + " V")
            teleCard("功率", fmt(nb.tele["powerWatts"], "%.0f") + " W", (nb.tele["powerWatts"] ?? 0) < 0 ? .green : .orange)
            teleCard("续航", fmt(nb.tele["rangeKm"], "%.1f") + " km", .green)
            teleCard("总里程", fmt(nb.tele["odometer"], "%.1f") + " km")
            teleCard("限速", speedLockText, speedLockTint)
            teleCard("胎压", tireText, .teal)
        }
    }

    private func teleCard(_ label: String, _ value: String, _ color: Color = .primary) -> some View {
        VStack(spacing: 3) {
            Text(label).font(.caption2).foregroundStyle(.gray)
            Text(value)
                .font(.system(.caption, design: .monospaced).weight(.semibold))
                .foregroundStyle(color == .primary ? Color.white : color)
                .lineLimit(1).minimumScaleFactor(0.7)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color(hex: 0x111827)))
    }

    private func fmt(_ v: Double?, _ f: String) -> String {
        guard let v = v else { return "--" }
        return String(format: f, v)
    }

    private var effectiveVoltage: Double? { nb.tele["voltageAlt"] ?? nb.tele["voltage"] }
    private var batteryTint: Color {
        switch nb.tele["batteryPercent"] {
        case .some(let p) where p <= 20: return .red
        case .some(let p) where p <= 50: return .orange
        case .some: return .green
        default: return .gray
        }
    }
    private var speedLockText: String {
        let lock = nb.tele["speedLock"]
        if lock == nil { return "--" }
        if lock == 0 { return "不限速" }
        let rated = nb.tele["ratedSpeed"].map { String(format: "%.0f", $0) } ?? "?"
        return "\(Int(lock!))/\(rated)"
    }
    private var speedLockTint: Color { (nb.tele["speedLock"] ?? 1) == 0 ? .green : .orange }
    private var tireText: String {
        guard let f = nb.tireFront, let r = nb.tireRear else { return "--" }
        return String(format: "%.2f/%.2f", f, r)
    }

    // MARK: 限速快捷开关

    private var speedLockCard: some View {
        HStack(spacing: 8) {
            Button("按 25 合规") {
                Task { try? await nb.setSpeedLock(kmh: 25) }
            }
            .buttonStyle(.bordered).tint(.orange)
            Button("解除限速") {
                Task { try? await nb.setSpeedLock(kmh: 0) }
            }
            .buttonStyle(.bordered).tint(.red)
            Button(nb.contOn ? "停连续刷新" : "开连续刷新") {
                if nb.contOn { nb.stopContinuous() } else { nb.startContinuous() }
            }
            .buttonStyle(.bordered).tint(.cyan)
        }
        .font(.caption)
        .padding(12)
        .frame(maxWidth: .infinity)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color(hex: 0x111827)))
    }

    // MARK: 日志

    private var logCard: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("运行日志（最近 \(nb.logs.count) 条）").font(.caption).foregroundStyle(.gray)
            ForEach(Array(nb.logs.suffix(40).reversed().enumerated()), id: \.offset) { _, line in
                Text(line).font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.gray).lineLimit(2)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color(hex: 0x111827)))
    }
}
