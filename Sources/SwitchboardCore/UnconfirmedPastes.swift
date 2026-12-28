import Foundation

/// The pasted messages whose UserPromptSubmit sbd has not seen, oldest first. claude keeps a message that reaches it
/// during a turn, and submits it after that turn ends. Another prompt takes none of them from the list. sbd folds the
/// same events in as they happen and when it replays the log, so a restart keeps the list.
public struct UnconfirmedPastes: Codable, Equatable, Sendable {
  /// How long a paste counts from its `since`. sbd can miss a UserPromptSubmit, so a record can stay in the list after
  /// claude submitted the message.
  public static let windowMs: Int64 = 10_000

  public struct Paste: Codable, Equatable, Sendable {
    /// The message, with the paths of its images.
    public let text: String
    /// When sbd started to type, when the paste ended, or when a turn last ended, whichever came last.
    public var since: Int64

    func counts(now: Int64) -> Bool { now - since < UnconfirmedPastes.windowMs }
  }

  public var pastes: [Paste] = []

  public init() {}

  /// Whether claude can still hold a pasted message that it has not submitted, and that a stop would drop.
  public func waits(now: Int64) -> Bool { pastes.contains { $0.counts(now: now) } }

  /// Starts the time of each paste again.
  public mutating func restart(now: Int64) {
    for index in pastes.indices { pastes[index].since = now }
  }

  /// Folds the event into `facts` and then into the list. `now` is the time from which a paste counts.
  public mutating func apply(_ event: Event, with facts: inout SessionFacts, now: Int64) {
    let turnRan = facts.turnRunning
    let answerEndsTurn = facts.answerEndsTurn(event)
    facts.apply(event)
    // sbd can miss the start of a turn, so an event that ends one counts when the facts show no turn too. A claude
    // that exited submits nothing, and a new time would refuse the end of a conversation after its claude stopped.
    if turnRan || event.endsTurn || answerEndsTurn, !facts.turnRunning, !event.endsClaude { restart(now: now) }
    let text = event.data["text"]?.string ?? ""
    switch event.kind {
    case "started", "resumed":
      pastes = []
    case "pasting" where !SlashCommand.isBuiltIn(prompt: text):
      // While no turn runs, claude holds no older message for longer than `windowMs`.
      if !facts.turnRunning { pastes.removeAll { !$0.counts(now: now) } }
      pastes.append(Paste(text: text, since: now))
    case "delivered":
      if let index = pastes.lastIndex(where: { $0.text == text }) { pastes[index].since = now }
    case "requeued":
      if let index = pastes.lastIndex(where: { $0.text == text }) { pastes.remove(at: index) }
    case "UserPromptSubmit" where !event.fromSubagent:
      // A payload without a prompt shows no text that claude submitted, so it confirms no paste.
      if let prompt = event.data["prompt"]?.string { confirm(prompt) }
    default:
      break
    }
  }

  /// Removes the oldest paste that claude submitted as `prompt`, and the ones before it, because claude submits
  /// messages in order. A prompt that no paste typed removes none. A paste types its text unchanged, so a prompt with
  /// `/plan ` or white space before that text is another prompt. No prompt confirms a paste with images, because
  /// claude shows `[Image #n]` where the paste's text holds a path.
  private mutating func confirm(_ prompt: String) {
    guard let index = pastes.firstIndex(where: { InboxRequest.isPrompt(prompt, ofPaste: $0.text) }) else { return }
    pastes.removeSubrange(...index)
  }
}
