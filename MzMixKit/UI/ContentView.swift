import SwiftUI

/// b65：App 外壳全量对齐网页版「NB 蓝牙控制台」——
/// 主屏 = NinebotDash v1.6.6 主题仪表（横/竖屏自适应）+ 主题快捷切换条 + 8 要素卡 + 模拟骑行，
/// 连接/配对/密钥导入/限速/胎压收进「NB 车机」控制台（与 web 控制台同职责）。
/// 旧 legacy（V3 老协议/投屏/导航/TFT/格式探针）已整体移除。
struct ContentView: View {
    @StateObject private var vm = NBDashVM.shared
    @StateObject private var updateChecker = UpdateChecker()
    @Environment(\.scenePhase) private var scenePhase
    @State private var showNBConsole = false
    @State private var showUpdateResult = false

    // 网页版设计语言
    private let bgColor = Color(hex: 0x0b0f17)
    private let panelColor = Color(hex: 0x111827)
    private let panelBorder = Color(hex: 0x94a3b8).opacity(0.2)
    private let textMain = Color(hex: 0xf1f5f9)
    private let textMuted = Color(hex: 0x94a3b8)
    private let accentColor = Color(hex: 0x0ea5e9)

    var body: some View {
        NavigationStack {
            ZStack {
                LinearGradient(colors: [Color(hex: 0x13203b), bgColor],
                               startPoint: .top, endPoint: .bottom)
                    .ignoresSafeArea()

                ScrollView {
                    VStack(spacing: 12) {
                        statusBar

                        NBDashSection()

                        actionRow

                        hint
                    }
                    .padding()
                }
            }
            .navigationTitle("NB 蓝牙控制台")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(.hidden, for: .navigationBar)
            .toolbarColorScheme(.dark, for: .navigationBar)
            .preferredColorScheme(.dark)
            .sheet(isPresented: $showNBConsole) { NBTelemetrySheet() }
        }
        .overlay(UpdatePromptView(checker: updateChecker, showResult: $showUpdateResult))
        // b76 省电：App 进后台（息屏/切后台）暂停 BLE 轮询 + 仪表重绘，回前台自动恢复。
        // 这是双端耗电的最大结构性来源——原实现息屏后仍 20Hz 唤醒 + 4fps 全量 CoreGraphics 绘制。
        .onChange(of: scenePhase) { phase in
            switch phase {
            case .background:
                vm.nb.pauseForBackground()
                vm.setRenderActive(false)
            case .active:
                vm.nb.resumeFromBackground()
                vm.setRenderActive(true)
            default:
                break
            }
        }
        .task {
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            await updateChecker.check()
            if updateChecker.availableUpdate != nil { showUpdateResult = true }
            // b74：冷启动自动恢复——有已存密钥时直连车机、登录并开启连续刷新，
            // 对齐网页端 onAuth 自恢复，打开 App 仪表即有数据。
            await vm.nb.autoReconnectIfPossible()
        }
    }

    // MARK: 状态条（连接状态 + 数据源）

    private var statusBar: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(statusColor)
                .frame(width: 9, height: 9)
                .shadow(color: statusColor, radius: 5)
            Text(statusText)
                .font(.subheadline)
                .foregroundStyle(textMain)
            if let sn = vm.nb.identity?.serial {
                Text(sn).font(.caption2.monospaced()).foregroundStyle(textMuted)
            }
            Spacer()
            Text("v\(UpdateChecker.currentVersion())·b\(UpdateChecker.currentBuild())")
                .font(.caption2.monospaced())
                .foregroundStyle(textMuted)
            // b69：数据源胶囊在未连接时隐藏，避免与左侧 statusText 的「未连接」重复。
            // b74：BLE 实车胶囊兼作连续刷新开关——点击切换 start/stop，直观显示「刷新中/已停」，
            // 让用户无需进入控制台即可控制仪表数据刷新（对齐网页端 nbBtnCont）。
            if vm.demo {
                Text("模拟骑行")
                    .font(.caption)
                    .foregroundStyle(Color(hex: 0x10b981))
                    .padding(.horizontal, 8).padding(.vertical, 3)
                    .background(Capsule().fill(panelColor))
                    .overlay(Capsule().stroke(panelBorder, lineWidth: 1))
            } else if vm.nb.authenticated {
                Button {
                    if vm.nb.contOn { vm.nb.stopContinuous() } else { vm.nb.startContinuous() }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: vm.nb.contOn ? "waveform.path.ecg" : "pause.circle")
                        Text(vm.nb.contOn ? "刷新中" : "已停")
                    }
                    .font(.caption)
                    .foregroundStyle(vm.nb.contOn ? Color(hex: 0x10b981) : Color(hex: 0xf59e0b))
                    .padding(.horizontal, 8).padding(.vertical, 3)
                    .background(Capsule().fill(panelColor))
                    .overlay(Capsule().stroke(panelBorder, lineWidth: 1))
                }
                .buttonStyle(.plain)
            }
        }
    }

    // MARK: 操作行（对齐 web 控制台：连接车辆右侧 + 模拟骑行 + 更新）

    private var actionRow: some View {
        HStack(spacing: 10) {
            Button {
                vm.toggleDemo()
            } label: {
                Label(vm.demo ? "停止模拟" : "模拟骑行",
                      systemImage: vm.demo ? "stop.circle.fill" : "play.circle.fill")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(PanelButtonStyle())

            Button {
                showNBConsole = true
            } label: {
                Label("连接车辆", systemImage: "antenna.radiowaves.left.and.right")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(AccentButtonStyle(accent: accentColor))

            Button {
                Task {
                    await updateChecker.check()
                    showUpdateResult = true
                }
            } label: {
                if updateChecker.isChecking {
                    ProgressView().frame(maxWidth: .infinity)
                } else {
                    Label("更新", systemImage: "arrow.triangle.2.circlepath")
                        .frame(maxWidth: .infinity)
                }
            }
            .buttonStyle(PanelButtonStyle())
            .disabled(updateChecker.isChecking)
        }
    }

    private var hint: some View {
        Text("连接车辆：手选车机 → 配对/密钥登录 → 自动开启连续刷新与胎压读取。主题白天推荐「极简高亮」，夜间推荐「超维引擎」。")
            .font(.caption2)
            .foregroundStyle(textMuted)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: 状态映射

    private var statusColor: Color {
        if vm.demo { return Color(hex: 0xf59e0b) }
        if vm.nb.authenticated { return Color(hex: 0x10b981) }
        if vm.nb.connecting { return Color(hex: 0xf59e0b) }
        return textMuted
    }

    private var statusText: String {
        if vm.demo { return "模拟骑行" }
        if vm.nb.authenticated {
            // b74：读真实 contOn，关闭控制台面板不再停刷新，文案必须反映实际状态
            return vm.nb.contOn ? "已认证 · 连续刷新中" : "已认证 · 刷新已停"
        }
        return vm.nb.statusText
    }
}

// MARK: - 按钮样式（沿用 1.4.1 视觉规范）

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
