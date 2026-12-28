import Foundation

/// A message that sbd accepted, as the replay of a session's log keeps it.
public struct WaitingMessage: Codable, Equatable, Sendable, LoggedMessage {
  public var text: String
  /// The id of the message's `sent` event, or nil for a message that has none.
  public var sent: Int64?
  /// The id of the `card_message` event that queued the message, or nil for one that a `sent` event queued.
  var card: Int64?
  /// The id of the `pasting` event of the message's last paste, or nil when no paste of it started.
  public var pasting: Int64?
}

/// A message that delivery events name.
protocol LoggedMessage {
  var text: String { get }
  /// The id of the message's `sent` event, or nil when it has none or the log doesn't say.
  var sent: Int64? { get }
}

extension Event {
  /// The id of the `sent` event that this event names in its `sent` field.
  public var namedSent: Int64? { data["sent"]?.int.map(Int64.init) }

  /// Whether this `sent` event is a pause's hold of a launch prompt that claude never read. Only that hold records both
  /// fields.
  public var holdsLaunchPrompt: Bool {
    kind == "sent" && data["held"]?.bool == true && data["first"]?.bool == true
  }

  /// Whether this event records that sbd put a launch's prompt back in the queue because claude never read it.
  var putsBackLaunchPrompt: Bool { holdsLaunchPrompt || unreadPrompt != nil }

  /// Whether this event records a dialog that claude showed at its start, before it read the launch's prompt.
  var opensStartupDialog: Bool { ["trust_dialog", "servers_dialog", "account_dialog"].contains(kind) }

  /// The index of the message that this delivery event is about, among the ones with its text that `eligible` takes.
  /// The event's `sent` field decides:
  /// - No field, in a log from an older sbd: the first message.
  /// - Null, for a message without a `sent` event: the first message without an id, or else the first message.
  /// - An id: the message with that id, or else the first message without an id. It is never one with another id.
  ///
  /// An older sbd can have put a launch's prompt back without its id. So the event can name an id that the message
  /// lacks, or the message can have an id that the event lacks.
  func messageIndex<M: LoggedMessage>(in messages: [M], where eligible: (M) -> Bool = { _ in true }) -> Int? {
    let equal = messages.indices.filter { messages[$0].text == data["text"]?.string && eligible(messages[$0]) }
    guard let named = data["sent"] else { return equal.first }
    let unnamed = equal.first { messages[$0].sent == nil }
    guard named.int != nil else { return unnamed ?? equal.first }
    return equal.first { messages[$0].sent == namedSent } ?? unnamed
  }
}
