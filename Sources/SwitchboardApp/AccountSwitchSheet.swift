import SwiftUI
import SwitchboardCore

/// Asks to switch the account for new sessions, or to move sessions to the active account. The text scrolls once it
/// is taller than 360 pt, so the buttons stay on screen however many sessions stay on their account.
struct AccountSwitchSheet: View {
  @EnvironmentObject var model: BoardModel
  let change: AccountSwitch

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      Text(change.title).font(.headline)
      ScrollView {
        VStack(alignment: .leading, spacing: 10) {
          if change.switches { Text("New sessions use \(change.name) either way.") }
          if change.moves { Text(AccountMove.consequences) }
          let stays = change.stays
          if !stays.isEmpty {
            Text("These sessions stay on their account:").font(.subheadline.bold())
            ForEach(stays) { StayGroupView(group: $0) }
          }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
      }
      .frame(maxHeight: 360)
      .fixedSize(horizontal: false, vertical: true)
      HStack {
        Spacer()
        Button("Cancel", role: .cancel) { model.switchingAccount = nil }
          .keyboardShortcut(.cancelAction)
        // The button that takes Return sits last, at the trailing edge, where macOS puts a dialog's default button.
        // When the change switches, that button is New Sessions Only, so a habitual click moves no session.
        if change.moves {
          let n = change.plan.moved.count
          let s = n == 1 ? "" : "s"
          Button(change.switches ? "Also Move \(n) Existing Session\(s)" : "Move \(n) Session\(s)") {
            model.confirmAccountSwitch(change, move: true)
          }
          .keyboardShortcut(change.switches ? nil : .defaultAction)
        }
        if change.switches {
          Button("New Sessions Only") { model.confirmAccountSwitch(change, move: false) }
            .keyboardShortcut(.defaultAction)
        }
      }
    }
    .padding()
    .frame(width: 480)
  }
}

/// The sessions that stay on their account for one reason. The reason shows once. The names of more than one session
/// sit in a list that opens on a click.
private struct StayGroupView: View {
  let group: AccountSwitch.StayGroup

  var body: some View {
    VStack(alignment: .leading, spacing: 2) {
      Text(verbatim: group.sentence).textSelection(.enabled)
      if group.names.count == 1 {
        Text(verbatim: group.names[0]).foregroundStyle(.secondary).textSelection(.enabled)
      } else {
        DisclosureGroup("\(group.names.count) sessions") {
          Text(verbatim: englishList(group.names))
            .foregroundStyle(.secondary)
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
      }
    }
  }
}
