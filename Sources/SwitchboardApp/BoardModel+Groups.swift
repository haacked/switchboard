import SwiftUI
import SwitchboardCore

extension BoardModel {
  /// The group that ⇧⌘N starts a session in: the group of the ringed card on the Board, else of the current
  /// Inbox item or the selected session. A chat's group is the one it manages.
  var newSessionGroup: GroupSummary? {
    let session = visibleView == .board ? allBoard.first { $0.id == currentBoardCard } : acknowledgeTarget
    guard let group = session?.chat ?? session?.group else { return nil }
    return groups.first { $0.id == group }
  }

  /// Shows the Board in group lanes with its new group name field open.
  func startNewGroup() {
    UserDefaults.standard.set(BoardLanes.group.rawValue, forKey: BoardLanes.storageKey)
    show(.board)
    namingGroup = true
  }

  /// Creates an empty group and closes the name field. When sbd refuses the
  /// name, such as one that another group has, the field stays open.
  func createGroup(_ name: String) {
    perform(
      "group-add", ["name": .string(name)],
      then: { result in
        self.namingGroup = false
        self.showAnsweredGroup(result)
      },
      failed: { error in
        self.actionError = "\(error)"
        // The field keeps its focus and its text. Without this announcement, VoiceOver says nothing.
        AccessibilityNotification.Announcement("\(error)").post()
      })
  }

  /// Deletes a group with no sessions, no plans, and no open chat at once, and asks first about any other group.
  func requestDeleteGroup(_ group: GroupSummary) {
    if GroupDeletion.asks(group, hasChat: hasOpenChat(group.id)) {
      confirmingGroupDelete = group
    } else {
      deleteGroup(group.id)
    }
  }

  /// True when the group has a chat that is not done. `group-rm` marks that chat done.
  func hasOpenChat(_ group: String) -> Bool { chat(of: group)?.markedDone == false }

  /// Deletes the group. sbd moves its sessions to no group and leaves them running.
  func deleteGroup(_ id: String) {
    confirmingGroupDelete = nil
    groups.removeAll { $0.id == id }
    perform("group-rm", ["group": .string(id)])
  }

  /// Approves a description that Claude wrote or that waits for the user's approval: sbd marks the text as the
  /// user's and approved. `shown` is the text that the Approve button showed. The app sends nothing when its copy
  /// changed since then, and sbd refuses the approval when its stored text differs from `shown`, because the user
  /// did not see the new text. The Board shows the new author and approval before sbd answers. Only a click on
  /// Approve may call it.
  func approveGroupDescription(_ id: String, shown: String) {
    guard let index = groups.firstIndex(where: { $0.id == id }), groups[index].descriptionNeedsApproval,
      let text = groups[index].description, text == shown
    else { return }
    groups[index].describe(text, by: .you, approved: true)
    perform("group-describe-approve", ["group": .string(id), "text": .string(text)])
  }

  /// Adds a link to the group. A blank title leaves sbd to use the URL. `added` runs once sbd stores the link. It
  /// sends nothing and reports why when sbd would refuse the URL or the title. That error belongs to the group's own
  /// check, which any link that passes clears, so a link with another URL never clears sbd's refusal of an add.
  func addGroupLink(_ id: String, url: String, title: String, added: (() -> Void)? = nil) {
    let check = UserAction("group-link-check", ["group": .string(id)])
    var args: [String: JSON] = ["group": .string(id), "by": .string(Author.you.rawValue)]
    do {
      let clean = try ExternalLink.cleanURL(url)
      args["url"] = .string(clean)
      let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
      if !title.isEmpty { args["title"] = .string(try ExternalLink.cleanTitle(title, url: clean)) }
    } catch {
      showError("\(error)", from: check)
      return
    }
    clearError(from: check)
    perform("group-link-add", args, then: { _ in added?() })
  }
}
