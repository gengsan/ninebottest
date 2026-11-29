import SwiftUI

struct ContentView: View {
    @StateObject private var controller = DashboardController()
    @State private var deviceName: String = "0WDAB2416J4314"
    @State private var showSettings = false
    @State private var showNavigation = false

    var body: some View {
        NavigationStack {
            VStack(spacing: 12) {
                statusBar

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
                }

                metricsRow

                Spacer(minLength: 0)
            }
            .padding()
            .navigationTitle("MzMixKit")
            .sheet(isPresented: $showSettings) { SettingsView(controller: controller) }
            .sheet(isPresented: $showNavigation) { NavigationSheetView(controller: controller) }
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
