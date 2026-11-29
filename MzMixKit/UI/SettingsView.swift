import SwiftUI

struct SettingsView: View {
    @ObservedObject var controller: DashboardController
    @Environment(\.dismiss) private var dismiss
    @State private var deviceName: String = "0WDAB2416J4314"
    @State private var appEncInput: String = ""
    @State private var serialNumber: String = ""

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
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
    }
}
