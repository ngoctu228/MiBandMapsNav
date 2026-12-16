import Foundation
import UserNotifications

@MainActor
final class NotificationDispatcher: NSObject, ObservableObject {
    @Published private(set) var authorizationStatus: UNAuthorizationStatus = .notDetermined
    @Published private(set) var logs: [NotificationLogEntry] = []
    @Published private(set) var totalSentCount: Int = 0

    private var dispatchedMilestonesByStep: [Int: Set<AlertMilestone>] = [:]
    private var lastDispatchTimestamp: Date = .distantPast
    private let minimumCooldownSeconds: TimeInterval = 1.5
    private let center = UNUserNotificationCenter.current()

    override init() {
        super.init()
        center.delegate = self
        Task {
            await refreshAuthorizationStatus()
        }
    }

    func requestAuthorization() async -> Bool {
        do {
            let granted = try await center.requestAuthorization(options: [.alert, .sound, .badge])
            await refreshAuthorizationStatus()
            return granted
        } catch {
            await refreshAuthorizationStatus()
            return false
        }
    }

    func refreshAuthorizationStatus() async {
        let settings = await center.notificationSettings()
        authorizationStatus = settings.authorizationStatus
    }

    func resetSession() {
        dispatchedMilestonesByStep.removeAll()
        lastDispatchTimestamp = .distantPast
        center.removeAllPendingNotificationRequests()
        center.removeAllDeliveredNotifications()
    }

    /// Evaluates distance thresholds (300m, 100m, 30m, passedTurn, arrived) and prevents spam.
    func evaluateAndDispatch(
        step: NavigationStep,
        remainingMeters: Int,
        isNewStep: Bool,
        isArrived: Bool
    ) {
        guard let milestone = resolveMilestone(
            remainingMeters: remainingMeters,
            isNewStep: isNewStep,
            isArrived: isArrived
        ) else {
            return
        }

        var sentForStep = dispatchedMilestonesByStep[step.index] ?? []
        if sentForStep.contains(milestone) {
            return
        }

        let now = Date()
        if !isNewStep && !isArrived && now.timeIntervalSince(lastDispatchTimestamp) < minimumCooldownSeconds {
            return
        }

        sentForStep.insert(milestone)
        dispatchedMilestonesByStep[step.index] = sentForStep
        lastDispatchTimestamp = now

        let title = step.formattedBandTitle(remainingMeters: remainingMeters, isArrived: isArrived)
        let body = step.formattedBandBody(remainingMeters: remainingMeters, isArrived: isArrived)

        dispatchLocalNotification(
            identifier: "nav_step_\(step.index)_\(milestone.rawValue)_\(Int(now.timeIntervalSince1970))",
            title: title,
            body: body,
            milestoneLabel: milestone.displayName
        )
    }

    func sendTestNotification() {
        let title = "⬅️ 150m • Rẽ trái Lê Văn Lương"
        let body = "Test ANCS: Mi Band 8 Pro sẽ rung và hiển thị thẻ chỉ đường này."
        dispatchLocalNotification(
            identifier: "nav_test_\(Int(Date().timeIntervalSince1970))",
            title: title,
            body: body,
            milestoneLabel: "Test Push"
        )
    }

    private func resolveMilestone(remainingMeters: Int, isNewStep: Bool, isArrived: Bool) -> AlertMilestone? {
        if isArrived {
            return .arrived
        }
        if remainingMeters <= 35 {
            return .m30
        }
        if remainingMeters <= 115 {
            return .m100
        }
        if remainingMeters <= 320 {
            return .m300
        }
        if isNewStep {
            return .passedTurn
        }
        return nil
    }

    private func dispatchLocalNotification(
        identifier: String,
        title: String,
        body: String,
        milestoneLabel: String
    ) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        content.interruptionLevel = .active
        content.threadIdentifier = "miband-navigation-turn"

        let request = UNNotificationRequest(identifier: identifier, content: content, trigger: nil)

        // Keep Notification Center clean so the wrist always surfaces the newest turn instruction.
        center.removeAllDeliveredNotifications()

        center.add(request) { [weak self] error in
            guard error == nil else { return }
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.totalSentCount += 1
                self.logs.insert(
                    NotificationLogEntry(
                        timestamp: Date(),
                        title: title,
                        body: body,
                        milestoneLabel: milestoneLabel
                    ),
                    at: 0
                )
                if self.logs.count > 30 {
                    self.logs.removeLast(self.logs.count - 30)
                }
            }
        }
    }
}

extension NotificationDispatcher: UNUserNotificationCenterDelegate {
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .list, .sound])
    }
}
