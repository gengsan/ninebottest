import SwiftUI

struct SettingsView: View {
    @ObservedObject var controller: DashboardController
    @Environment(\.dismiss) private var dismiss
    @State private var deviceName: String = "0WDAB2416J4314"
    @State private var appEncInput: String = ""
    @State private var serialNumber: String = ""
    @State private var logServerURL: String = DiagnosticUploader.defaultUploadURL

    var body: some View {
        NavigationStack {
            Form {
                Section("蓝牙凭证") {
                    TextField("车机 GATT 名", text: $deviceName)
                    SecureField("appEnc 原文", text: $appEncInput)
                    TextField("车辆 SN", text: $serialNumber)
                    Button("保存到 Keychain") {
                        controller.saveCredentials(NinebotBLECredentials(
                            deviceName: deviceName,
                            appEncInput: appEncInput,
                            serialNumber: serialNumber))
                    }
                    Text("凭证只存 Keychain，不写日志、不进导出包。")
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

                Section("主题") {
                    Picker("仪表主题", selection: $controller.theme) {
                        ForEach(DashboardTheme.allCases, id: \.self) { theme in
                            Text(theme.displayName).tag(theme)
                        }
                    }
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
            }
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
    }
}
