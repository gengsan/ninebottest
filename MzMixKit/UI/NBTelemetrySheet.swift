import SwiftUI

/// NB 车机遥测面板（v1.3.0）——Encryption2 直读 DIS 板，对齐网页版 b121 能力：
/// 身份读取 → 临时配对（按键确认）/ 密钥登录 → 认证 → 连续刷新（快层 2Hz/中层 2s/慢层 30s/胎压 2s）
/// 要素卡 + 限速快捷开关 + 运行日志。
struct NBTelemetrySheet: View {
    @ObservedObject private var nb = NBSession.shared
    @Environment(\.dismiss) private var dismiss
    @State private var devices: [DiscoveredDevice] = []
    /// b75：当前扫描模式。true=九号专用（按车型前缀过滤），false=全部设备（不过滤）。
    @State private var scanNinebotOnly = true
    @State private var pairingNote = ""
    @State private var keyInput = ""
    @State private var busy = false

    // MARK: v1.4.6 新增状态
    // 限速读取
    @State private var speedStateText = "—"
    // BFG 容量档位配置
    @State private var bfgCapIndex = 2
    @State private var bfgVoltage = 0
    @State private var bfgProbeText = "尚未探测"
    @State private var bfgBusy = false
    @State private var bfgConfirm = false
    @State private var bfgConfirmMessage = ""
    // 固件型号 / 车型目录
    @State private var selectedProfile = "未测试固件"
    // 操作列表 / OTA
    @State private var selectedFwName = ""
    @State private var otaConfirm1 = false
    @State private var otaConfirm2 = false
    @State private var otaBusy = false
    @State private var otaStage = ""
    @State private var otaPercent = 0
    // BMS 扫描
    @State private var bmsBusy = false
    @State private var bmsSummary = "尚未扫描"

    private var pendingFw: NBFirmwareMeta? { NBFirmwareCatalog.find(selectedFwName) }
    private var pendingFwLabel: String { pendingFw?.label ?? selectedFwName }
    private var pendingFwBoard: String { pendingFw?.board ?? "DIS" }

    private var bfgProfile: Int { NBBfg.makeProfile(capacityIndex: bfgCapIndex, voltageCode: bfgVoltage) }
    private var bfgAh: Double {
        (bfgCapIndex == 5 && bfgVoltage == 2) ? 24.5 : NBBfg.coreAh[bfgCapIndex]
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 12) {
                    statusCard
                    if nb.identity == nil && !nb.connecting { deviceList }
                    if let id = nb.identity { identityCard(id) }
                    if !nb.authenticated { authActions }
                    if nb.authenticated {
                        rangeModeCard
                        telemetryCards
                        speedLockCard
                        speedStateCard
                        bfgCard
                        firmwareCard
                        otaCard
                        bmsCard
                    }
                    logCard
                }
                .padding()
            }
            .navigationTitle("NB 车机遥测")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    // b74：刷新归会话所有，关闭面板只 dismiss，不停连续刷新。
                    // 主界面仪表与本页面共用 NBSession.shared，关掉面板后仪表应继续更新。
                    // 只有真正「断开」按钮才停刷新并断 GATT。
                    Button("关闭") { dismiss() }
                }
            }
        }
        .preferredColorScheme(.dark)
        .alert("确认固件写入 · 第 1 次", isPresented: $otaConfirm1) {
            Button("取消", role: .cancel) {}
            Button("继续", role: .destructive) { otaConfirm2 = true }
        } message: {
            Text("即将写入 \(pendingFwLabel)。请确认车型、板号与固件完全匹配；写错可能导致仪表失效。")
        }
        .alert("确认固件写入 · 第 2 次（最终）", isPresented: $otaConfirm2) {
            Button("取消", role: .cancel) {}
            Button("确认写入", role: .destructive) { Task { await runOta() } }
        } message: {
            Text("再次确认：写入 \(pendingFwLabel) 到 \(pendingFwBoard)。此操作不可撤销，写入中请勿断开蓝牙。")
        }
        .alert("确认写入 BFG 容量档位", isPresented: $bfgConfirm) {
            Button("取消", role: .cancel) {}
            Button("写入", role: .destructive) { Task { await writeBfgProfile() } }
        } message: {
            Text(bfgConfirmMessage)
        }
        .onAppear {
            _ = NBSelfTest.run()
            loadStoredKey()
            nb.onDeviceDiscovered = { d in
                if !devices.contains(where: { $0.id == d.id }) { devices.append(d) }
            }
        }
    }

    /// 身份读取成功且有已存密钥时自动登录。
    /// b84：密钥库按蓝牙信号匹配——身份 SN 优先、广播 GATT 名兜底，多台车密钥共存互不干扰。
    private func autoLoginIfStored() async {
        guard nb.identity?.savedKey == true, !nb.authenticated else { return }
        let sn = nb.identity?.serial ?? ""
        guard let hex = NBKeyStore.loadHex(matching: sn, name: nb.deviceName) else {
            pairingNote = "密钥库无 \(sn) 的密钥（可临时配对或从网页版导入）"
            return
        }
        pairingNote = "已匹配 \(sn) 的本地密钥，自动登录中…"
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
            if nb.connecting || nb.identity != nil {
                Button("断开") {
                    nb.stopContinuous()
                    nb.transport.disconnect()
                    devices.removeAll()
                }
                .font(.caption.weight(.semibold))
                .buttonStyle(.borderedProminent)
                .tint(.cyan)
                .disabled(busy)
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color(hex: 0x111827)))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color(hex: 0x94a3b8).opacity(0.2), lineWidth: 1))
    }

    // MARK: 设备列表

    private var deviceList: some View {
        VStack(alignment: .leading, spacing: 8) {
            // b75：对齐网页端两个扫描按钮——九号专用（车型前缀过滤）/ 全部设备（不过滤）。
            HStack(spacing: 8) {
                Button {
                    scanNinebotOnly = true
                    startScan()
                } label: {
                    Label("九号专用", systemImage: "bicycle")
                        .font(.caption.weight(.semibold))
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .tint(scanNinebotOnly ? .cyan : .gray)

                Button {
                    scanNinebotOnly = false
                    startScan()
                } label: {
                    Label("全部设备", systemImage: "antenna.radiowaves.left.and.right")
                        .font(.caption.weight(.semibold))
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .tint(scanNinebotOnly ? .gray : .cyan)
            }
            .disabled(busy)

            Text(scanNinebotOnly
                 ? "九号专用：仅列出 \(ninebotNamePrefixes.count) 种已知车型前缀的广播（车机需通电）"
                 : "全部设备：列出所有 BLE 广播，含非九号设备（可手动点选尝试）")
                .font(.caption2).foregroundStyle(.gray)

            Divider()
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
                        // b84：广播名命中密钥库时提示（连接后按 SN 自动匹配登录）
                        if keyEntries.contains(where: { $0.deviceName == d.name || $0.sn == d.name }) {
                            Text("已存密钥").font(.caption2.weight(.semibold)).foregroundStyle(.cyan)
                        }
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

    /// 按当前模式（scanNinebotOnly）重新扫描。切换模式会清空旧列表。
    private func startScan() {
        devices.removeAll()
        nb.startDeviceScan(ninebotOnly: scanNinebotOnly)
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
            // b84：多车机密钥库列表——每台车一条，连接后按 SN/GATT 名自动匹配登录
            if !keyEntries.isEmpty {
                Divider()
                Text("本机密钥库（\(keyEntries.count) 台车机 · 连接后按蓝牙信号自动匹配）")
                    .font(.caption2.weight(.semibold)).foregroundStyle(.gray)
                ForEach(keyEntries, id: \.keyHex) { e in
                    HStack(alignment: .top) {
                        VStack(alignment: .leading, spacing: 1) {
                            Text(e.sn.isEmpty ? (e.deviceName.isEmpty ? "未识别车机（迁移密钥）" : "名称 \(e.deviceName)") : "SN \(e.sn)")
                                .font(.caption2.monospaced())
                            Text("\(e.keyHex.prefix(4))…\(e.keyHex.suffix(4))")
                                .font(.caption2).foregroundStyle(.gray)
                        }
                        Spacer()
                        Button("删除") {
                            NBKeyStore.remove(keyHex: e.keyHex)
                            loadStoredKey()
                            pairingNote = "已从密钥库删除一条密钥"
                        }
                        .font(.caption2)
                        .buttonStyle(.bordered)
                        .tint(.red)
                    }
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color(hex: 0x111827)))
    }

    @State private var storedKeyHex: String?
    @State private var keyEntries: [NBKeyEntry] = []

    /// b84：载入密钥库列表 + 当前车机匹配的密钥（Keychain 优先，历史单密钥/UserDefaults 自动迁移）
    private func loadStoredKey() {
        keyEntries = NBKeyStore.entries()
        let sn = nb.identity?.serial ?? ""
        storedKeyHex = NBKeyStore.loadHex(matching: sn, name: nb.deviceName)
        if storedKeyHex == nil, let legacy = UserDefaults.standard.string(forKey: "mzmix.nb.key16"), legacy.count == 32 {
            let bytes = hexBytes(legacy)
            if bytes.count == 16 {
                NBKeyStore.save(bytes)
                loadStoredKey()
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
            loadStoredKey() // b84：刷新密钥库列表（login 内部已按 SN 入库）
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
                loadStoredKey() // b84：刷新密钥库列表（pair 内部已按 SN 入库）
                pairingNote = "配对成功，密钥已入库密钥库（Keychain）"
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

    /// b132：续航口径切换（NinebotDash v1.7.1「标准预估 0x25 / 动态精准 0xAF」）
    /// 两个寄存器都常读，本地只决定仪表与要素卡显示哪一个；所选口径无值时回退另一个。
    private var rangeModeCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("续航口径").font(.subheadline.weight(.semibold))
                Spacer()
                Text(rangeModeLabel).font(.caption).foregroundStyle(.gray)
            }
            Picker("续航口径", selection: Binding(
                get: { UserDefaults.standard.string(forKey: "mzmix.nb.rangemode") ?? "precise" },
                set: { UserDefaults.standard.set($0, forKey: "mzmix.nb.rangemode") }
            )) {
                Text("精准（0xAF 动态）").tag("precise")
                Text("常规（0x25 预估）").tag("standard")
            }
            .pickerStyle(.segmented)
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color(hex: 0x111827)))
    }

    private var telemetryCards: some View {
        LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible()), GridItem(.flexible()), GridItem(.flexible())], spacing: 8) {
            teleCard("车速", fmt(nb.tele["speedKmh"], "%.0f") + " km/h", .cyan)
            teleCard("电量", nb.tele["batteryPercent"].map { "\(Int($0))%" } ?? "--", batteryTint)
            teleCard("电压", fmt(effectiveVoltage, "%.1f") + " V")
            teleCard("功率", fmt(nb.tele["powerWatts"], "%.0f") + " W", (nb.tele["powerWatts"] ?? 0) < 0 ? .green : .orange)
            teleCard("续航", fmt(effectiveRange, "%.1f") + " km", .green)
            teleCard("总里程", fmt(nb.tele["odometer"], "%.1f") + " km")
            teleCard("限速", speedLockText, speedLockTint)
            teleCard("胎压", tireText, .teal)
            // b132：NinebotDash v1.6.7~v1.7.1 移植——车机原厂只读点位
            teleCard("档位", nb.gearLabel ?? "--", .cyan)
            teleCard("单程极速", fmt(nb.tele["tripMaxSpeed"], "%.1f") + " km/h", .orange)
            teleCard("单程均速", fmt(nb.tele["tripAvgSpeed"], "%.1f") + " km/h")
            teleCard("单程时长", fmtDuration(nb.tele["tripDurationSec"]))
            teleCard("车身温度", fmt(nb.tele["bodyTemp"], "%.0f") + " ℃")
            teleCard("控制器电压", fmt(nb.tele["ctrlVoltage"], "%.1f") + " V")
            teleCard("氮气", nb.tele["nos"].map { "\(Int($0))%" } ?? "--", .teal)
            teleCard("KERS", nb.tele["kers"].map { String(Int($0)) } ?? "--")
            teleCard("车温上限", fmt(nb.tele["chargeCutoffV"], "%.1f") + " V")
            teleCard("剩余容量", fmt(nb.tele["remainingAh"], "%.2f") + " Ah")
            teleCard("状态字", nb.tele["statusWord"].map { String(Int($0)) } ?? "--")
            teleCard("错误码", nb.tele["errorCode"].map { String(Int($0)) } ?? "--", .red)
            teleCard("告警码", nb.tele["warnCode"].map { String(Int($0)) } ?? "--", .orange)
        }
    }

    /// b132：秒 → 时:分:秒
    private func fmtDuration(_ sec: Double?) -> String {
        guard let s = sec, s.isFinite, s >= 0 else { return "--" }
        let total = Int(s.rounded())
        return String(format: "%d:%02d:%02d", total / 3600, (total % 3600) / 60, total % 60)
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
    /// b132：续航口径——「精准」= 0xAF（动态精准），「常规」= 0x25（标准预估）；两者都常读
    private var effectiveRange: Double? {
        let mode = UserDefaults.standard.string(forKey: "mzmix.nb.rangemode") ?? "precise"
        let precise = nb.tele["rangeKm"], coarse = nb.tele["rangeCoarseKm"]
        return mode == "standard" ? (coarse ?? precise) : (precise ?? coarse)
    }
    /// b132：当前续航口径的可读名
    private var rangeModeLabel: String {
        (UserDefaults.standard.string(forKey: "mzmix.nb.rangemode") ?? "precise") == "standard" ? "常规 0x25" : "精准 0xAF"
    }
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

    // MARK: - v1.4.6 新增板块（对齐网页端 NB 页签）

    /// 限速开关下方：读取当前限速状态
    private var speedStateCard: some View {
        HStack(spacing: 8) {
            Text("当前限速：\(speedStateText)")
                .font(.caption.monospaced())
            Spacer()
            Button("读取当前状态") { Task { await readSpeed() } }
                .font(.caption)
                .buttonStyle(.bordered).tint(.cyan)
                .disabled(otaBusy)
        }
    }

    /// BFG 容量档位配置
    private var bfgCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("BFG 容量档位配置").font(.subheadline.weight(.semibold))
            HStack(spacing: 12) {
                VStack(alignment: .leading) {
                    Text("电压档").font(.caption2).foregroundStyle(.gray)
                    Picker("电压档", selection: $bfgVoltage) {
                        Text("72V").tag(0); Text("60V").tag(1); Text("48V").tag(2)
                    }
                    .pickerStyle(.segmented)
                }
                VStack(alignment: .leading) {
                    Text("容量档 index（\(Int(bfgAh))Ah）").font(.caption2).foregroundStyle(.gray)
                    Picker("容量档", selection: $bfgCapIndex) {
                        ForEach(0..<16, id: \.self) { i in
                            Text("\(i) · \(Int(NBBfg.coreAh[i]))Ah").tag(i)
                        }
                    }
                    .pickerStyle(.menu)
                }
            }
            Text("目标 Profile = 0x\(String(format: "%02X", bfgProfile))（\(NBBfg.voltageLabel(profile: bfgProfile)) · \(bfgAh)Ah）")
                .font(.caption.monospaced()).foregroundStyle(.cyan)
            Text(bfgProbeText).font(.caption2).foregroundStyle(.gray).lineLimit(4)
            HStack(spacing: 8) {
                Button("只读探测") { Task { await probeBfg() } }
                    .buttonStyle(.bordered).tint(.cyan)
                    .disabled(bfgBusy || otaBusy)
                Button("写入档位") {
                    bfgConfirmMessage = "写入 Profile 0x\(String(format: "%02X", bfgProfile))（\(NBBfg.voltageLabel(profile: bfgProfile)) · \(bfgAh)Ah）。容量是离散档位，写后需整车下电静置 10 秒重启并充满一次电收敛。写入以回读为准。"
                    bfgConfirm = true
                }
                .buttonStyle(.bordered).tint(.orange)
                .disabled(bfgBusy || otaBusy)
                if bfgBusy { ProgressView().scaleEffect(0.8) }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color(hex: 0x111827)))
    }

    /// 固件型号 + 车型目录
    private var firmwareCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("固件型号 / 车型目录").font(.subheadline.weight(.semibold))
            if let sn = nb.identity?.serial {
                let names = NBModelCatalog.modelNames(for: sn)
                Text("SN \(sn)").font(.caption.monospaced())
                Text(names.isEmpty ? "车型：未收录（SN 前四位无匹配）" : "车型：\(names.joined(separator: " / "))")
                    .font(.caption).foregroundStyle(names.isEmpty ? .gray : .green)
                if let auto = NBModelCatalog.autoProfile(for: sn) {
                    Button("采用推荐方案：\(auto)") { selectedProfile = auto }
                        .font(.caption).buttonStyle(.bordered).tint(.cyan)
                }
            }
            Picker("固件方案", selection: $selectedProfile) {
                ForEach(NBFirmwareCatalog.profiles, id: \.self) { Text($0).tag($0) }
            }
            .pickerStyle(.menu)
            let assets = NBFirmwareCatalog.assets(for: selectedProfile)
            VStack(alignment: .leading, spacing: 2) {
                Text("原厂：\(assets.stock.map { NBFirmwareCatalog.find($0)?.label ?? $0 } ?? "—")").font(.caption2).foregroundStyle(.gray)
                Text("解速：\(assets.speed.map { NBFirmwareCatalog.find($0)?.label ?? $0 } ?? "—")").font(.caption2).foregroundStyle(.gray)
                if assets.hasTft {
                    Text("TFT：\(assets.tft.map { NBFirmwareCatalog.find($0)?.label ?? $0 } ?? "—")").font(.caption2).foregroundStyle(.gray)
                }
                if let lighting = assets.lighting {
                    Text("灯效：\(NBFirmwareCatalog.find(lighting)?.label ?? lighting)").font(.caption2).foregroundStyle(.gray)
                }
                if let panel = assets.powerPanel {
                    Text("面板：\(NBFirmwareCatalog.find(panel)?.label ?? panel)").font(.caption2).foregroundStyle(.orange)
                    Text("⚠ v19.4 面板须与 v14 R4 灯效配套刷写；实车通讯未验证").font(.caption2).foregroundStyle(.orange)
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color(hex: 0x111827)))
    }

    /// 操作列表（固件写入）
    private var otaCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("操作列表 · 固件写入").font(.subheadline.weight(.semibold))
            Text("选择固件（已内置 17 款 · 离线可用 · SHA256 校验 · 双重确认后写入）").font(.caption2).foregroundStyle(.gray)
            Picker("固件", selection: $selectedFwName) {
                Text("— 请选择 —").tag("")
                ForEach(NBFirmwareCatalog.items, id: \.name) { fw in
                    Text("[\(fw.board)] \(fw.label)").tag(fw.name)
                }
            }
            .pickerStyle(.menu)
            if let fw = pendingFw {
                Text("\(fw.name) · \(fw.size / 1024)KB · \(fw.board) · \(NBFirmwareCatalog.isEmbedded(fw.name) ? "✅已内置" : "⚠️在线兜底")")
                    .font(.caption2).foregroundStyle(NBFirmwareCatalog.isEmbedded(fw.name) ? .green : .orange)
            }
            HStack(spacing: 8) {
                Button("写入 DIS 仪表") {
                    if selectedFwName.isEmpty { otaStage = "请先选择固件"; return }
                    otaConfirm1 = true
                }
                .buttonStyle(.borderedProminent).tint(.orange)
                .disabled(otaBusy || selectedFwName.isEmpty)
                Button("写入 TFT 彩屏") {
                    selectedFwName = "TFT_Z019CYX25E8C8297_v341_blueEncrypt.bin"
                    otaConfirm1 = true
                }
                .buttonStyle(.bordered).tint(.purple)
                .disabled(otaBusy)
            }
            if otaBusy {
                VStack(alignment: .leading, spacing: 4) {
                    Text(otaStage).font(.caption2).foregroundStyle(.orange).lineLimit(2)
                    ProgressView(value: Double(otaPercent), total: 100)
                    Text("\(otaPercent)%").font(.caption2.monospaced())
                }
            }
            Text("⚠️ 写固件有变砖风险，务必确认车型/板号匹配，写入中保持蓝牙连接。").font(.caption2).foregroundStyle(.red)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color(hex: 0x111827)))
    }

    /// BMS 基准参数扫描
    private var bmsCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("BMS 基准参数扫描").font(.subheadline.weight(.semibold))
            Text(bmsSummary).font(.caption2).foregroundStyle(.gray).lineLimit(3)
            Button(bmsBusy ? "扫描中…" : "扫描寄存器（约 20-40 秒）") { Task { await probeBms() } }
                .font(.caption).buttonStyle(.bordered).tint(.cyan)
                .disabled(bmsBusy || otaBusy)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color(hex: 0x111827)))
    }

    // MARK: 新板块操作

    private func readSpeed() async {
        do {
            let (lock, rated) = try await nb.readSpeedState()
            speedStateText = lock == 0 ? "不限速（额定 \(String(format: "%.0f", rated)) km/h）"
                                       : "\(lock) km/h（额定 \(String(format: "%.0f", rated)) km/h）"
        } catch {
            speedStateText = "读取失败：\(error.localizedDescription)"
        }
    }

    private func probeBfg() async {
        bfgBusy = true
        bfgProbeText = "探测中…"
        do {
            let f = try await nb.readRegister(board: 0x10, reg: 0x00, length: 1, timeoutMs: 4000)
            let profile = f.count >= 8 ? Int(f[7]) : -1
            if profile >= 0 {
                bfgCapIndex = (profile >> 4) & 0x0F
                bfgVoltage = profile & 0x0F
                bfgProbeText = "当前 Profile=0x\(String(format: "%02X", profile))（\(NBBfg.voltageLabel(profile: profile)) · \(NBBfg.expectedAh(profile: profile))Ah）— 已回填档位"
            } else {
                bfgProbeText = "BFG 板 0x10 无应答（可能不支持或 SN 只读）"
            }
        } catch {
            bfgProbeText = "探测失败：\(error.localizedDescription)"
        }
        bfgBusy = false
    }

    private func writeBfgProfile() async {
        bfgBusy = true
        do {
            _ = try await nb.writeBfgProfile(bfgProfile)
            bfgProbeText = "✅ 写入成功 Profile 0x\(String(format: "%02X", bfgProfile))。请下电静置 10 秒重启并充满一次电收敛。"
        } catch {
            bfgProbeText = "写入失败：\(error.localizedDescription)"
        }
        bfgBusy = false
    }

    private func runOta() async {
        guard let fw = pendingFw else { return }
        otaBusy = true
        otaStage = "读取内置固件 \(fw.label)…"
        otaPercent = 0
        nb.stopContinuous()
        do {
            let bytes = try await NBFirmwareDownloader.shared.download(fw)
            otaStage = "校验通过，开始 \(fw.board) OTA…"
            if fw.board == "TFT" {
                try await nb.runTftOta(bytes, onStage: { s in
                    DispatchQueue.main.async { otaStage = s }
                }, onProgress: { pct, _, _ in
                    DispatchQueue.main.async { otaPercent = pct }
                })
            } else {
                try await nb.runDisOta(bytes, onStage: { s in
                    DispatchQueue.main.async { otaStage = s }
                }, onProgress: { pct, _, _ in
                    DispatchQueue.main.async { otaPercent = pct }
                })
            }
            otaStage = "✅ \(fw.label) 写入完成"
        } catch {
            otaStage = "❌ OTA 失败：\(error.localizedDescription)"
        }
        otaBusy = false
    }

    private func probeBms() async {
        bmsBusy = true
        bmsSummary = "扫描中…（板0x04 基础段 + 板0x01 参数/扩展段）"
        var hits = 0
        var misses = 0
        nb.stopContinuous()
        let segments: [(board: UInt8, regs: Range<UInt8>)] = [
            (0x04, 0x01..<0x15), (0x01, 0x30..<0x46), (0x01, 0x80..<0x90)
        ]
        for seg in segments {
            for reg in seg.regs {
                do {
                    let f = try await nb.readRegister(board: seg.board, reg: reg, length: 2, timeoutMs: 700)
                    let data = Array(f.dropFirst(7))
                    if data.count >= 2 {
                        let raw = Int(data[0]) | (Int(data[1]) << 8)
                        nb.log("[BMS扫描] 板0x\(String(format: "%02X", seg.board)) 寄0x\(String(format: "%02X", reg)) raw=\(raw)")
                    }
                    hits += 1
                } catch {
                    misses += 1
                }
                try? await Task.sleep(nanoseconds: 60_000_000)
            }
        }
        bmsSummary = "扫描完成：\(hits) 项有应答 / \(misses) 项超时。候选解读见运行日志。"
        bmsBusy = false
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
