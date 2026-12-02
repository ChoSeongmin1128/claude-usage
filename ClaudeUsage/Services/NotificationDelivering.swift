import Foundation
import UserNotifications

protocol NotificationDelivering {
    func requestPermission() async
    func isPermissionDenied() async -> Bool
    func deliver(title: String, body: String)
}

final class UserNotificationDeliverer: NotificationDelivering {
    func requestPermission() async {
        do {
            _ = try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])
        } catch {
            Logger.warning("알림 권한 확인 실패: \(error.localizedDescription)")
        }
    }

    func isPermissionDenied() async -> Bool {
        await UNUserNotificationCenter.current().notificationSettings().authorizationStatus == .denied
    }

    func deliver(title: String, body: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default

        let request = UNNotificationRequest(
            identifier: UUID().uuidString,
            content: content,
            trigger: nil
        )

        UNUserNotificationCenter.current().add(request) { error in
            if let error = error {
                Logger.error("알림 발송 실패: \(error)")
            } else {
                Logger.info("알림 발송: \(title) - \(body)")
            }
        }
    }
}
