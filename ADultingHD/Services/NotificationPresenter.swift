import UserNotifications

/// Without a delegate the system silently drops notifications posted while
/// the app is in the foreground, which is when most pulls run. The
/// notification center holds its delegate weakly, so `shared` owns it.
final class NotificationPresenter: NSObject, UNUserNotificationCenterDelegate, Sendable {
    static let shared = NotificationPresenter()
    static let presentationOptions: UNNotificationPresentationOptions = [.banner, .list, .sound]

    /// Call during launch. Not for unit-test or fixture runs.
    static func install() {
        UNUserNotificationCenter.current().delegate = shared
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler(Self.presentationOptions)
    }
}
