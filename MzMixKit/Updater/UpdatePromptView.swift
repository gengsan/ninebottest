import SwiftUI

/// 更新提示层。挂一个隐藏视图上，把检查结果以 alert 呈现：
/// - 有新版本 → 「立即更新」移交 SideStore / AltStore 安装，或「稍后」
/// - 无更新 → 轻提示
/// - 检查失败 → 显示错误
/// 无法唤起侧载工具时，降级为在 Safari 打开下载链接。
struct UpdatePromptView: View {
    @ObservedObject var checker: UpdateChecker
    @Binding var showResult: Bool
    @State private var showHandoffFailed = false

    var body: some View {
        VStack(spacing: 0).frame(width: 0, height: 0)
            .alert("检查更新", isPresented: $showResult) {
                if let u = checker.availableUpdate {
                    Button("立即更新") {
                        Task { await performUpdate(u) }
                    }
                    Button("稍后", role: .cancel) {}
                } else if checker.lastError != nil {
                    Button("知道了", role: .cancel) {}
                } else {
                    Button("好的", role: .cancel) {}
                }
            } message: {
                if let u = checker.availableUpdate {
                    Text(message(for: u))
                } else if let e = checker.lastError {
                    Text("检查失败：\(e)")
                } else {
                    Text("已是最新版本（\(UpdateChecker.currentVersion())）。")
                }
            }
            .alert("无法唤起 SideStore", isPresented: $showHandoffFailed) {
                Button("在浏览器打开") {
                    if let url = checker.availableUpdate?.downloadURL {
                        Task { await UpdateInstaller.openInSafari(downloadURL: url) }
                    }
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("未检测到 SideStore/AltStore。可先在浏览器下载 IPA，再用签名工具安装。")
            }
    }

    private func message(for u: AvailableUpdate) -> String {
        var parts = ["发现新版本 \(u.version)（当前 \(UpdateChecker.currentVersion())）"]
        if let build = u.build { parts.append("build \(build)") }
        if !u.sizeText.isEmpty { parts.append(u.sizeText) }
        if let notes = u.notes, !notes.isEmpty { parts.append(notes) }
        parts.append(UpdateInstaller.canHandoff
                     ? "点「立即更新」将交给 SideStore 下载并签名安装。"
                     : "未安装 SideStore，将只能在浏览器下载后手动安装。")
        return parts.joined(separator: "\n")
    }

    private func performUpdate(_ u: AvailableUpdate) async {
        let ok = await UpdateInstaller.handoffToSideStore(downloadURL: u.downloadURL)
        if !ok { showHandoffFailed = true }
    }
}
