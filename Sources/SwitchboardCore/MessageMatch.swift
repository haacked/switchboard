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

  /// The index of the message that this delivery event is about, among the ones that `eligible` takes. Two messages
  /// can have the same text, so the event's `sent` id decides. A message with another id is never the one. A null
  /// `sent` says that the message has no `sent` event. A log from an older sbd has no such field, and the first
  /// message with the text then stands for the event's.
  func messageIndex<M: LoggedMessage>(in messages: [M], where eligible: (M) -> Bool = { _ in true }) -> Int? {
    let equal = messages.indices.filter { messages[$0].text == data["text"]?.string && eligible(messages[$0]) }
    guard let named = data["sent"] else { return equal.first }
    let unnamed = equal.first { messages[$0].sent == nil }
    // An older sbd can have put a prompt back without its id, so a message with an id can still be the null event's.
    guard named.int != nil else { return unnamed ?? equal.first }
    return equal.first { messages[$0].sent == namedSent } ?? unnamed
  }
}
