#if canImport(UserNotifications) && (os(iOS) || os(macOS) || os(watchOS) || os(visionOS))

    import Foundation
    import Halyard
    import UserNotifications

    // MARK: - ToolApprovalNotifications

    /// The lock-screen form of an approval card (G4).
    ///
    /// When the app is in the background a `PendingToolApproval` can't
    /// show as a card, so the app posts it as a notification the user
    /// answers without unlocking: register `category` once at launch,
    /// post `request(for:)` for each pending ask, and in the notification
    /// delegate pass the response to `answer(_:in:)`.
    ///
    /// "Allow once" runs in the background; "Allow in this chat" and
    /// "Don't allow" too. None of them asks for Face ID, so an app that
    /// wants that for destructive tools sets `authenticationRequired` on
    /// its own copy of the actions.
    public enum ToolApprovalNotifications {
        public static let categoryIdentifier = "aria.tool-approval"
        public static let allowOnceAction = "aria.tool-approval.allow-once"
        public static let allowForThreadAction = "aria.tool-approval.allow-thread"
        public static let denyAction = "aria.tool-approval.deny"
        /// The `userInfo` key holding the approval's id.
        public static let approvalIdKey = "aria.toolApprovalId"

        /// The notification category with the three answers.
        public static var category: UNNotificationCategory {
            UNNotificationCategory(
                identifier: categoryIdentifier,
                actions: [
                    UNNotificationAction(identifier: allowOnceAction, title: "Allow once"),
                    UNNotificationAction(identifier: allowForThreadAction, title: "Allow in this chat"),
                    UNNotificationAction(
                        identifier: denyAction,
                        title: "Don't allow",
                        options: [.destructive]
                    ),
                ],
                intentIdentifiers: []
            )
        }

        /// A notification for `pending`, with the approval's id as its
        /// identifier so it can be withdrawn once the ask ends.
        public static func request(
            for pending: PendingToolApproval,
            title: String,
            body: String
        ) -> UNNotificationRequest {
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = body
            content.categoryIdentifier = Self.categoryIdentifier
            content.userInfo = [Self.approvalIdKey: pending.id.uuidString]
            content.interruptionLevel = .timeSensitive
            return UNNotificationRequest(identifier: pending.id.uuidString, content: content, trigger: nil)
        }

        /// The answer an action identifier stands for, or `nil` for one
        /// that answers nothing (opening the app, dismissing).
        public static func approval(forAction identifier: String) -> ToolApproval? {
            switch identifier {
            case self.allowOnceAction: .allowOnce
            case self.allowForThreadAction: .allowForThread
            case self.denyAction: .deny(reason: "the user did not allow it")
            default: nil
            }
        }

        /// The approval id a notification carries.
        public static func approvalId(in userInfo: [AnyHashable: Any]) -> UUID? {
            (userInfo[self.approvalIdKey] as? String).flatMap(UUID.init(uuidString:))
        }

        /// Answer `center` from a notification response. Returns whether
        /// the response answered a pending ask.
        @discardableResult
        public static func answer(_ response: UNNotificationResponse, in center: ToolApprovalCenter) async -> Bool {
            let content = response.notification.request.content
            guard let id = Self.approvalId(in: content.userInfo),
                  let approval = Self.approval(forAction: response.actionIdentifier) else {
                return false
            }
            return await center.answer(id, with: approval)
        }
    }

#endif
