import AppKit
import SwiftUI
import Testing
@testable import Ghostty

@MainActor
struct WorkspaceSessionBadgeTests {
    @Test(arguments: [false, true])
    func markingReplyReadPreservesSessionBadgeSize(compact: Bool) throws {
        func size(_ status: WorkspaceAgentStatus, reservesUnreadSpace: Bool) -> CGSize {
            NSHostingView(rootView: WorkspaceAgentBadge(
                status: status, compact: compact, reservesUnreadSpace: reservesUnreadSpace
            )).intrinsicContentSize
        }

        // A new turn can begin before the previous reply has been read.
        var status = WorkspaceAgentStatus()
        for event in [WorkspaceAgentEvent.Kind.stopped, .submitted, .approval, .turnFailed] {
            status.apply(.init(event))
            try #require(status.unread)
            var read = status
            read.markRead()

            let unreadSize = size(status, reservesUnreadSpace: true)
            #expect(unreadSize == size(status, reservesUnreadSpace: false))
            #expect(size(read, reservesUnreadSpace: true) == unreadSize, "Phase \(status.phase)")
            #expect(size(read, reservesUnreadSpace: false).width < unreadSize.width)
        }
    }
}
