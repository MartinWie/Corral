import UserNotifications

/// Opens a sealed notification on this iPhone, before it shows.
final class NotificationService: UNNotificationServiceExtension {
    private var done: ((UNNotificationContent) -> Void)?
    private var plain: UNNotificationContent?

    override func didReceive(_ request: UNNotificationRequest, withContentHandler handler: @escaping (UNNotificationContent) -> Void) {
        guard let content = request.content.mutableCopy() as? UNMutableNotificationContent else { return handler(request.content) }
        (done, plain) = (handler, request.content)
        PushContent.fill(content, keys: PushKeys.all())
        plain = content
        finish(PushContent.message(content) ?? content)
    }

    override func serviceExtensionTimeWillExpire() { if let plain { finish(plain) } }

    private func finish(_ content: UNNotificationContent) {
        done?(content)
        done = nil
    }
}
