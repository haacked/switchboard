import SwitchboardCore

/// The text that the user typed or pasted into a stopped session's Claude pane, from the first key until sbd types it
/// into claude's prompt or the app discards it. Every event carries the time, so the struct reads no clock.
struct HeldInput: Equatable {
  enum Key: Equatable {
    /// Typed characters. A dead key is an empty text.
    case text(String)
    case paste(String)
    /// Shift+Return.
    case newline
    case delete
    /// Esc or Ctrl-C.
    case cancel
    case other
    case click
  }

  enum Event {
    case key(Key)
    case opened
    case openFailed(String)
    case reply(HeldText.Reply)
    /// sbd's error, or nil when the reply was lost, so sbd may have typed the text.
    case replyFailed(String?)
    case tick
  }

  enum Effect: Equatable {
    case send(text: String, launch: Int64?, expires: Int64)
    /// Types the keys that arrived after the request whose text sbd typed.
    case replay([Key])
    case notice(String)
  }

  private enum Phase: Equatable {
    case opening
    case waiting(next: Int64)
    /// A request is in flight. `sentText` is false when its text was empty.
    case asking(sentText: Bool)
    /// The user or the deadline ended the hold while a request was in flight, and sbd can already be typing.
    /// `notice` is what the user reads when sbd typed nothing.
    case cancelling(notice: String, sentText: Bool)
    /// The text was discarded, and the user can still be typing the rest of it.
    case quiet(until: Int64)
    case ended
  }

  static let deadlineMs: Int64 = 30_000
  static let retryMs: Int64 = 500
  static let lostReplyMs: Int64 = 5_000
  static let quietMs: Int64 = 1_000
  static let deletableLength = 200

  /// The text that the prompt gets, as the user has edited it so far.
  private(set) var text = ""
  private var phase = Phase.opening
  /// The keys since the request in flight, in order.
  private var tail: [Key] = []
  private var launch: Int64?
  private var expires: Int64 = 0

  /// Whether the pane's keys and pastes belong to the hold. No byte of them may reach the terminal then.
  var captures: Bool { phase != .ended }

  /// Whether the hold waits for `open` to answer.
  var isOpening: Bool { phase == .opening }

  var isCancelling: Bool { if case .cancelling = phase { true } else { false } }

  /// Whether the text was discarded and the hold only swallows the rest of what the user types.
  var isQuiet: Bool { if case .quiet = phase { true } else { false } }

  var awaitsReply: Bool {
    switch phase {
    case .asking, .cancelling: true
    case .opening, .waiting, .quiet, .ended: false
    }
  }

  /// `composing` says whether the pane shows text that an input method has not committed. Nothing is sent then,
  /// because the commit belongs to the same text.
  mutating func handle(_ event: Event, now: Int64, composing: Bool = false) -> [Effect] {
    // An event after the deadline reads the same before and after the deadline's tick.
    expireRequest(now: now)
    let effects: [Effect] =
      switch event {
      case .key(let key): take(key, now: now)
      case .opened: opened(now: now)
      case .openFailed(let reason):
        isOpening
          ? discard("Your text was discarded because claude didn't start: \(Wait.sentence(reason))", now: now) : []
      case .reply(let reply): replied(reply, now: now, composing: composing)
      case .replyFailed(let reason): replyFailed(reason, now: now)
      case .tick: []
      }
    return effects + advance(now: now, composing: composing)
  }

  private mutating func take(_ key: Key, now: Int64) -> [Effect] {
    switch phase {
    case .quiet: phase = key == .click ? .ended : .quiet(until: now + Self.quietMs)
    case .cancelling, .ended: break
    case .opening, .waiting: return edit(key, now: now)
    case .asking(let sentText):
      if key == .cancel {
        phase = .cancelling(notice: Self.discarded, sentText: sentText)
      } else {
        return edit(key, now: now)
      }
    }
    return []
  }

  private mutating func edit(_ key: Key, now: Int64) -> [Effect] {
    switch key {
    case .text(let more):
      let more = HeldText.cleaned(more)
      guard !more.isEmpty else { return [] }
      text += more
      if case .text(let last) = tail.last {
        tail[tail.count - 1] = .text(last + more)
      } else {
        keepInTail(.text(more))
      }
    case .paste(let more):
      let more = HeldText.cleaned(more)
      guard !more.isEmpty else { return [] }
      text += more
      keepInTail(.paste(more))
    case .newline:
      text += "\n"
      keepInTail(.newline)
    case .delete:
      if case .asking = phase {
        deleteInFlight()
      } else if !text.isEmpty {
        text.removeLast()
      }
    case .cancel: return discard(Self.discarded, now: now)
    case .other, .click: break
    }
    return []
  }

  private mutating func keepInTail(_ key: Key) {
    if case .asking = phase { tail.append(key) }
  }

  /// Removes the last character that arrived since the request, or else one of the text that the request sent. Claude
  /// Code can show a long paste as one item, and a Delete then removes all of it. A Delete therefore does nothing to
  /// a sent text that is long or has more than one line.
  private mutating func deleteInFlight() {
    switch tail.last {
    case .text, .paste, .newline:
      // The character can span several keys, such as a typed letter and a pasted combining mark. A mark in the tail
      // can also join the sent character before it, which must stay, so this removes scalars only from the tail.
      var left = text.last?.unicodeScalars.count ?? 0
      while left > 0 {
        let arrived: String
        switch tail.last {
        case .text(let last), .paste(let last): arrived = last
        case .newline: arrived = "\n"
        case .delete, .cancel, .other, .click, nil: return
        }
        let removed = min(left, arrived.unicodeScalars.count)
        text.unicodeScalars.removeLast(removed)
        tail.removeLast()
        let kept = String(String.UnicodeScalarView(arrived.unicodeScalars.dropLast(removed)))
        if !kept.isEmpty { tail.append(.text(kept)) }
        left -= removed
      }
    case .delete, .cancel, .other, .click, nil:
      guard !text.isEmpty, text.count <= Self.deletableLength, !text.contains(where: \.isNewline) else { return }
      text.removeLast()
      tail.append(.delete)
    }
  }

  private mutating func opened(now: Int64) -> [Effect] {
    guard isOpening else { return [] }
    expires = now + Self.deadlineMs
    phase = .waiting(next: now)
    return []
  }

  private mutating func replied(_ reply: HeldText.Reply, now: Int64, composing: Bool) -> [Effect] {
    switch (phase, reply.outcome) {
    case (.asking(sentText: false), .typed) where !tail.isEmpty || composing:
      // The box is still empty, and only sbd's paste makes a queued message wait behind new text. So the text that
      // followed the empty request goes in a request of its own and never through the terminal. Text that the user
      // still composes is such text.
      tail = []
      launch = reply.launch ?? launch
      phase = .waiting(next: now)
      return []
    case (.asking, .typed):
      let keys = tail
      clear(.ended)
      return keys.isEmpty ? [] : [.replay(keys)]
    case (.asking, .wait):
      launch = reply.launch ?? launch
      tail = []
      phase = .waiting(next: now + Self.retryMs)
      return []
    case (.asking, .refused):
      let reason = reply.reason ?? "sbd refused it"
      return discard("Your text was discarded: \(Wait.sentence(reason))", now: now)
    case (.cancelling(_, sentText: true), .typed):
      return discard("The text is already in the prompt.\(tailDiscarded)", now: now)
    case (.cancelling(let notice, _), _): return discard(notice, now: now)
    case (.opening, _), (.waiting, _), (.quiet, _), (.ended, _): return []
    }
  }

  private mutating func replyFailed(_ reason: String?, now: Int64) -> [Effect] {
    guard awaitsReply else { return [] }
    guard let reason else { return lostReply(now: now) }
    return discard("Typing the text failed: \(Wait.sentence(reason))\(tailDiscarded)", now: now)
  }

  private mutating func lostReply(now: Int64) -> [Effect] {
    discard("sbd didn't answer, so the text may be in the prompt.\(tailDiscarded)", now: now)
  }

  private mutating func advance(now: Int64, composing: Bool) -> [Effect] {
    switch phase {
    case .waiting where now >= expires: return discard(Self.tooLate, now: now)
    case .waiting(let next) where now >= next && !composing:
      phase = .asking(sentText: !text.isEmpty)
      return [.send(text: text, launch: launch, expires: expires)]
    case .cancelling where now >= expires + Self.lostReplyMs: return lostReply(now: now)
    case .quiet(let until) where now >= until: clear(.ended)
    case .opening, .waiting, .asking, .cancelling, .quiet, .ended: break
    }
    return []
  }

  /// Ends the hold at the deadline while a request is in flight. sbd can already be typing, so the reply decides
  /// what the user reads.
  private mutating func expireRequest(now: Int64) {
    if case .asking(let sentText) = phase, now >= expires {
      phase = .cancelling(notice: Self.tooLate, sentText: sentText)
    }
  }

  private mutating func discard(_ notice: String, now: Int64) -> [Effect] {
    clear(.quiet(until: now + Self.quietMs))
    return [.notice(notice)]
  }

  private mutating func clear(_ next: Phase) {
    text = ""
    tail = []
    phase = next
  }

  private static let discarded = "Your text was discarded."
  private static let tooLate =
    "Your text was discarded: claude's prompt didn't show within \(deadlineMs / 1000) seconds."

  private var tailDiscarded: String { tail.isEmpty ? "" : " What you typed after it was discarded." }
}
