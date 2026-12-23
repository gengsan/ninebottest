import SwiftUI

@main
struct MzMixKitShellApp: App {
    @StateObject private var updater = HotUpdaterHolder()
    @State private var pageReady = false

    init() {
        // v1.1.4：安装系统级本地通知 delegate（授权按需在首次 sysNotify 时请求）。
        NBNotification.shared.install()
    }

    var body: some Scene {
        WindowGroup {
            ZStack {
                // v1.1.2：底色与启动遮罩一致，避免 WebView 首帧前的纯黑/纯白闪烁。
                Color(red: 0x0b / 255.0, green: 0x0f / 255.0, blue: 0x19 / 255.0)
                    .ignoresSafeArea()
                WebShellView(updater: updater.value, onReady: {
                    // didFinish：页面已渲染完成，收起启动遮罩
                    DispatchQueue.main.async {
                        withAnimation(.easeOut(duration: 0.25)) { pageReady = true }
                    }
                })
                .edgesIgnoringSafeArea(.all)
                if !pageReady {
                    LaunchOverlay()
                        .transition(.opacity)
                }
            }
            .preferredColorScheme(.dark)
            .onAppear {
                // 兜底：极端情况页面迟迟未 finish 时，最多遮挡 15 秒后露出 WebView 真实状态
                DispatchQueue.main.asyncAfter(deadline: .now() + 15) {
                    if !pageReady { pageReady = true }
                }
            }
        }
    }
}

/// v1.1.2 启动遮罩：在线加载远端网页（DNS/TLS/下载资源）期间显示深色底 + 标题 + 进度，
/// 替代此前「打开后先纯黑屏、几秒后才有内容」的无反馈等待。
struct LaunchOverlay: View {
    var body: some View {
        ZStack {
            Color(red: 0x0b / 255.0, green: 0x0f / 255.0, blue: 0x19 / 255.0)
                .ignoresSafeArea()
            VStack(spacing: 14) {
                Text("MzMixKit Shell")
                    .font(.system(size: 22, weight: .bold, design: .rounded))
                    .foregroundColor(Color(red: 0xe5 / 255.0, green: 0xe7 / 255.0, blue: 0xeb / 255.0))
                ProgressView()
                    .progressViewStyle(.circular)
                    .tint(Color(red: 0x38 / 255.0, green: 0xbd / 255.0, blue: 0xf8 / 255.0))
                Text("正在加载控制台网页…")
                    .font(.system(size: 13))
                    .foregroundColor(Color(red: 0x94 / 255.0, green: 0xa3 / 255.0, blue: 0xb8 / 255.0))
            }
        }
    }
}

/// HotUpdater 不是 ObservableObject，用 holder 持有避免 SwiftUI 反复创建。
final class HotUpdaterHolder: ObservableObject {
    let value = HotUpdater()
}
