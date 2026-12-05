import SwiftUI

/// App 外壳：对齐 NinebotDash 1.4.1 面板的视觉规范
/// （深海军蓝底 #080c14 + 顶部径向光 #13203b、面板 #111827、
/// 边框 slate、accent #0ea5e9、文字 #f1f5f9 / 弱化 #94a3b8）。
struct ContentView: View {
    @StateObject private var controller = DashboardController()
    @StateObject private var updateChecker = UpdateChecker()
    @State private var showSettings = false
    @State private var showNavigation = false
    @State private var showUpdateResult = false
    @State private var showDevicePicker = false
    @State private var showNBTelemetry = false

    // 1.4.1 设计语言色板
    private let bgColor = Color(hex: 0x080c14)
    private let glowColor = Color(hex: 0x13203b)
    private let panelColor = Color(hex: 0x111827)
    private let panelBorder = Color(hex: 0x94a3b8).opacity(0.2)
    private let textMain = Color(hex: 0xf1f5f9)
    private let textMuted = Color(hex: 0x94a3b8)
    private let accentColor = Color(hex: 0x0ea5e9)

    var body: some View {
        NavigationStack {
            ZStack {
                // 顶部径向光 + 深底（1.4.1 同款 radial-gradient）
                LinearGradient(colors: [glowColor, bgColor],
                               startPoint: .top, endPoint: .bottom)
                    .ignoresSafeArea()

                VStack(spacing: 12) {
                    statusBar

                    // v1.2.2：配对期用户操作提示优先占用这行，确保「按一次车机电源键」显眼可见；
                    // 非配对期仍显示最后一条诊断，保持原有信息密度。
                    if controller.pairingPrompt != nil {
                        pairingNotice
                    } else if let last = controller.diagnostics.last {
                        Text(last)
                            .font(.caption2)
                            .foregroundStyle(controller.connectionState == .failed
                                             ? Color(hex: 0xf87171) : textMuted)
                            .lineLimit(2)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 2)
                    }

                    DashboardCanvasView(controller: controller)
                        .aspectRatio(848 / 480, contentMode: .fit)
                        .clipShape(RoundedRectangle(cornerRadius: 12))
                        .overlay(RoundedRectangle(cornerRadius: 12)
                            .stroke(panelBorder, lineWidth: 1))
                        .shadow(color: .black.opacity(0.5), radius: 8, y: 3)

                    actionRow

                    statCards

                    Spacer(minLength: 0)
                }
                .padding()
            }
            .navigationTitle("MzMixKit")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(.hidden, for: .navigationBar)
            .toolbarColorScheme(.dark, for: .navigationBar)
            .preferredColorScheme(.dark)
            .sheet(isPresented: $showSettings) { SettingsView(controller: controller) }
            .sheet(isPresented: $showNavigation) { NavigationSheetView(controller: controller) }
            .sheet(isPresented: $showDevicePicker) { DevicePickerSheet(controller: controller) }
            .sheet(isPresented: $showNBTelemetry) { NBTelemetrySheet() }
        }
        .overlay(UpdatePromptView(checker: updateChecker, showResult: $showUpdateResult))
        .task {
            // 启动后延迟检查，避免阻塞首屏且给 BLE 连接让路
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            await updateChecker.check()
            if updateChecker.availableUpdate != nil { showUpdateResult = true }
        }
    }

    // MARK: - 状态条

    private var statusBar: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(statusColor)
                .frame(width: 9, height: 9)
                .shadow(color: statusColor, radius: 5)   // 1.4.1 状态点辉光
            Text(statusText)
                .font(.subheadline)
                .foregroundStyle(textMain)
            Spacer()
            Text(controller.snapshot.telemetrySource == .ble ? "实车遥测" : "模拟")
                .font(.caption)
                .foregroundStyle(controller.snapshot.telemetrySource == .ble
                                 ? Color(hex: 0x10b981) : textMuted)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(Capsule().fill(panelColor))
                .overlay(Capsule().stroke(panelBorder, lineWidth: 1))
        }
    }

    // MARK: - 自动配对提示（v1.2.2）

    @ViewBuilder
    private var pairingNotice: some View {
        if let prompt = controller.pairingPrompt {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Image(systemName: pairingIcon(prompt.tone))
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(pairingTint(prompt.tone))
                    Text(prompt.title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(pairingTint(prompt.tone))
                    Spacer(minLength: 0)
                }
                Text(prompt.detail)
                    .font(.caption)
                    .foregroundStyle(textMain)
                    .fixedSize(horizontal: false, vertical: true)
                if prompt.tone == .error {
                    HStack(spacing: 10) {
                        Button("重试") { controller.startAutoPairing() }
                            .font(.caption.weight(.semibold))
                            .buttonStyle(.borderedProminent)
                            .tint(pairingTint(prompt.tone))
                        Button("关闭") { controller.pairingPrompt = nil }
                            .font(.caption)
                            .foregroundStyle(textMuted)
                    }
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 12).fill(pairingBackground(prompt.tone)))
            .overlay(RoundedRectangle(cornerRadius: 12)
                .stroke(pairingTint(prompt.tone).opacity(0.55), lineWidth: 1))
            .transition(.opacity)
        }
    }

    private func pairingTint(_ tone: PairingUserPrompt.Tone) -> Color {
        switch tone {
        case .action: return Color(hex: 0xf59e0b)
        case .success: return Color(hex: 0x10b981)
        case .error: return Color(hex: 0xf87171)
        case .info: return accentColor
        }
    }

    private func pairingBackground(_ tone: PairingUserPrompt.Tone) -> Color {
        switch tone {
        case .action: return Color(hex: 0x3a2a10)
        case .success: return Color(hex: 0x10302a)
        case .error: return Color(hex: 0x3b1a1a)
        case .info: return panelColor
        }
    }

    private func pairingIcon(_ tone: PairingUserPrompt.Tone) -> String {
        switch tone {
        case .action: return "hand.tap.fill"
        case .success: return "checkmark.circle.fill"
        case .error: return "exclamationmark.triangle.fill"
        case .info: return "hourglass"
        }
    }

    // MARK: - 操作按钮行

    private var actionRow: some View {
        HStack(spacing: 10) {
            Button {
                if controller.connectionState == .ready {
                    controller.disconnect()
                } else {
                    // v1.1.2：改为手选蓝牙设备连接
                    showDevicePicker = true
                }
            } label: {
                Label(controller.connectionState == .ready ? "断开" : "连接仪表",
                      systemImage: controller.connectionState == .ready
                      ? "antenna.radiowaves.left.and.right.slash"
                      : "antenna.radiowaves.left.and.right")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(AccentButtonStyle(accent: accentColor))

            panelButton("导航", icon: "location.north.fill") { showNavigation = true }
            panelButton("NB 车机", icon: "gauge.with.needle") { showNBTelemetry = true }
            panelButton("设置", icon: "gearshape.fill") { showSettings = true }

            Button {
                Task {
                    await updateChecker.check()
                    showUpdateResult = true
                }
            } label: {
                if updateChecker.isChecking {
                    ProgressView()
                        .frame(maxWidth: .infinity)
                } else {
                    Label("更新", systemImage: "arrow.triangle.2.circlepath")
                        .frame(maxWidth: .infinity)
                }
            }
            .buttonStyle(PanelButtonStyle())
            .disabled(updateChecker.isChecking)
        }
    }

    private func panelButton(_ title: String, icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: icon)
                .frame(maxWidth: .infinity)
        }
        .buttonStyle(PanelButtonStyle())
    }

    // MARK: - 数据卡片（1.4.1 面板 .stat 同款）

    private var statCards: some View {
        HStack(spacing: 8) {
            statCard("车速", value: String(format: "%.0f km/h", controller.snapshot.speedKmh),
                     color: accentColor)
            statCard("电量",
                     value: controller.snapshot.vehicleBatteryPercent.map {
                         "\($0)%\(controller.snapshot.batteryIsEstimated ? "≈" : "")"
                     } ?? "--",
                     color: batteryColor)
            statCard("电压",
                     value: controller.snapshot.vehicleBatteryVoltage.map {
                         String(format: "%.1f V", $0)
                     } ?? "--",
                     color: textMain)
            statCard("功率", value: String(format: "%.0f W", controller.snapshot.powerReading.watts),
                     color: controller.snapshot.powerReading.watts < 0
                     ? Color(hex: 0x10b981) : Color(hex: 0xf59e0b))
        }
    }

    private var batteryColor: Color {
        switch controller.snapshot.vehicleBatteryPercent {
        case .some(let p) where p <= 20: return Color(hex: 0xf87171)
        case .some(let p) where p <= 50: return Color(hex: 0xf59e0b)
        case .some: return Color(hex: 0x10b981)
        case .none: return textMuted
        }
    }

    private func statCard(_ label: String, value: String, color: Color) -> some View {
        VStack(spacing: 3) {
            Text(label)
                .font(.caption2)
                .foregroundStyle(textMuted)
            Text(value)
                .font(.system(.subheadline, design: .monospaced))
                .fontWeight(.semibold)
                .foregroundStyle(color)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: 10).fill(panelColor))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(panelBorder, lineWidth: 1))
    }

    // MARK: - 状态映射

    private var statusColor: Color {
        switch controller.connectionState {
        case .ready: return controller.snapshot.bleConnected ? Color(hex: 0x10b981) : Color(hex: 0xf59e0b)
        case .handshaking, .connecting, .discovering, .scanning: return Color(hex: 0xf59e0b)
        case .failed: return Color(hex: 0xf87171)
        default: return textMuted
        }
    }

    private var statusText: String {
        switch controller.connectionState {
        case .ready:
            return controller.snapshot.bleConnected ? "实时" : "已连接·等数据"
        case .handshaking: return "握手 \(controller.diagnostics.count)"
        case .scanning: return "扫描中"
        case .connecting: return "连接中"
        case .discovering: return "发现服务"
        case .failed: return "连接失败"
        case .disconnected, .idle: return "未连接"
        }
    }
}

// MARK: - 按钮样式

/// 主操作：accent 实底（1.4.1 面板主按钮）
struct AccentButtonStyle: ButtonStyle {
    let accent: Color

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(Color(hex: 0x031525))
            .padding(.vertical, 10)
            .background(
                RoundedRectangle(cornerRadius: 10)
                    .fill(accent)
                    .opacity(configuration.isPressed ? 0.75 : 1)
            )
    }
}

/// 次操作：面板底 + 边框（1.4.1 面板次按钮）
struct PanelButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.subheadline.weight(.medium))
            .foregroundStyle(Color(hex: 0xf1f5f9))
            .padding(.vertical, 10)
            .background(
                RoundedRectangle(cornerRadius: 10)
                    .fill(Color(hex: 0x111827))
                    .opacity(configuration.isPressed ? 0.75 : 1)
            )
            .overlay(RoundedRectangle(cornerRadius: 10)
                .stroke(Color(hex: 0x94a3b8).opacity(0.2), lineWidth: 1))
    }
}

extension Color {
    init(hex: UInt32) {
        self.init(red: Double((hex >> 16) & 0xFF) / 255,
                  green: Double((hex >> 8) & 0xFF) / 255,
                  blue: Double(hex & 0xFF) / 255)
    }
}
