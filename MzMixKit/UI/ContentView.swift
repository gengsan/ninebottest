import SwiftUI

struct ContentView: View {
    @StateObject private var controller = DashboardController()
    @StateObject private var updateChecker = UpdateChecker()
    @State private var deviceName: String = "0WDAB2416J4314"
    @State private var showSettings = false
    @State private var showNavigation = false
    @State private var showUpdateResult = false

    var body: some View {
        NavigationStack {
            VStack(spacing: 12) {
                statusBar

                if let last = controller.diagnostics.last {
                    Text(last)
                        .font(.caption2)
                        .foregroundStyle(controller.connectionState == .failed ? Color.red : Color.secondary)
                        .lineLimit(2)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 2)
                }

                DashboardCanvasView(controller: controller)
                    .aspectRatio(848 / 480, contentMode: .fit)
                    .clipShape(RoundedRectangle(cornerRadius: 12))
                    .overlay(RoundedRectangle(cornerRadius: 12)
                        .stroke(Color.gray.opacity(0.3), lineWidth: 1))

                HStack(spacing: 10) {
                    Button(controller.connectionState == .ready ? "断开" : "连接仪表") {
                        if controller.connectionState == .ready {
                            controller.disconnect()
                        } else {
                            controller.connect(deviceName: deviceName)
                        }
                    }
                    .buttonStyle(.borderedProminent)

                    Button("导航") { showNavigation = true }
                        .buttonStyle(.bordered)

                    Button("设置") { showSettings = true }
                        .buttonStyle(.bordered)

                    Button {
                        Task {
                            await updateChecker.check()
                            showUpdateResult = true
                        }
                    } label: {
                        if updateChecker.isChecking {
                            ProgressView()
                        } else {
                            Label("更新", systemImage: "arrow.triangle.2.circlepath")
                        }
                    }
                    .buttonStyle(.bordered)
                    .disabled(updateChecker.isChecking)
                }

                metricsRow

                Spacer(minLength: 0)
            }
            .padding()
            .navigationTitle("MzMixKit")
            .sheet(isPresented: $showSettings) { SettingsView(controller: controller) }
            .sheet(isPresented: $showNavigation) { NavigationSheetView(controller: controller) }
        }
        .overlay(UpdatePromptView(checker: updateChecker, showResult: $showUpdateResult))
        .task {
            // 启动后延迟检查，避免阻塞首屏且给 BLE 连接让路
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            await updateChecker.check()
            if updateChecker.availableUpdate != nil { showUpdateResult = true }
        }
    }

    private var statusBar: some View {
        HStack {
            Circle()
                .fill(statusColor)
                .frame(width: 9, height: 9)
            Text(statusText)
                .font(.subheadline)
            Spacer()
            Text(controller.snapshot.telemetrySource == .ble ? "实车遥测" : "模拟")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private var statusColor: Color {
        switch controller.connectionState {
        case .ready: return controller.snapshot.bleConnected ? .green : .orange
        case .handshaking, .connecting, .discovering, .scanning: return .orange
        case .failed: return .red
        default: return .gray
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

    private var metricsRow: some View {
        HStack(spacing: 16) {
            metric("车速", value: String(format: "%.0f km/h", controller.snapshot.speedKmh))
            metric("电量", value: controller.snapshot.vehicleBatteryPercent.map { "\($0)%" } ?? "--")
            metric("电压", value: controller.snapshot.vehicleBatteryVoltage.map {
                String(format: "%.1f V", $0)
            } ?? "--")
            metric("功率", value: String(format: "%.0f W", controller.snapshot.powerReading.watts))
        }
        .font(.caption)
    }

    private func metric(_ label: String, value: String) -> some View {
        VStack(spacing: 2) {
            Text(label).foregroundStyle(.secondary)
            Text(value).fontWeight(.medium)
        }
        .frame(maxWidth: .infinity)
    }
}
