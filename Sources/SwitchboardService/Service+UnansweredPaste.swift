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
  /// Whether sbd has recorded no outcome for the message's last paste.
  var hasOpenPaste: Bool { unanswered?.requeued == false }
}

extension Service.Entry {
  var holdsOpenPaste: Bool { pending.contains(where: \.hasOpenPaste) }
}

/// After a paste that got no answer, sbd pastes the message again only once the prompt box shows empty, the host then
/// answers that Enter did not run, and the log holds no prompt with the message's text since that paste started. While
/// the host doesn't answer, sbd pastes nothing into the session.
extension Service {
  private enum PasteOutcome {
    /// The log holds the message's prompt.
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
  func checkOpenPaste(_ id: String, _ message: QueuedMessage) {
    guard let paste = message.unanswered else { return }
    pasteQueue.async { [self] in
      // Each `deliverPending` during a check queues another one.
      guard queue.sync(execute: { pendingIndex(id, paste).map { entries[id]!.pending[$0].hasOpenPaste } }) == true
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
          noteArrived(id, message, outcome, pastedAt: paste.pastedAt)
        }
        deliverPending(id, after: 0)
      }
    }
  }

  /// The message for a paste that `paste` is about to start, or nil when it must not start. The prompt box shows empty
  /// by now, so an answer that Enter did not run is final. It runs on the paste queue.
  func settledForPaste(_ id: String, _ message: QueuedMessage, pastedAt: Int64) -> QueuedMessage? {
    let others = queue.sync { () -> [QueuedMessage]? in
      guard let e = entries[id], e.holdsOpenPaste else { return entries[id]?.pending ?? [] }
      // A paste can outlast `inFlightMs`, and the next message is then already on this queue. `deliverPending` runs
      // the check of the open paste first, and that paste's message goes back to the front.
      requeue(id, message, after: 0)
      return nil
    }
    guard let others else { return nil }
    // This paste's mark replaces the mark of a message that waits behind it.
    for other in others {
      guard let paste = other.unanswered else { continue }
      let goesOn = resolve(id, other, paste) { outcome in
        if outcome == .unknown {
          requeue(id, message, after: 2)
          return false
        }
        guard let i = pendingIndex(id, paste) else { return true }
        if outcome == .notEntered {
          entries[id]?.pending[i].unanswered = nil
        } else {
          entries[id]?.pending.remove(at: i)
          noteArrived(id, other, outcome, pastedAt: paste.pastedAt)
        }
        return true
      }
      if !goesOn { return nil }
    }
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
        noteArrived(id, message, outcome, pastedAt: pastedAt)
        deliverPending(id, after: 0)
        return nil
      }
    }
  }

  /// Runs `body` with the paste's outcome on the state queue, in the same block that reads the log, so no prompt comes
  /// between them. It asks the host only when the log does not hold the message's prompt. It runs on the paste queue.
  private func resolve<T>(
    _ id: String, _ message: QueuedMessage, _ paste: UnansweredPaste, _ body: (PasteOutcome) -> T
  ) -> T {
    let site = queue.sync { submitted(id, message, paste) == true ? nil : try? site(of: id) }
    let entered = site.flatMap { entered(id, paste, at: $0) }
    return queue.sync {
      let submitted = submitted(id, message, paste)
      if submitted == true { return body(.submitted) }
      if entered == true { return body(.entered) }
      return body(entered == nil || submitted == nil ? .unknown : .notEntered)
    }
  }

  /// Whether the log holds a prompt with exactly the message's text since the paste started, or nil when the store
  /// can't tell. The transcript is no sign, because its search also finds a longer prompt that holds the text.
  private func submitted(_ id: String, _ message: QueuedMessage, _ paste: UnansweredPaste) -> Bool? {
    let prompts = try? store.events(since: paste.pasting.id, session: id, kinds: ["UserPromptSubmit"])
    return prompts?.contains {
      !$0.fromSubagent && $0.t >= paste.pasting.t
        && InboxRequest.isPrompt($0.data["prompt"]?.string ?? "", ofPaste: message.text)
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

  /// `pastedAt` names the `InFlight` that a prompt already in the log can no longer clear.
  private func noteArrived(_ id: String, _ message: QueuedMessage, _ outcome: PasteOutcome, pastedAt: Int64) {
    notePasted(id, message, pastedAt: pastedAt)
    if outcome == .submitted { endFlight(id, of: pastedAt) }
  }
}
