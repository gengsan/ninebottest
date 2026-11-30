import SwiftUI

/// v1.1.2 手选蓝牙设备：实时扫描周围 BLE 广播，用户点选后发起 GATT 连接。
/// 沿用 1.4.1 深色面板视觉（与 ContentView 同色板）。
struct DevicePickerSheet: View {
    @ObservedObject var controller: DashboardController
    @Environment(\.dismiss) private var dismiss
    @State private var devices: [DiscoveredDevice] = []
    @State private var connecting: UUID?

    private let bgColor = Color(hex: 0x080c14)
    private let panelColor = Color(hex: 0x111827)
    private let panelBorder = Color(hex: 0x94a3b8).opacity(0.2)
    private let textMain = Color(hex: 0xf1f5f9)
    private let textMuted = Color(hex: 0x94a3b8)
    private let accentColor = Color(hex: 0x0ea5e9)

    var body: some View {
        NavigationStack {
            ZStack {
                bgColor.ignoresSafeArea()
                VStack(spacing: 0) {
                    if let id = connecting, let dev = devices.first(where: { $0.id == id }) {
                        connectingBanner(dev)
                    }
                    if devices.isEmpty {
                        emptyState
                    } else {
                        deviceList
                    }
                    hintBar
                }
            }
            .navigationTitle("选择蓝牙设备")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(bgColor, for: .navigationBar)
            .toolbarColorScheme(.dark, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("取消") { controller.stopDeviceScan(); dismiss() }
                        .foregroundStyle(textMuted)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    if controller.lastDeviceIdentifier != nil {
                        Button {
                            controller.connectLastDevice()
                            dismiss()
                        } label: {
                            Label("重连上次", systemImage: "arrow.clockwise")
                        }
                        .foregroundStyle(accentColor)
                    }
                }
            }
            .preferredColorScheme(.dark)
        }
        .onAppear {
            controller.startDeviceScan { dev in
                upsert(dev)
            }
        }
        .onDisappear {
            controller.stopDeviceScan()
        }
    }

    // MARK: - 子视图

    private var deviceList: some View {
        ScrollView {
            LazyVStack(spacing: 8) {
                ForEach(sortedDevices) { dev in
                    deviceRow(dev)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
        }
    }

    private var sortedDevices: [DiscoveredDevice] {
        devices.sorted { a, b in
            if a.name.isEmpty != b.name.isEmpty { return b.name.isEmpty } // 有名在前
            if a.name != b.name { return a.name < b.name }
            return a.rssi > b.rssi
        }
    }

    private func deviceRow(_ dev: DiscoveredDevice) -> some View {
        Button {
            connecting = dev.id
            controller.connect(device: dev)
            controller.stopDeviceScan()
            // 连接进度在主界面展示；稍作停留让用户看到选中反馈
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { dismiss() }
        } label: {
            HStack(spacing: 12) {
                Image(systemName: "dot.radiowaves.left.and.right")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(signalColor(dev.rssi))
                    .frame(width: 26)
                VStack(alignment: .leading, spacing: 3) {
                    Text(dev.name.isEmpty ? "未命名设备" : dev.name)
                        .font(.system(.body, design: .monospaced))
                        .foregroundStyle(textMain)
                        .lineLimit(1)
                    Text("\(dev.id.uuidString.prefix(8)) · \(dev.rssi) dBm")
                        .font(.caption2)
                        .foregroundStyle(textMuted)
                }
                Spacer()
                if connecting == dev.id {
                    ProgressView()
                        .tint(accentColor)
                }
            }
            .padding(12)
            .background(RoundedRectangle(cornerRadius: 10).fill(panelColor))
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(panelBorder, lineWidth: 1))
        }
        .buttonStyle(.plain)
    }

    private func connectingBanner(_ dev: DiscoveredDevice) -> some View {
        HStack(spacing: 8) {
            ProgressView().tint(accentColor)
            Text("正在连接 \(dev.name.isEmpty ? "(未命名)" : dev.name)…")
                .font(.footnote)
                .foregroundStyle(textMuted)
            Spacer()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
    }

    private var emptyState: some View {
        VStack(spacing: 12) {
            ProgressView()
                .tint(accentColor)
                .scaleEffect(1.3)
            Text("正在扫描周围的蓝牙设备…")
                .font(.subheadline)
                .foregroundStyle(textMuted)
            Text("车机请通电唤醒并靠近手机")
                .font(.caption)
                .foregroundStyle(textMuted.opacity(0.7))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var hintBar: some View {
        Text("选中任意广播中的设备即可尝试连接；车机通常以 0WDAB 开头")
            .font(.caption2)
            .foregroundStyle(textMuted.opacity(0.7))
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(panelColor.opacity(0.6))
    }

    // MARK: - 信号强度

    private func signalColor(_ rssi: Int) -> Color {
        if rssi >= -60 { return Color(hex: 0x10b981) }        // 极强
        if rssi >= -75 { return Color(hex: 0x0ea5e9) }        // 强
        if rssi >= -90 { return Color(hex: 0xf59e0b) }        // 中
        return Color(hex: 0xf87171)                            // 弱
    }

    // MARK: - 数据

    private func upsert(_ dev: DiscoveredDevice) {
        if let idx = devices.firstIndex(where: { $0.id == dev.id }) {
            devices[idx].rssi = dev.rssi
            if devices[idx].name.isEmpty && !dev.name.isEmpty {
                devices[idx].name = dev.name
            }
        } else {
            devices.append(dev)
        }
    }
}
