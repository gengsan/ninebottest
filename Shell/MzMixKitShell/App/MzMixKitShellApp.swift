import SwiftUI

@main
struct MzMixKitShellApp: App {
    @StateObject private var updater = HotUpdaterHolder()
    var body: some Scene {
        WindowGroup {
            WebShellView(updater: updater.value, onReady: {})
                .edgesIgnoringSafeArea(.all)
        }
    }
}

/// HotUpdater 不是 ObservableObject，用 holder 持有避免 SwiftUI 反复创建。
final class HotUpdaterHolder: ObservableObject {
    let value = HotUpdater()
}
