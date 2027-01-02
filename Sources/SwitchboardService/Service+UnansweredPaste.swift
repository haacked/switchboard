import Foundation
import SwitchboardCore

/// A paste into a session on a host whose tmux commands got no answer, so claude may have the message.
struct UnansweredPaste {
  var pasting: Event
  /// The `InFlight.sent` of the paste.
  var pastedAt: Int64
  /// Whether sbd recorded `requeued`, because the host answered that Enter had not run. The text can still be in the
  /// prompt box, where the user can submit it.
  var requeued = false

  /// What the paste saves in tmux when Enter runs. It differs for each paste.
  static func mark(_ pasting: Event) -> String { "\(pasting.id)-\(pasting.t)" }
}

extension Service.QueuedMessage {
  /// Whether sbd has recorded no outcome for the message's last paste, which has ended.
  var awaitsPasteOutcome: Bool { unanswered?.requeued == false }
}

extension Service.Entry {
  var awaitsPasteOutcome: Bool { pending.contains(where: \.awaitsPasteOutcome) }
}

/// After a paste that got no answer, sbd pastes the message again only once the prompt box shows empty, the host then
/// answers that Enter did not run, and the log since that paste started does not show that claude took the message.
/// While the host doesn't answer, sbd pastes nothing into the session.
extension Service {
  private enum PasteOutcome {
    /// The log shows that claude took the message.
    case submitted
    /// Enter ran.
    case entered
    case notEntered
    case unknown
  }

  /// Puts the message of a paste that got no answer back at the front of the queue. It records no event, so a restart
  /// of sbd settles the message as one whose paste may have reached claude. `inFlight` stays until the check.
  func noteUnansweredPaste(_ id: String, _ message: QueuedMessage, pasting: Event, pastedAt: Int64) {
    var message = message
    message.unanswered = UnansweredPaste(pasting: pasting, pastedAt: pastedAt)
    entries[id]?.pending.insert(message, at: 0)
    deliverPending(id, after: 1)
  }

  /// Finds out whether the message's last paste ran, and records `delivered` or `requeued`. The message stays in
  /// `pending` meanwhile. It runs on the state queue.
  func checkPasteOutcome(_ id: String, _ message: QueuedMessage) {
    guard let paste = message.unanswered else { return }
    work.async(on: pasteQueue) { [self] in
      // Each `deliverPending` during a check queues another one.
      guard queue.sync(execute: { pendingIndex(id, paste).map { entries[id]!.pending[$0].awaitsPasteOutcome } }) == true
      else { return }
      resolve(id, message, paste) { outcome in
        guard let i = pendingIndex(id, paste) else { return }
        if outcome == .unknown {
          deliverPending(id, after: 2)
          return
        }
        entries[id]?.pending.remove(at: i)
        if outcome == .notEntered {
          noteNotEntered(id, message, paste)
        } else {
          noteArrived(id, message, outcome, pastedAt: paste.pastedAt, ownPastes: 0)
        }
        deliverPending(id, after: 0)
      }
    }
  }

  /// The message for a paste that `paste` is about to start, or nil when it must not start. The prompt box shows empty
  /// by now, so an answer that Enter did not run is final. It also settles the other queued messages. It runs on the
  /// paste queue.
  func settledForPaste(_ id: String, _ message: QueuedMessage, pastedAt: Int64) -> QueuedMessage? {
    let others = queue.sync { () -> [QueuedMessage]? in
      guard let e = entries[id], e.awaitsPasteOutcome else { return entries[id]?.pending ?? [] }
      // A paste can outlast `inFlightMs`, and the next message is then already on this queue. `deliverPending` runs
      // the check of the earlier paste first, and that paste's message goes back to the front.
      requeue(id, message, after: 0)
      return nil
    }
    guard let others else { return nil }
    guard settleOthers(id, others, before: message) else { return nil }
    guard let paste = message.unanswered else { return message }
    return resolve(id, message, paste) { outcome in
      switch outcome {
      case .unknown:
        requeue(id, message, after: 2)
        return nil
      case .notEntered:
        var message = message
        message.unanswered = nil
        return message
      case .submitted, .entered:
        entries[id]?.heldText = nil
        notePromptBoxShown(id)
        noteArrived(id, message, outcome, pastedAt: pastedAt, ownPastes: 1)
        deliverPending(id, after: 0)
        return nil
      }
    }
  }

  /// Finds out whether the earlier paste of each other queued message ran, because the mark of `message`'s paste
  /// replaces theirs. It records `delivered` for a message that arrived and takes it from the queue. When the host
  /// does not answer, it puts `message` back and returns false. It runs on the paste queue.
  private func settleOthers(_ id: String, _ others: [QueuedMessage], before message: QueuedMessage) -> Bool {
    for other in others {
      guard let paste = other.unanswered else { continue }
      let answered = resolve(id, other, paste) { outcome in
        if outcome == .unknown {
          requeue(id, message, after: 2)
          return false
        }
        guard let i = pendingIndex(id, paste) else { return true }
        if outcome == .notEntered {
          entries[id]?.pending[i].unanswered = nil
        } else {
          entries[id]?.pending.remove(at: i)
          noteArrived(id, other, outcome, pastedAt: paste.pastedAt, ownPastes: 0)
        }
        return true
      }
      if !answered { return false }
    }
    return true
  }

  /// Runs `body` with the paste's outcome on the state queue, in the same block that reads the log, so no prompt comes
  /// between them. It asks the host only when the log does not show that claude took the message. It runs on the paste
  /// queue.
  private func resolve<T>(
    _ id: String, _ message: QueuedMessage, _ paste: UnansweredPaste, _ body: (PasteOutcome) -> T
  ) -> T {
    let site = queue.sync { self.submitted(id, message, paste) == true ? nil : try? self.site(of: id) }
    let entered = site.flatMap { self.entered(id, paste, at: $0) }
    return queue.sync {
      let submitted = self.submitted(id, message, paste)
      if submitted == true { return body(.submitted) }
      if entered == true { return body(.entered) }
      return body(entered == nil || submitted == nil ? .unknown : .notEntered)
    }
  }

  /// Whether the log holds a prompt with exactly the message's text since the paste started, or nil when the store
  /// can't tell. The transcript is no sign, because its search also finds a longer prompt that holds the text.
  /// Claude Code sends no prompt for `/clear`, so the SessionStart of a clear counts for that message. The one of
  /// `/compact` does not count, because Claude Code also compacts on its own.
  private func submitted(_ id: String, _ message: QueuedMessage, _ paste: UnansweredPaste) -> Bool? {
    let clears = SkillCommand.name(inPrompt: message.text) == "clear"
    let events = try? store.events(
      since: paste.pasting.id, session: id, kinds: ["UserPromptSubmit", "SessionStart", Event.lateHook])
    return events?.contains { event in
      guard !event.fromSubagent, event.ranAt >= paste.pasting.t else { return false }
      if event.kind == "SessionStart" { return clears && event.data["source"]?.string == "clear" }
      return InboxRequest.isPrompt(event.latePrompt ?? event.data["prompt"]?.string ?? "", ofPaste: message.text)
    }
  }

  /// Whether Enter of the paste ran, or nil when the host did not answer.
  private func entered(_ id: String, _ paste: UnansweredPaste, at site: any SessionSite) -> Bool? {
    guard let terminals = try? site.terminals() else { return nil }
    return try? site.confirmed("whether \(id) got a message") {
      try terminals.entered(paneName(id, .claude), mark: UnansweredPaste.mark(paste.pasting), on: $0)
    }
  }

  private func pendingIndex(_ id: String, _ paste: UnansweredPaste) -> Int? {
    entries[id]?.pending.firstIndex { $0.unanswered?.pasting.id == paste.pasting.id }
  }

  private func noteNotEntered(_ id: String, _ message: QueuedMessage, _ paste: UnansweredPaste) {
    var message = message
    message.unanswered?.requeued = true
    entries[id]?.pending.insert(message, at: 0)
    entries[id]?.pasteFailed = true
    endFlight(id, of: paste.pastedAt)
    record(id, "requeued", .object(message.eventData))
  }

  /// Clears `inFlight` when it still belongs to the paste that started at `pastedAt`.
  func endFlight(_ id: String, of pastedAt: Int64) {
    if entries[id]?.inFlight?.sent == pastedAt { entries[id]?.inFlight = nil }
  }

  /// When the log already shows that claude took the message, no later prompt clears the `InFlight` of `pastedAt`, so
  /// this clears it.
  private func noteArrived(
    _ id: String, _ message: QueuedMessage, _ outcome: PasteOutcome, pastedAt: Int64, ownPastes: Int
  ) {
    notePasted(id, message, pastedAt: pastedAt, ownPastes: ownPastes)
    if outcome == .submitted { endFlight(id, of: pastedAt) }
  }
}
