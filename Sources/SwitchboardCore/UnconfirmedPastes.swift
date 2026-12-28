import Foundation

/// The pasted messages whose UserPromptSubmit sbd has not seen, oldest first. claude keeps a message that reaches it
/// during a turn, and submits it after that turn ends. Another prompt takes none of them from the list. A
/// Codex without hooks sends no UserPromptSubmit, so its paste stays until the rollout shows the end of the message's
/// turn. sbd folds the same events in as they happen and when it replays the log, so a restart keeps the list.
public struct UnconfirmedPastes: Codable, Equatable, Sendable {
  /// How long a paste counts from its `since`. sbd can miss a UserPromptSubmit, so a record can stay in the list after
  /// claude submitted the message.
  public static let windowMs: Int64 = 10_000

  public struct Paste: Codable, Equatable, Sendable {
    /// The message, with the paths of its images.
    public let text: String
    /// The time of the `pasting` event, which no restart moves.
    public let at: Int64
    /// When sbd started to type, when the paste ended, when a turn last ended, or when sbd last restarted, whichever
    /// came last. It is 0 after a restart of sbd that found no agent.
    public var since: Int64
    /// The size of the agent's transcript when sbd started to type, or nil when sbd could not measure it. A read of
    /// the transcript that confirms an older paste raises it to the turn end that the read reached.
    public var offset: UInt64?
    /// Whether the paste ended.
    public var ended = false

    func counts(now: Int64) -> Bool { now - since < UnconfirmedPastes.windowMs }

    /// Whether the message of the rollout can be the one that this paste typed. `text` is what the paste typed,
    /// without surrounding white space. A paste types before codex writes its message. A message without a time
    /// shows that only to a paste with a measured size.
    func typed(_ message: CodexRollout.UserMessage, as text: String) -> Bool {
      guard !text.isEmpty, message.text.trimmingCharacters(in: .whitespacesAndNewlines) == text,
        message.start >= offset ?? 0
      else { return false }
      return message.t.map { $0 >= at } ?? (offset != nil)
    }
  }

  public var pastes: [Paste] = []

  /// The event that confirms a paste of a Codex without hooks. Its data is what `taken` returns.
  public static let takenEvent = "paste-taken"

  /// The data of the event for `paste`, the newest one that a read of the rollout confirmed. The read walked every
  /// user message before the turn end at `end`, for every paste in the list.
  public static func taken(_ paste: Paste, readTo end: UInt64) -> JSON {
    ["text": .string(paste.text), "at": .number(Double(paste.at)), "read_to": .number(Double(end))]
  }

  private static func bytes(_ event: Event, _ key: String) -> UInt64? {
    event.data[key]?.int.map { UInt64(max(0, $0)) }
  }

  public init(_ pastes: [Paste] = []) { self.pastes = pastes }

  /// Whether claude can still hold a pasted message that it has not submitted, and that a stop would drop.
  public func waits(now: Int64) -> Bool { pastes.contains { $0.counts(now: now) } }

  /// How many of the pastes that `waits` counts have ended.
  public func endedCount(now: Int64) -> Int { pastes.count { $0.ended && $0.counts(now: now) } }

  /// Starts the time of each paste again.
  public mutating func restart(now: Int64) {
    for index in pastes.indices { pastes[index].since = now }
  }

  /// Marks each paste as ended, because a paste does not outlast the sbd that ran it. sbd misses the hooks of the time
  /// when it did not run, so with `agentMayRun`, the time of each paste starts again. An agent that does not run
  /// submits nothing, so the time of each paste ends, also the time that an event of the restart gave it.
  public mutating func sbdRestarted(now: Int64, agentMayRun: Bool) {
    for index in pastes.indices { pastes[index].ended = true }
    restart(now: agentMayRun ? now : 0)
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
      if !facts.turnRunning, !facts.hidesTurns { pastes.removeAll { !$0.counts(now: now) } }
      pastes.append(Paste(text: text, at: event.t, since: now, offset: Self.bytes(event, "transcript_bytes")))
    case "delivered", "delivery_unknown":
      if let index = pastes.lastIndex(where: { $0.text == text }) {
        pastes[index].since = now
        pastes[index].ended = true
      }
    case "requeued":
      if let index = pastes.lastIndex(where: { $0.text == text }) { pastes.remove(at: index) }
    case "UserPromptSubmit" where !event.fromSubagent:
      // A payload without a prompt shows no text that claude submitted, so it confirms no paste.
      if let prompt = event.data["prompt"]?.string { confirm(prompt) }
    case Self.takenEvent:
      confirm(text, at: Int64(event.data["at"]?.int ?? 0), readTo: Self.bytes(event, "read_to") ?? 0)
    default:
      break
    }
  }

  /// Removes the oldest paste that claude submitted as `prompt`, and the ones before it. A prompt that no paste typed
  /// removes none. A paste types its text unchanged, so a prompt with `/plan ` or white space before that text is
  /// another prompt. No prompt confirms a paste with images, because claude shows `[Image #n]` where the paste's text
  /// holds a path.
  private mutating func confirm(_ prompt: String) {
    removeThrough { InboxRequest.isPrompt(prompt, ofPaste: $0.text) }
  }

  /// Removes the paste that a read of the rollout confirmed, and the ones before it. The read gave every user message
  /// before `end` to a paste or to none, so each paste that is left needs a message past `end`.
  private mutating func confirm(_ text: String, at: Int64, readTo end: UInt64) {
    guard removeThrough({ $0.text == text && $0.at == at }) else { return }
    for index in pastes.indices {
      pastes[index].offset = max(pastes[index].offset ?? 0, end)
    }
  }

  /// The newest paste that the rollout's user messages confirm, or nil. `messages` are in the rollout's order, and
  /// `typed` gives the text that a paste typed. Codex takes messages in order, so each message goes to the oldest
  /// paste that can have typed it, among the ones after the paste that the message before it went to.
  public func newestTaken(by messages: [CodexRollout.UserMessage], typed: (String) -> String) -> Paste? {
    let texts = pastes.map { typed($0.text).trimmingCharacters(in: .whitespacesAndNewlines) }
    var rest = pastes.startIndex
    var taken: Paste?
    for message in messages {
      guard let index = pastes[rest...].indices.first(where: { pastes[$0].typed(message, as: texts[$0]) })
      else { continue }
      taken = pastes[index]
      rest = index + 1
    }
    return taken
  }

  /// Removes the oldest paste that matches, and the ones before it, because an agent submits messages in order. It
  /// returns whether one matched.
  @discardableResult
  private mutating func removeThrough(_ matches: (Paste) -> Bool) -> Bool {
    guard let index = pastes.firstIndex(where: matches) else { return false }
    pastes.removeSubrange(...index)
    return true
  }
}
