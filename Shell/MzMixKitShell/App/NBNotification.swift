import Foundation
import UserNotifications

/// iOS 系统级本地通知（Shell v1.1.4 / web-b150）。
/// 网页 nbnotify.js 发 `sysNotify` 命令 → NBBridge → 本类投递本地通知。
/// 无需 APNs / 服务器：App 前台以横幅展示，后台 / 锁屏以系统通知展示。
/// 权限按需（首次通知时）请求，避免一打开就弹系统授权框打断用户。
final class NBNotification: NSObject, UNUserNotificationCenterDelegate {
    static let shared = NBNotification()

    private var pending: [(title: String, body: String, sound: Bool)] = []
    private var requesting = false

    /// 启动时安装 delegate（不弹授权框）。
    func install() {
        UNUserNotificationCenter.current().delegate = self
    }

    /// 投递一条系统通知；权限未定时先请求授权，授权后补发排队项。
    func post(title: String, body: String, sound: Bool = true) {
        let center = UNUserNotificationCenter.current()
        center.getNotificationSettings { [weak self] settings in
            guard let self else { return }
            switch settings.authorizationStatus {
            case .authorized, .provisional, .ephemeral:
                self.deliver(title: title, body: body, sound: sound)
            case .notDetermined:
                DispatchQueue.main.async {
                    self.pending.append((title, body, sound))
                    guard !self.requesting else { return }
                    self.requesting = true
                    center.requestAuthorization(options: [.alert, .sound, .badge]) { granted, _ in
                        DispatchQueue.main.async {
                            self.requesting = false
                            NSLog("[Shell] notification authorization granted=\(granted)")
                            let queued = self.pending
                            self.pending.removeAll()
                            if granted {
                                queued.forEach { self.deliver(title: $0.title, body: $0.body, sound: $0.sound) }
                            }
                        }
                    }
                }
            default:
                NSLog("[Shell] notification denied, skip sysNotify")
            }
        }
    }

    private func deliver(title: String, body: String, sound: Bool) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = sound ? .default : nil
        content.categoryIdentifier = "mzmix.nb"
        // 立即触发（0.05s），无需远端推送；identifier 唯一避免系统合并覆盖。
        let trigger = UNTimeIntervalNotificationTrigger(timeInterval: 0.05, repeats: false)
        let req = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: trigger)
        UNUserNotificationCenter.current().add(req) { err in
            if let err { NSLog("[Shell] notification add error: \(err.localizedDescription)") }
        }
    }

    // 前台也展示横幅 + 声音 + 通知列表
    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .sound, .list])
    }
}
