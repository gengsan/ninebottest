import SwiftUI

/// 更新提示层。挂一个隐藏视图上，把检查结果以 alert 呈现：
/// - 有新版本 → 「立即更新」按优先级移交全能签(nsk-sign) → SideStore/AltStore → 复制链接兜底
/// - 无更新 → 轻提示
/// - 检查失败 → 显示错误
struct UpdatePromptView: View {
    @ObservedObject var checker: UpdateChecker
    @Binding var showResult: Bool
    @State private var showNiuwaGuide = false

    var body: some View {
        Color.clear.frame(width: 0, height: 0)
            .alert("检查更新", isPresented: $showResult) {
                if let u = checker.availableUpdate {
                    Button(UpdateInstaller.canHandoff ? "立即更新" : "复制链接·去牛蛙安装") {
                        Task { await performUpdate(u) }
                    }
                    Button("浏览器下载") {
                        Task { await UpdateInstaller.openInSafari(downloadURL: u.downloadURL) }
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
                    Text("已是最新版本（v\(UpdateChecker.currentVersion()) build \(UpdateChecker.currentBuild())）。")
                }
            }
            .alert("已复制下载链接", isPresented: $showNiuwaGuide) {
                Button("知道了", role: .cancel) {}
            } message: {
                Text(UpdateInstaller.niuwaGuide)
            }
    }

    private func message(for u: AvailableUpdate) -> String {
        var parts = ["发现新版本 \(u.version)（当前 \(UpdateChecker.currentVersion())）"]
        if let build = u.build { parts.append("build \(build)") }
        if !u.sizeText.isEmpty { parts.append(u.sizeText) }
        if let notes = u.notes, !notes.isEmpty { parts.append(notes) }
        parts.append(UpdateInstaller.canHandoff
                     ? "点「立即更新」将跳转全能签/侧载工具自动下载，随后在工具内签名安装。"
                     : "点「复制链接」后到签名工具（全能签/牛蛙）粘贴下载安装。")
        return parts.joined(separator: "\n")
    }

    private func performUpdate(_ u: AvailableUpdate) async {
        // 移交优先级：全能签（官方 scheme，自动下载）→ SideStore/AltStore → 剪贴板兜底
        if await UpdateInstaller.handoffToNskSign(downloadURL: u.downloadURL) { return }
        if await UpdateInstaller.handoffToSideStore(downloadURL: u.downloadURL) { return }
        UpdateInstaller.copyDownloadLink(u.downloadURL)
        showNiuwaGuide = true
    }
}
