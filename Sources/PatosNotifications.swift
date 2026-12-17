import UserNotifications

@MainActor
enum PatosNotifications {
    private static var authorization: Task<Void, Never>?

    static func prepare() {
        guard authorization == nil else { return }
        authorization = Task {
            let center = UNUserNotificationCenter.current()
            let settings = await center.notificationSettings()
            if settings.authorizationStatus == .notDetermined {
                _ = try? await center.requestAuthorization(options: [.alert, .sound])
            }
        }
    }

    static func complete(_ turnID: UUID) {
        prepare()
        Task {
            await authorization?.value
            let center = UNUserNotificationCenter.current()
            let status = await center.notificationSettings().authorizationStatus
            guard status == .authorized || status == .provisional else { return }
            let content = UNMutableNotificationContent()
            content.title = "Patos"
            content.body = "本轮协作已完成"
            content.sound = .default
            try? await center.add(UNNotificationRequest(identifier: turnID.uuidString, content: content, trigger: nil))
        }
    }
}
