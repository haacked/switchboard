import Foundation
import SwitchboardCore

extension Service {
  /// Who wrote a request's message or made its choice. A request comes from a Claude Code when it names a sending
  /// session in `from`, even one that sbd no longer knows, or when it carries `insideClaude`. Every other request
  /// comes from the user. `attributed` sets `insideClaude` on each request that neither the app nor sbd sent.
  static func author(_ args: JSON) -> MessageAuthor {
    args["from"] != nil || args["insideClaude"]?.bool == true ? .claude : .you
  }

  /// Who wrote a new session's first prompt: `author`, and the asking session that `attributed` set as `caller`.
  struct PromptAuthor {
    var by: MessageAuthor
    var from: String?
    static let you = PromptAuthor(by: .you)
  }

  static func promptAuthor(_ args: JSON) -> PromptAuthor {
    let by = author(args)
    return PromptAuthor(by: by, from: by == .claude ? args["caller"]?.string : nil)
  }

  /// Whether the user sent the request: the app, or sbd's own code. `attributed` sets `by` and `insideClaude` on
  /// every other request. A request that names an asking session in `caller` is never the user's either. It
  /// ignores `from`, because the app's `parent` request uses `from` for the old parent.
  static func isUser(_ args: JSON) -> Bool {
    args["insideClaude"]?.bool != true && args["caller"] == nil && (try? Author(parsing: args["by"]?.string)) == .you
  }

  /// Throws `refusal` unless the user sent the request, as `isUser` decides.
  func requireUser(_ args: JSON, _ refusal: String) throws {
    guard Self.isUser(args) else { throw APIError(refusal) }
  }

  /// Throws `refusal` unless the app sent the request for the user. It refuses sbd's own code too, which `requireUser`
  /// passes.
  func requireApp(_ args: JSON, caller: Caller, _ refusal: String) throws {
    guard case .client = caller else { throw APIError(refusal) }
    try requireUser(args, refusal)
  }

  /// Throws unless the request comes from the user or from Claude in session `id`: a request whose `by` is
  /// `claude` must name `id` in `caller`. `act` names what the request does, such as "add or remove links".
  func requireOwnSession(_ id: String, _ args: JSON, _ act: String) throws {
    guard try Author(parsing: args["by"]?.string) == .claude else { return }
    guard args["caller"]?.string != nil else { throw APIError("Claude can \(act) only from inside its own session") }
    guard isCaller(id, args) else { throw APIError("Claude can \(act) only on its own session") }
  }

  /// Refuses a request that acts for the user unless the user sent it, as `isUser` decides. `act` names what the
  /// request does.
  static func refuseClaude(_ args: JSON, _ act: String) throws {
    guard !isUser(args) else { return }
    throw APIError("\(act) for you, so only you can send it, from the Switchboard app")
  }
}
