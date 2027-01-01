import SwiftUI
import SwitchboardCore

/// The Chats list's first row, which selects the Operator chat. It shows before sbd creates the chat, and selecting it
/// then asks sbd for the chat. Its context menu holds only Copy Link.
struct OperatorSection: View {
  @EnvironmentObject var model: BoardModel

  var body: some View {
    let session = model.operatorChatSession
    let tag = model.operatorRowTag
    Section {
      OperatorRow(session: session, anchor: tag)
        .tag(tag)
        .sidebarRowChrome(selected: model.selection(in: .chats).wrappedValue.contains(tag))
        .contextMenu {
          if let session { SessionMenuItems(session: session, removableSelection: nil) }
        }
    }
  }
}

/// The dot of a conversation with an unread reply. It keeps its place while hidden, so that the names line up.
struct UnreadDot: View {
  let shown: Bool

  var body: some View {
    Circle().fill(Surface.accent).frame(width: 8, height: 8).opacity(shown ? 1 : 0).accessibilityHidden(true)
  }
}

/// The Operator row: a blue dot while a reply is unread, the name, and the progress or orange mark.
struct OperatorRow: View {
  let session: SessionSummary?
  /// The click anchor of the row's label. A click at the row's leading edge would land beside the dot, where the list
  /// and not the row takes it.
  let anchor: String

  var body: some View {
    let marks = OperatorRowMarks(session)
    HStack(spacing: 6) {
      UnreadDot(shown: marks.unreadDot)
      Label(Manager.operatorChatName, systemImage: "bubble.left.and.text.bubble.right")
        .fontWeight(marks.unreadDot ? .semibold : .medium)
        .lineLimit(1)
        .accessibilityValue(session.map { ChatButtonText.value(ChatMark($0)) } ?? "")
        .clickAnchor(anchor)
      Spacer(minLength: 4)
      if let trailing = marks.trailing { ChatMarkView(mark: trailing) }
    }
    .padding(.vertical, 2)
    .help(AppShortcut.openOperator.help("Ask the Operator to start or manage sessions"))
  }
}
