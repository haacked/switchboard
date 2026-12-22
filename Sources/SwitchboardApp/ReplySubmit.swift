import SwiftUI
import SwitchboardCore

extension TextOption {
  /// Runs the option's action with the trimmed text. A pause takes only a link to a Slack thread. For any other text
  /// it sends nothing and returns the refusal.
  @discardableResult
  static func submit(
    _ text: Binding<String>, session: String, ref: String, option number: Int, action: TriageAction,
    to model: BoardModel
  ) -> String? {
    var link: String?
    if action == .pause, !trimmed(text.wrappedValue).isEmpty {
      do { link = try SlackThreadRef.requireLink(text.wrappedValue) } catch { return "\(error)" }
    }
    submit(text) { model.choose(session, ref: ref, option: number, action: action, text: link ?? $0, sent: $1) }
    return nil
  }

  /// Hands the trimmed text to `send` with a closure to run once sbd accepts it. The field keeps the text until
  /// then, and empties only if the user didn't change the text meanwhile.
  static func submit(_ text: Binding<String>, send: (String, @escaping () -> Void) -> Void) {
    let sent = trimmed(text.wrappedValue)
    guard !sent.isEmpty else { return }
    send(sent) { if trimmed(text.wrappedValue) == sent { text.wrappedValue = "" } }
  }

  static func trimmed(_ text: String) -> String { text.trimmingCharacters(in: .whitespacesAndNewlines) }
}
