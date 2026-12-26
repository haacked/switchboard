import SwitchboardCore

/// The text that the user typed or pasted into a stopped session's Claude pane, from the first key until claude is
/// known to read the pane's keys itself, or the app discards the text. Only sbd types it into claude's prompt. Every
/// event carries the time, so the struct reads no clock.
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
    /// A list of sessions that the app asked sbd for after sbd's last reply. `dialog` says that the list shows a
    /// dialog in claude's terminal.
    case listed(live: Bool, dialog: Bool)
    case tick
  }

  /// One `type-held` request, which makes the prompt's text more like the user's.
  struct Request: Equatable {
    enum Change: Equatable {
      /// Text to add at the end of the prompt.
      case text(String)
      /// How many characters to delete from the end of the prompt.
      case deletes(Int)
    }

    var change: Change
    var launch: Int64?
    /// The pane that an earlier request of the hold typed into. A prompt that the user emptied again still names it,
    /// because a message that arrived meanwhile waits for the hold.
    var pane: String?
    var expires: Int64
  }

  enum Effect: Equatable {
    case send(Request)
    case notice(String)
    /// Tells the user that a key did nothing. The hold, its text, and the text that the user composes stay.
    case hint(String)
    /// Asks sbd for the list of sessions. The list says whether claude reads the pane's keys now. Only a list that
    /// the app asks for from now on says so.
    case refresh
  }

  private enum Phase: Equatable {
    case opening
    case waiting(next: Int64)
    /// A request is in flight. `becomes` is what the prompt holds once sbd has typed it.
    case asking(becomes: String)
    /// The user or the deadline ended the hold while a request was in flight, and sbd can already be typing.
    /// `notice` is what the user reads when sbd typed nothing.
    case cancelling(notice: String, becomes: String)
    /// The prompt holds all of the text, and no list has shown yet that claude reads the keys. A list can be older
    /// than the reply, so the hold still takes the keys. `until` is when the hold ends without such a list.
    /// `composed` says that the user composed text since the hold last asked for a list. A list can be older than
    /// the end of that composition, so the hold asks again.
    case settled(until: Int64, composed: Bool = false)
    /// The text was discarded, and the user can still be typing the rest of it.
    case quiet(until: Int64)
    case ended
  }

  static let deadlineMs: Int64 = 30_000
  static let retryMs: Int64 = 500
  static let lostReplyMs: Int64 = 5_000
  static let quietMs: Int64 = 1_000
  static let settledMs: Int64 = 5_000

  /// The text that the user wants in the prompt, as edited so far.
  private(set) var text = ""
  /// The text that sbd has typed into the prompt.
  private(set) var typed = ""
  private var phase = Phase.opening
  private var launch: Int64?
  private var pane: String?
  private var expires: Int64 = 0
  /// How many characters at the start of the typed text a Delete may not reach. Claude Code can show a long paste
  /// as one item, and a Delete then removes all of it. So the prompt is fixed up to the end of each batch that is
  /// long or has more than one line.
  private var fixed = 0

  /// Whether the pane's keys and pastes belong to the hold. No byte of them may reach the terminal then.
  var captures: Bool { phase != .ended }

  /// Whether the hold waits for `open` to answer.
  var isOpening: Bool { phase == .opening }

  var isCancelling: Bool { if case .cancelling = phase { true } else { false } }

  /// Whether the text was discarded and the hold only swallows the rest of what the user types.
  var isQuiet: Bool { if case .quiet = phase { true } else { false } }

  /// Whether the prompt holds all of the text and the hold only waits to learn that claude reads the keys.
  var isSettled: Bool { if case .settled = phase { change == nil } else { false } }

  var awaitsReply: Bool {
    switch phase {
    case .asking, .cancelling: true
    case .opening, .waiting, .settled, .quiet, .ended: false
    }
  }

  /// The part of the text that the prompt does not hold yet.
  var unsent: String { String(text.dropFirst(sharedCharacters)) }

  /// How many whole characters the text and the typed text start with alike. A combining mark that the user added to
  /// a typed character makes a different character, which is why this compares scalars.
  private var sharedCharacters: Int {
    zip(typed, text).prefix { $0.unicodeScalars.elementsEqual($1.unicodeScalars) }.count
  }

  /// What sbd must type next, or nil when the prompt holds the text. sbd can only add at the end, so text that no
  /// longer starts with the typed text first loses the characters that differ.
  private var change: Request.Change? {
    let (wanted, has) = (text.unicodeScalars, typed.unicodeScalars)
    if wanted.starts(with: has) {
      return wanted.count == has.count ? nil : .text(String(String.UnicodeScalarView(wanted.dropFirst(has.count))))
    }
    // The next request deletes the rest.
    return .deletes(min(typed.count - sharedCharacters, HeldText.maxDeletes))
  }

  /// The fixed part of the prompt once sbd has typed the request that makes it `becomes`.
  private func fixedLength(after becomes: String) -> Int {
    let (longer, has) = (becomes.unicodeScalars, typed.unicodeScalars)
    guard longer.starts(with: has) else { return fixed }
    let batch = String(String.UnicodeScalarView(longer.dropFirst(has.count)))
    return batch.count > HeldText.maxDeletes || batch.contains(where: \.isNewline) ? becomes.count : fixed
  }

  /// `composing` says whether the pane shows text that an input method has not committed. Nothing is sent then,
  /// because the commit belongs to the same text, and the hold does not end.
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
      case .reply(let reply): replied(reply, now: now)
      case .replyFailed(let reason): replyFailed(reason, now: now)
      case .listed(let live, let dialog): composing ? [] : listed(live: live, dialog: dialog, now: now)
      case .tick: []
      }
    // The pane drops the text that an input method composes with every notice. That text was in no request.
    return (effects + advance(now: now, composing: composing)).map { effect in
      if composing, case .notice(let text) = effect { .notice("\(text) \(Self.composedDiscarded)") } else { effect }
    }
  }

  private mutating func take(_ key: Key, now: Int64) -> [Effect] {
    switch phase {
    case .quiet: phase = key == .click ? .ended : .quiet(until: now + Self.quietMs)
    case .cancelling, .ended: break
    case .asking(let becomes) where key == .cancel: phase = .cancelling(notice: Self.discarded, becomes: becomes)
    case .opening, .waiting, .asking, .settled:
      // The prompt holds all of the text, so Esc discards nothing, and the key can't reach claude yet.
      if isSettled, key == .cancel || key == .other { return [.hint(Self.keyDidNothing)] }
      if key == .cancel { return discard(Self.discarded, earlierStays: true, now: now) }
      edit(key)
    }
    return []
  }

  private mutating func edit(_ key: Key) {
    switch key {
    case .text(let more), .paste(let more): text += HeldText.cleaned(more)
    case .newline: text += "\n"
    case .delete: delete()
    case .cancel, .other, .click: break
    }
  }

  /// Removes the last character, unless that would shorten the fixed part of the prompt. A batch in flight counts
  /// as typed.
  private mutating func delete() {
    var limit = fixed
    if case .asking(let becomes) = phase { limit = fixedLength(after: becomes) }
    if text.count > limit { text.removeLast() }
  }

  private mutating func opened(now: Int64) -> [Effect] {
    guard isOpening else { return [] }
    expires = now + Self.deadlineMs
    phase = .waiting(next: now)
    return []
  }

  private mutating func replied(_ reply: HeldText.Reply, now: Int64) -> [Effect] {
    switch (phase, reply.outcome) {
    case (.asking(let becomes), .typed):
      fixed = fixedLength(after: becomes)
      typed = becomes
      launch = reply.launch ?? launch
      pane = reply.pane ?? pane
      phase = .settled(until: now + Self.settledMs)
      return change == nil ? [.refresh] : []
    case (.asking, .wait):
      launch = reply.launch ?? launch
      phase = .waiting(next: now + Self.retryMs)
      return []
    case (.asking, .refused):
      let reason = reply.reason ?? "sbd refused it"
      return discard("Your text was discarded: \(Wait.sentence(reason))", now: now)
    case (.cancelling(let notice, let becomes), .typed):
      typed = becomes
      // sbd typed just now, so the prompt holds what it typed.
      return change == nil && !typed.isEmpty
        ? end("The text is already in the prompt.", now: now) : discard(notice, earlierStays: true, now: now)
    case (.cancelling(let notice, _), _): return discard(notice, now: now)
    case (.opening, _), (.waiting, _), (.settled, _), (.quiet, _), (.ended, _): return []
    }
  }

  private mutating func replyFailed(_ reason: String?, now: Int64) -> [Effect] {
    guard awaitsReply else { return [] }
    guard let reason else { return lostReply(now: now) }
    return discard("Typing the text failed: \(Wait.sentence(reason))", now: now)
  }

  private mutating func lostReply(now: Int64) -> [Effect] {
    discard("sbd didn't answer, so the text may be in the prompt.", now: now)
  }

  /// Ends a hold that has nothing more to type once a list says who reads the keys. A dialog would get the keys that
  /// the user still types, so the hold goes quiet for it. A hold that never typed anything keeps waiting for a claude
  /// that does not run yet.
  private mutating func listed(live: Bool, dialog: Bool, now: Int64) -> [Effect] {
    guard change == nil else { return [] }
    let settled: Bool
    switch phase {
    case .settled(_, let composed):
      guard !composed else { return [] }
      settled = true
    case .opening, .waiting:
      guard typed.isEmpty else { return [] }
      settled = false
    case .asking, .cancelling, .quiet, .ended: return []
    }
    if dialog {
      clear(.quiet(until: now + Self.quietMs))
    } else if live {
      clear(.ended)
    } else if settled {
      // A prompt that the user emptied again holds nothing to lose.
      let lost = !typed.isEmpty
      clear(.ended)
      return lost ? [.notice("claude stopped after your text reached its prompt, so the text may be lost.")] : []
    }
    return []
  }

  private mutating func advance(now: Int64, composing: Bool) -> [Effect] {
    switch phase {
    case .waiting where change == nil && typed.isEmpty:
      // Nothing was typed and nothing is left to type, so the deadline discards nothing. Text that the user still
      // composes gets a deadline of its own.
      guard now >= expires else { break }
      if composing { expires = now + Self.deadlineMs } else { clear(.ended) }
    case .waiting where change == nil:
      phase = .settled(until: now + Self.settledMs)
      return [.refresh]
    case .waiting where now >= expires: return discard(Self.tooLate, now: now)
    case .waiting(let next) where now >= next && !composing: return send(now: now)
    case .settled where composing: phase = .settled(until: now + Self.settledMs, composed: true)
    case .settled where change != nil:
      expires = now + Self.deadlineMs
      return send(now: now)
    case .settled(let until, true):
      phase = .settled(until: until)
      return [.refresh]
    case .settled(let until, _) where now >= until: clear(.ended)
    case .cancelling where now >= expires + Self.lostReplyMs: return lostReply(now: now)
    case .quiet(let until) where now >= until: clear(.ended)
    case .opening, .waiting, .asking, .settled, .cancelling, .quiet, .ended: break
    }
    return []
  }

  private mutating func send(now: Int64) -> [Effect] {
    guard let change else { return [] }
    switch change {
    case .text: phase = .asking(becomes: text)
    case .deletes(let count): phase = .asking(becomes: String(typed.dropLast(count)))
    }
    return [.send(Request(change: change, launch: launch, pane: pane, expires: expires))]
  }

  /// Ends the hold at the deadline while a request is in flight. sbd can already be typing, so the reply decides
  /// what the user reads.
  private mutating func expireRequest(now: Int64) {
    if case .asking(let becomes) = phase, now >= expires {
      phase = .cancelling(notice: Self.tooLate, becomes: becomes)
    }
  }

  /// Discards what the prompt does not hold. Every discard comes through here, so the quiet second follows each one.
  /// `earlierStays` says that nothing happened to claude's prompt. After a refusal, an error, a lost reply, or the
  /// deadline, claude can have stopped or started again, and the part that sbd typed earlier can be gone.
  private mutating func discard(_ notice: String, earlierStays: Bool = false, now: Int64) -> [Effect] {
    let earlier = earlierStays ? "is still in the prompt." : "may be in the prompt or lost."
    return end(notice + (typed.isEmpty ? "" : " The part that sbd typed earlier \(earlier)"), now: now)
  }

  private mutating func end(_ notice: String, now: Int64) -> [Effect] {
    clear(.quiet(until: now + Self.quietMs))
    return [.notice(notice)]
  }

  private mutating func clear(_ next: Phase) {
    text = ""
    typed = ""
    fixed = 0
    phase = next
  }

  static let keyDidNothing =
    "That key did nothing, because the app has not seen yet that claude runs. Press it again in a moment."
  private static let discarded = "Your text was discarded."
  static let composedDiscarded = "The text that you were still composing was discarded."
  private static let tooLate =
    "Your text was discarded: claude's prompt didn't show within \(deadlineMs / 1000) seconds."
}
