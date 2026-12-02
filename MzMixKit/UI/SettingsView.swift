import SwiftUI

struct SettingsView: View {
    @ObservedObject var controller: DashboardController
    @Environment(\.dismiss) private var dismiss
    @State private var deviceName: String = "0WDAB2416J4314"
    @State private var appEncInput: String = ""
    @State private var serialNumber: String = ""
    @State private var logServerURL: String = DiagnosticUploader.defaultUploadURL
    @State private var writeBoard: String = ""
    @State private var writeReg: String = ""
    @State private var writeValue: String = ""
    @State private var writeArmed: Bool = false
    @State private var showWriteConfirm: Bool = false
    @State private var showPairingConfirm: Bool = false
    @State private var tftTargetIP: String = TFTProjectionConfig().targetIP
    @State private var tftVideoPort: String = String(TFTProjectionConfig().videoPort)
    @State private var tftFPS: Int = TFTProjectionConfig().fps
    @State private var tftBitrate: Double = Double(TFTProjectionConfig().bitrateKbps)

    /// 当前输入生成的凭证草稿（计算属性，避免 ViewBuilder 内 let 导致泛型推断失败）。
    private var credentialDraft: NinebotBLECredentials {
        NinebotBLECredentials(deviceName: deviceName,
                              appEncInput: appEncInput,
                              serialNumber: serialNumber)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("蓝牙凭证") {
                    TextField("车机 GATT 名", text: $deviceName)
                    SecureField("appEnc 原文", text: $appEncInput)
                    TextField("车辆 SN", text: $serialNumber)
                    Button("保存到 Keychain") {
                        controller.saveCredentials(credentialDraft)
                    }
                    .disabled(!credentialDraft.isValid)
                    Text(credentialDraft.isValid
                         ? "凭证有效，可保存。只存 Keychain，不写日志、不进导出包。"
                         : "⚠️ SN 和 appEnc 至少要填一项（建议都填）。空凭证已禁止保存——实车证明空凭证会让握手全部零应答。")
                        .font(.caption)
                        .foregroundStyle(credentialDraft.isValid ? Color.secondary : Color.orange)
                    Button("自动配对获取凭证（无需导出，推荐）") {
                        showPairingConfirm = true
                    }
                    Text("软件自己生成 16B appKey，走车机三段式注册让车机记住。触发后界面会在真正需要时提示「请按一次车机电源键」——按提示点亮/确认车机即可（一车可绑多机、无需解绑官方 App）。成功后凭证写入 Keychain，以后连接全自动。")
                        .font(.caption).foregroundStyle(.secondary)
                    Button("自动分析凭证（连接后一键）") {
                        controller.runAutoCredentialDiscovery()
                        dismiss()
                    }
                    Text("连接车机后点此：用 GATT 名提取 SN、车机自发加密帧验证密钥，命中即自动存 Keychain，下次连接直接复用。也可不点——无凭证时连接会自动尝试。")
                        .font(.caption).foregroundStyle(.secondary)
                    Button("凭证探测：发已知格式帧向车机取密钥材料") {
                        controller.runCredentialProbe()
                        dismiss()
                    }
                    Text("需先连接车机。会依次发 4 种明文探测帧，应答全部记录到日志；探测完成后回主界面看诊断行或上传日志分析。")
                        .font(.caption).foregroundStyle(.secondary)
                }

                Section("远程调试日志") {
                    Toggle("实时上传日志", isOn: Binding(
                        get: { controller.uploader.enabled },
                        set: { controller.uploader.enabled = $0 }
                    ))
                    TextField("上传地址", text: $logServerURL, onCommit: {
                        controller.uploader.uploadURL = logServerURL
                    })
                    HStack {
                        Text("设备ID：\(controller.uploader.deviceIDForDisplay)")
                            .font(.caption).foregroundStyle(.secondary)
                        Spacer()
                        Button("复制本机日志") {
                            UIPasteboard.general.string = controller.diagnostics.joined(separator: "\n")
                        }
                        .font(.caption)
                    }
                    if controller.uploader.lastUploadError != nil {
                        Text("上传失败：\(controller.uploader.lastUploadError ?? "")")
                            .font(.caption).foregroundStyle(.red)
                    } else if controller.uploader.uploadedCount > 0 {
                        Text("已上传 \(controller.uploader.uploadedCount) 条")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Button("打开电脑端查看页") {
                        if let url = URL(string: DiagnosticUploader.viewURL) {
                            UIApplication.shared.open(url)
                        }
                    }
                    Text("日志 3 秒一批实时上传，凭证永不进日志。电脑浏览器打开查看页即可看到本机 BLE 连接全过程，用于远程定位问题。")
                        .font(.caption).foregroundStyle(.secondary)
                }

                // v1.2.10/b55：被动抓包模式（协议校准专用）
                Section("抓包模式（协议校准专用）") {
                    Toggle("被动抓包（配合九号官方 App）", isOn: Binding(
                        get: { controller.sniffMode },
                        set: { controller.sniffMode = $0 }))
                    Text("开启后本软件连接车机只监听不发送任何帧。操作顺序：① 本软件连接车机 → ② 立即打开九号官方 App 连接车辆并进入车辆页操作 → ③ 本软件自动记录车机返回的每一帧并上传。抓到的数据用于校准 2024 款遥测协议。切换开关后需断开重连才生效。")
                        .font(.caption).foregroundStyle(.secondary)
                }

                Section("TFT 投屏到车机（实验性）") {
                    HStack {
                        Text("状态").foregroundStyle(.secondary)
                        Spacer()
                        Text(controller.projector.state.displayName)
                            .foregroundStyle(controller.projector.state == .streaming ? .green :
                                             controller.projector.state == .failed ? .red : .secondary)
                    }
                    TextField("车机 IP", text: $tftTargetIP)
                        .keyboardType(.numbersAndPunctuation)
                    TextField("视频端口（默认 5012）", text: $tftVideoPort)
                        .keyboardType(.numberPad)
                    HStack {
                        Text("帧率 \(tftFPS) FPS")
                        Slider(value: Binding(get: { Double(tftFPS) },
                                              set: { tftFPS = Int($0) }), in: 5...30, step: 1)
                    }
                    HStack {
                        Text("码率 \(Int(tftBitrate)) kbps")
                        Slider(value: $tftBitrate, in: 200...4000, step: 100)
                    }
                    if controller.projector.state == .streaming {
                        Button("停止投屏", role: .destructive) { controller.stopProjection() }
                    } else {
                        Button("开始投屏") {
                            let port = UInt16(tftVideoPort) ?? 5012
                            controller.projector.configure(
                                targetIP: tftTargetIP, videoPort: port,
                                fps: tftFPS, bitrate: Int(tftBitrate))
                            controller.startProjection()
                        }
                        .buttonStyle(.borderedProminent)
                    }
                    if !controller.projector.stats.isEmpty {
                        Text(controller.projector.stats)
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Text("iPhone 需先手动连上车机 WiFi（iOS 不允许 App 静默连指定 WiFi）。投屏参数/协议仍在实车校准中，全部过程会打进远程日志供分析。")
                        .font(.caption).foregroundStyle(.secondary)
                }

                Section("高德导航") {
                    SecureField("Web 服务 key", text: Binding(
                        get: { controller.amapKey },
                        set: { controller.saveAmapKey($0) }
                    ))
                    Text("申请时务必选「Web服务」，IP 白名单留空。")
                        .font(.caption).foregroundStyle(.secondary)
                }

                Section("v1.4.1 简易导航") {
                    Toggle("简易导航模式", isOn: Binding(
                        get: { controller.navSimpleModeEnabled },
                        set: { controller.setNavSimpleMode($0) }
                    ))
                    Text("纯黑大箭头 + 巨幅距离 + 剩余公里数；小屏/强光首选，且跳过底图拉取省流量。")
                        .font(.caption).foregroundStyle(.secondary)
                }

                Section("仪表主题") {
                    Picker("仪表主题", selection: $controller.theme) {
                        ForEach(DashboardTheme.allCases, id: \.self) { theme in
                            Text(theme.displayName).tag(theme)
                        }
                    }
                    Picker("信息密度", selection: $controller.dashboardDensity) {
                        ForEach(DashboardDensity.allCases, id: \.self) { d in
                            Text(d.displayName).tag(d)
                        }
                    }
                    .pickerStyle(.segmented)
                    Text("丰富：顶栏时钟/BLE/GPS/READY、TRIP/均速/峰值、电量分段、功率环、指南针与倾角；标准：顶栏+TRIP；极简：仅主速度。")
                        .font(.caption).foregroundStyle(.secondary)
                }

                Section("电量估算") {
                    Picker("化学体系", selection: $controller.batteryConfig.chemistry) {
                        ForEach(BatteryChemistry.allCases, id: \.self) { chemistry in
                            Text(chemistry.rawValue).tag(chemistry)
                        }
                    }
                    Stepper("标称电压 \(controller.batteryConfig.nominalVoltage)V",
                            value: $controller.batteryConfig.nominalVoltage, in: 36...84, step: 12)
                }

                Section("电量校准") {
                    let cal = controller.batteryCalibration
                    if let reported = cal.reportedPercent {
                        HStack {
                            Text("车机上报")
                            Spacer()
                            Text("\(reported)%").monospacedDigit()
                        }
                        if let ocv = cal.ocvPercent {
                            HStack {
                                Text("电压估算（OCV）")
                                Spacer()
                                Text("\(ocv)%").monospacedDigit()
                            }
                        }
                        if let drift = cal.driftPercent {
                            HStack {
                                Text("当前偏差")
                                Spacer()
                                Text("\(drift >= 0 ? "+" : "")\(drift)%")
                                    .monospacedDigit()
                                    .foregroundStyle(abs(drift) >= 8 ? Color.red : Color.secondary)
                            }
                        }
                        HStack {
                            Text("已应用偏移")
                            Spacer()
                            Text(cal.learnedOffsetPercent == 0
                                 ? "无"
                                 : "\(cal.learnedOffsetPercent >= 0 ? "+" : "")\(cal.learnedOffsetPercent)%（\(cal.sampleCount) 样本）")
                                .monospacedDigit()
                        }
                        if let calibrated = cal.calibratedPercent {
                            HStack {
                                Text("校准后显示")
                                Spacer()
                                Text("\(calibrated)%").monospacedDigit().bold()
                            }
                        }
                        Button("一键校准（以当前电压估算为准）") {
                            controller.manualCalibrateNow()
                        }
                        Button("清除校准数据", role: .destructive) {
                            controller.resetCalibration()
                        }
                    } else {
                        Text("连接车机并等到电量/电压数据后可校准。")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Text("原理：静止时电池开路电压接近真值，用 OCV 查表估算修正车机 BMS 的电量漂移；静止停放时自动采样，≥3 个一致样本自动学习偏移。手动校准建议停车静置 1 分钟后进行。")
                        .font(.caption).foregroundStyle(.secondary)
                }

                Section("车机参数写测（谨慎）") {
                    Button("① 探测寄存器（只读扫描）") {
                        controller.startRegisterProbe()
                    }
                    Text("先探测定位「车机配置容量 Ah」所在寄存器：结果在诊断区并同步上传远程日志，把日志发回来一起确认目标寄存器后再写入。")
                        .font(.caption).foregroundStyle(.secondary)

                    TextField("板号 hex（如 05）", text: $writeBoard)
                    TextField("寄存器 hex（如 31）", text: $writeReg)
                    TextField("新值 u16（0.1Ah 编码：23Ah→230）", text: $writeValue)
                    Toggle("我已了解风险：写错寄存器可能影响车控，需售后恢复", isOn: $writeArmed)
                    Button("② 写入并回读验证") {
                        showWriteConfirm = true
                    }
                    .disabled(!writeArmed)
                    .confirmationDialog(
                        "确认写入 板\(writeBoard)/寄\(writeReg) = \(writeValue)？",
                        isPresented: $showWriteConfirm,
                        titleVisibility: .visible) {
                        Button("确认写入", role: .destructive) {
                            let b = UInt8(writeBoard, radix: 16) ?? 0
                            let r = UInt8(writeReg, radix: 16) ?? 0
                            let v = UInt16(writeValue) ?? 0
                            controller.writeRegisterAndVerify(board: b, register: r, valueLE: v)
                        }
                        Button("取消", role: .cancel) {}
                    }
                    Text("写入流程强制「读原值 → 写 → 回读比对」，车辆须静止上电。容量常见编码：Ah×10（23Ah→230）或 Ah×100（23Ah→2300）。")
                        .font(.caption).foregroundStyle(.secondary)
                }

                Section("诊断") {
                    ForEach(controller.diagnostics.suffix(20), id: \.self) { line in
                        Text(line).font(.caption2)
                    }
                }
            }
            .navigationTitle("设置")
            .onAppear {
                if let creds = KeychainCredentialStore.load() {
                    deviceName = creds.deviceName
                    appEncInput = creds.appEncInput
                    serialNumber = creds.serialNumber
                }
                logServerURL = controller.uploader.uploadURL
                let cfg = controller.projector.config
                tftTargetIP = cfg.targetIP
                tftVideoPort = String(cfg.videoPort)
                tftFPS = cfg.fps
                tftBitrate = Double(cfg.bitrateKbps)
            }
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
            .alert("开始自动配对？", isPresented: $showPairingConfirm) {
                Button("开始配对") {
                    controller.startAutoPairing()
                    dismiss()
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("配对过程中主界面会明确提示「请按一次车机电源键」。看到提示后再按车机电源键点亮/确认即可；一车可绑多机，不用解绑官方 App。")
            }
        }
    }
}
