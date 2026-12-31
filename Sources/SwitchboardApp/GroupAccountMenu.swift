import SwiftUI
import SwitchboardCore

/// The account that a group's sessions run under, in the group's lane. Its
/// menu sets the account or clears it. Setting one asks first when sessions
/// would move to it.
struct GroupAccountMenu: View {
  @EnvironmentObject var model: BoardModel
  let group: GroupSummary
  @State private var confirming: AccountChoice?

  struct AccountChoice: Identifiable {
    var folder: String
    var moves: [SessionSummary]
    var id: String { folder }
  }

  var body: some View {
    if model.accounts.count > 1 || group.account != nil {
      let rows = AccountMenu.rows(accounts: model.accounts, usage: model.usage)
      Menu {
        ForEach(rows) { row in
          Button {
            choose(row.account.folder)
          } label: {
            if row.account.folder == group.account {
              Label(row.account.name, systemImage: "checkmark")
            } else {
              Text(row.choiceTitle)
            }
          }
          .disabled(row.signedOut || row.account.folder == group.account)
        }
        if group.account != nil {
          Divider()
          Button("Use the Account for New Sessions") { model.setGroupAccount(group.id, nil) }
        }
      } label: {
        Text(Self.label(group.account, accounts: model.accounts, usage: model.usage))
      }
      .menuStyle(.borderlessButton)
      .controlSize(.small)
      .fixedSize(horizontal: false, vertical: true)
      .help("The account that this project's sessions run under. \(Self.hostNote)")
      .accessibilityIdentifier("group-account-\(group.id)")
      .confirmationDialog(
        confirming.map { "Run \(group.name)'s sessions under \(Account.name(ofFolder: $0.folder))?" } ?? "",
        isPresented: Binding(isPresent: $confirming),
        presenting: confirming
      ) { choice in
        Button("Use \(Account.name(ofFolder: choice.folder))") { model.setGroupAccount(group.id, choice.folder) }
        Button("Cancel", role: .cancel) {}
      } message: { choice in
        Text(Self.moveMessage(choice.moves))
      }
    }
  }

  private func choose(_ folder: String) {
    let moves = model.requestGroupAccount(group.id, folder)
    if !moves.isEmpty { confirming = AccountChoice(folder: folder, moves: moves) }
  }

  /// Such as `Account: personal`, or `Account: for new sessions` when the
  /// group names none. A folder that sbd no longer lists reads as missing.
  /// An account whose last reading is signed out reads as not signed in,
  /// because sbd moves no session to it.
  static func label(_ folder: String?, accounts: [AccountInfo], usage: [AccountUsage]) -> String {
    "Account: \(folder.map { name($0, accounts: accounts, usage: usage) } ?? "for new sessions")"
  }

  /// `label` without its "Account: ".
  static func name(_ folder: String, accounts: [AccountInfo], usage: [AccountUsage]) -> String {
    let name = Account.name(ofFolder: folder)
    if !accounts.contains(where: { $0.folder == folder }) { return "\(name) (missing)" }
    if usage.first(where: { $0.folder == folder })?.signedOut == true { return "\(name) (not signed in)" }
    return name
  }

  static let hostNote = "A session on a remote host keeps the host's login."

  static func moveMessage(_ moves: [SessionSummary]) -> String {
    let names = moves.map(\.name).joined(separator: ", ")
    let count = moves.count == 1 ? "1 session moves" : "\(moves.count) sessions move"
    return "\(count) to it at the next launch: \(names). Sessions that join the project later move too. \(hostNote)\n\n"
      + AccountMove.consequences
  }
}
