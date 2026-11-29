import SwiftUI

/// 更新提示层。挂一个隐藏视图上，把检查结果以 alert 呈现：
/// - 有新版本 → 「复制链接·去牛蛙安装」（装有 SideStore 时为直接移交）/「浏览器下载」/「稍后」
/// - 无更新 → 轻提示
/// - 检查失败 → 显示错误
/// 牛蛙助手无公开 URL Scheme，走剪贴板 + 步骤引导；SideStore/AltStore 有则直跳。
struct UpdatePromptView: View {
    @ObservedObject var checker: UpdateChecker
    @Binding var showResult: Bool
    @State private var showNiuwaGuide = false
    @State private var showSafariFallback = false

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
                    Text("已是最新版本（\(UpdateChecker.currentVersion())）。")
                }
            }
            .alert("已复制下载链接", isPresented: $showNiuwaGuide) {
                Button("知道了", role: .cancel) {}
            } message: {
                Text(UpdateInstaller.niuwaGuide)
            }
            .alert("浏览器下载", isPresented: $showSafariFallback) {
                Button("好", role: .cancel) {}
            } message: {
                Text("IPA 已开始下载到「文件」。可在牛蛙助手 → 文件管理 → 右上角 + 号导入，再签名安装。")
            }
    }

    private func message(for u: AvailableUpdate) -> String {
        var parts = ["发现新版本 \(u.version)（当前 \(UpdateChecker.currentVersion())）"]
        if let build = u.build { parts.append("build \(build)") }
        if !u.sizeText.isEmpty { parts.append(u.sizeText) }
        if let notes = u.notes, !notes.isEmpty { parts.append(notes) }
        parts.append(UpdateInstaller.canHandoff
                     ? "点「立即更新」将交给 SideStore/AltStore 下载并签名安装。"
                     : "点「复制链接」后到牛蛙助手「下载」页粘贴即可，全程不用电脑。")
        return parts.joined(separator: "\n")
    }

    private func performUpdate(_ u: AvailableUpdate) async {
        // 优先直接移交 SideStore / AltStore
        if await UpdateInstaller.handoffToSideStore(downloadURL: u.downloadURL) { return }
        // 牛蛙路线：复制链接 + 步骤引导
        UpdateInstaller.copyDownloadLink(u.downloadURL)
        showNiuwaGuide = true
    }
}
