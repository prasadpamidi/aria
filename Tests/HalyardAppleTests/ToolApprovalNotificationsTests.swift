#if canImport(UserNotifications) && (os(iOS) || os(macOS) || os(watchOS) || os(visionOS))

    import Foundation
    import UserNotifications
    import XCTest
    @testable import Halyard
    @testable import HalyardApple

    /// G4: a lock-screen answer maps to the same `ToolApproval` the card
    /// gives, and a notification carries the ask's id.
    final class ToolApprovalNotificationsTests: XCTestCase {
        func testActionsMapToApprovals() {
            XCTAssertEqual(ToolApprovalNotifications.approval(forAction: ToolApprovalNotifications.allowOnceAction), .allowOnce)
            XCTAssertEqual(
                ToolApprovalNotifications.approval(forAction: ToolApprovalNotifications.allowForThreadAction),
                .allowForThread
            )
            XCTAssertEqual(
                ToolApprovalNotifications.approval(forAction: ToolApprovalNotifications.denyAction),
                .deny(reason: "the user did not allow it")
            )
            XCTAssertNil(ToolApprovalNotifications.approval(forAction: UNNotificationDefaultActionIdentifier))
            XCTAssertEqual(ToolApprovalNotifications.category.actions.count, 3)
        }

        func testRequestCarriesTheApprovalId() {
            let pending = PendingToolApproval(
                id: UUID(),
                request: ToolApprovalRequest(
                    call: ToolCall(id: "c1", name: "mail__send_email", arguments: .object([:])),
                    effect: .destructive,
                    threadId: "t"
                ),
                askedAt: Date(),
                expiresAt: nil
            )
            let request = ToolApprovalNotifications.request(for: pending, title: "Send email?", body: "To Ana")
            XCTAssertEqual(request.identifier, pending.id.uuidString)
            XCTAssertEqual(request.content.categoryIdentifier, ToolApprovalNotifications.categoryIdentifier)
            XCTAssertEqual(ToolApprovalNotifications.approvalId(in: request.content.userInfo), pending.id)
        }
    }

#endif
