import SwiftUI
import SwitchboardCore

extension TextOption {
  /// Runs the action of `option`, which the user saw under the number, with the trimmed text. sbd refuses the text
  /// when the option's label or action changed since then. A pause takes only a link to a Slack thread. For any other
  /// text it sends nothing and returns the refusal.
  @discardableResult
  static func submit(
    _ text: Binding<String>, session: String, ref: String, option number: Int, _ option: TriageOption,
    to model: BoardModel
  ) -> String? {
    var link: String?
    if option.action == .pause, !text.wrappedValue.isBlank {
      do { link = try SlackThreadRef.requireLink(text.wrappedValue) } catch { return "\(error)" }
    }
    submit(text) {
      model.choose(
        session, ref: ref, option: number, action: option.action, label: option.label, text: link ?? $0, sent: $1)
    }
    return nil
  }

  /// Hands the trimmed text to `send` with a closure to run once sbd accepts it. The field keeps the text until
  /// then, and empties only if the user didn't change the text meanwhile.
  static func submit(_ text: Binding<String>, send: (String, @escaping () -> Void) -> Void) {
    let sent = text.wrappedValue.trimmed
    guard !sent.isEmpty else { return }
    send(sent) { if text.wrappedValue.trimmed == sent { text.wrappedValue = "" } }
  }
}
