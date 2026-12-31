import SwiftUI
import SwitchboardCore

/// The accounts a session can move to, for a context menu's Move to Account
/// submenu and the session header's account menu.
struct MoveToAccountMenuItems: View {
  @EnvironmentObject var model: BoardModel
  let session: SessionSummary

  var body: some View {
    let lock = SessionAccountMenu.groupLock(for: session, groups: model.groups, accounts: model.accounts)
    if let lock {
      Text(lock.line)
      Divider()
    }
    ForEach(
      SessionAccountMenu.entries(
        for: session, accounts: model.accounts, usage: model.usage, groups: model.groups)
    ) { entry in
      Button {
        model.requestAccountMove(session.id, to: entry.folder)
      } label: {
        if entry.checked { Label(entry.title, systemImage: "checkmark") } else { Text(entry.title) }
      }
      .disabled(entry.disabled)
      .help(entry.help ?? "")
    }
    if let lock, model.boardShowsGroup(lock.groupID) {
      Divider()
      Button("Show \(lock.groupName) on the Board") { model.showGroupOnBoard(session) }
    }
  }
}

/// The session header's account, by its name. Its menu moves the session when it can move.
struct SessionAccountControl: View {
  @EnvironmentObject var model: BoardModel
  let session: SessionSummary

  var body: some View {
    if let folder = session.account {
      let name = GroupAccountMenu.name(folder, accounts: model.accounts, usage: model.usage)
      Group {
        if SessionAccountMenu.shows(session, accounts: model.accounts) {
          Menu {
            MoveToAccountMenuItems(session: session)
          } label: {
            Text(name)
          }
          .menuStyle(.borderlessButton)
          .controlSize(.small)
          .help("\(name)\n\(Self.help(session, moves: true))")
        } else {
          Text(name).secondaryText().help("\(name)\n\(Self.help(session, moves: false))")
        }
      }
      .captionFont()
      .accessibilityLabel("Account: \(name)")
      .accessibilityIdentifier("session-account-\(session.id)")
    }
  }

  static func help(_ s: SessionSummary, moves: Bool) -> String {
    let line = "The \(s.runningAgent.displayName) account this session runs under"
    return moves ? "\(line). Pick another to move the session to it." : line
  }
}
