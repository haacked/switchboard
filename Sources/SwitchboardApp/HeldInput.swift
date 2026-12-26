import SwitchboardCore

/// The text that the user typed or pasted into a stopped session's Claude pane, from the first key until claude is
/// known to read the pane's keys itself, or the app discards the text. Only sbd types it into claude's prompt. Every
/// event carries the time, so the struct reads no clock.
///
/// A hold can wait for hours behind the live cap, and the user can't be expected to type that text again. So once a
/// hold has waited in the queue, only the user's Esc discards text. Any other end hands the text back to be kept.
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
    /// `open` answered. `queued` is when claude's start queued, if the answer shows that it waits behind the live cap.
    case opened(queued: Int64? = nil)
    case openFailed(String)
    case reply(HeldText.Reply)
    /// sbd's error, or nil when the reply was lost, so sbd may have typed the text.
    case replyFailed(String?)
    /// A list of sessions that the app asked sbd for after sbd's last reply. `dialog` says that the list shows a
    /// dialog in claude's terminal. `queued` is when claude's start queued, if it waits behind the live cap.
    case listed(live: Bool, dialog: Bool, queued: Int64?)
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
    /// The queued start that the text was held for, while no reply has named its launch.
    var fromQueue: Int64?
    var expires: Int64
  }

  enum Effect: Equatable {
    case send(Request)
    case notice(String)
    /// Hands back text that sbd did not type, for the user to copy, and says why. `continues` says that it goes on
    /// from the text that the hold handed back before.
    case keep(text: String, reason: String, continues: Bool)
    /// Tells the user something that changes neither the hold nor its text nor the text that the user composes.
    case hint(String)
    /// Asks sbd for the list of sessions. The list says whether claude reads the pane's keys now. Only a list that
    /// the app asks for from now on says so.
    case refresh
  }

  private enum Phase: Equatable {
    case opening
    /// claude's start waits behind the live cap. It lasts until a list no longer shows that start, with no deadline
    /// and no request.
    case queued
    case waiting(next: Int64)
    /// A request is in flight. `becomes` is what the prompt holds once sbd has typed it.
    case asking(becomes: String)
    /// The user or the deadline ended the hold while a request was in flight, and sbd can already be typing. `late`
    /// says that the deadline did.
    case cancelling(late: Bool, becomes: String)
    /// The prompt holds all of the text, and no list has shown yet that claude reads the keys. A list can be older
    /// than the reply, so the hold still takes the keys. `until` is when the hold ends without such a list.
    /// `composed` says that the user composed text since the hold last asked for a list. A list can be older than
    /// the end of that composition, so the hold asks again.
    case settled(until: Int64, composed: Bool = false)
    /// The hold gave up the text, and the user can still be typing the rest of it.
    case quiet(until: Int64, rest: Rest = .discarded)
    case ended
  }

  /// What happens to the text that the user types while the hold is quiet.
  private enum Rest: Equatable {
    case discarded
    case kept(reason: String, continues: Bool)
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
  private var phase: Phase
  private var launch: Int64?
  private var pane: String?
  private var expires: Int64 = 0
  /// How many characters at the start of the typed text a Delete may not reach. Claude Code can show a long paste
  /// as one item, and a Delete then removes all of it. So the prompt is fixed up to the end of each batch that is
  /// long or has more than one line.
  private var fixed = 0
  var waitedInQueue: Bool { queuedStart != nil }
  /// When the start that the hold waited for queued, which is how sbd names that start.
  private var queuedStart: Int64?

  /// `queued` is when claude's start queued, if it already waits behind the live cap. The hold then waits for no
  /// `open`.
  init(queued: Int64? = nil) {
    phase = queued == nil ? .opening : .queued
    queuedStart = queued
  }

  /// Whether the pane's keys and pastes belong to the hold. No byte of them may reach the terminal then.
  var captures: Bool { phase != .ended }

  /// Whether the hold waits for `open` to answer.
  var isOpening: Bool { phase == .opening }

  /// Whether the hold waits for a queued start. No tick changes anything then.
  var isQueued: Bool { phase == .queued }

  var isCancelling: Bool { if case .cancelling = phase { true } else { false } }

  /// Whether the hold gave up its text, and discards or keeps the rest of what the user types.
  var isQuiet: Bool { if case .quiet = phase { true } else { false } }

  /// Whether the prompt holds all of the text and the hold only waits to learn that claude reads the keys.
  var isSettled: Bool { if case .settled = phase { change == nil } else { false } }

  var awaitsReply: Bool {
    switch phase {
    case .asking, .cancelling: true
    case .opening, .queued, .waiting, .settled, .quiet, .ended: false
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
    // sbd refuses the text of a start that another one replaced, so the request that follows hands the text back.
    if case .listed(_, _, let queued) = event, isQueued, queued != queuedStart { wait(now: now) }
    // An event after the deadline reads the same before and after the deadline's tick.
    expireRequest(now: now)
    let effects: [Effect] =
      switch event {
      case .key(let key): take(key, now: now, composing: composing)
      case .opened(let queued): opened(queued: queued, now: now)
      case .openFailed(let reason):
        isOpening
          ? discard("Your text was discarded because claude didn't start: \(Wait.sentence(reason))", now: now) : []
      case .reply(let reply): replied(reply, now: now)
      case .replyFailed(let reason): replyFailed(reason, now: now)
      case .listed(let live, let dialog, _): composing ? [] : listed(live: live, dialog: dialog, now: now)
      case .tick: []
      }
    // The pane drops the text that an input method composes with every notice. That text was in no request. A hold
    // that keeps the rest gives a hint instead, because the user can cancel the composition and never commit.
    return (effects + advance(now: now, composing: composing)).map { effect in
      guard composing, case .notice(let text) = effect else { return effect }
      if case .quiet(_, .kept) = phase { return .hint(text) }
      return .notice("\(text) \(Self.composedDiscarded)")
    }
  }

  private mutating func take(_ key: Key, now: Int64, composing: Bool) -> [Effect] {
    switch phase {
    // Text that the user still composes is kept too, so only its end lets a click end the hold.
    case .quiet(_, let rest) where key != .click || (composing && rest != .discarded):
      phase = .quiet(until: now + Self.quietMs, rest: rest)
      return keepRest(key)
    case .quiet: phase = .ended
    // A late reply can still put the hold in the queue, so the text goes on until then.
    case .cancelling(true, let becomes):
      if key == .cancel { phase = .cancelling(late: false, becomes: becomes) } else { edit(key) }
    case .cancelling, .ended: break
    case .asking(let becomes) where key == .cancel: phase = .cancelling(late: false, becomes: becomes)
    case .opening, .queued, .waiting, .asking, .settled:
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
    switch phase {
    case .asking(let becomes), .cancelling(_, let becomes): limit = fixedLength(after: becomes)
    default: break
    }
    if text.count > limit { text.removeLast() }
  }

  private mutating func opened(queued: Int64?, now: Int64) -> [Effect] {
    guard isOpening else { return [] }
    if let queued { queue(since: queued) } else { wait(now: now) }
    return []
  }

  private mutating func queue(since: Int64) {
    phase = .queued
    queuedStart = since
  }

  /// Gives claude's prompt until the deadline to show, and lets the first request go at once.
  private mutating func wait(now: Int64) {
    expires = now + Self.deadlineMs
    phase = .waiting(next: now)
  }

  private mutating func replied(_ reply: HeldText.Reply, now: Int64) -> [Effect] {
    // The start can have queued and run before any list or `open` showed it. The deadline doesn't end a hold that
    // waited in the queue, so a hold that ended at it goes on.
    if awaitsReply, queuedStart == nil, let since = reply.queued {
      queuedStart = since
      if case .cancelling(late: true, let becomes) = phase { phase = .asking(becomes: becomes) }
    }
    switch (phase, reply.outcome) {
    case (.asking, .wait) where reply.queued != nil && reply.launch == nil:
      if let since = reply.queued { queue(since: since) }
      return []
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
      return untyped(Wait.sentence(reason), now: now)
    case (.cancelling(let late, let becomes), .typed):
      typed = becomes
      // sbd typed just now, so the prompt holds what it typed.
      return change == nil && !typed.isEmpty
        ? end("The text is already in the prompt.", now: now)
        : discard(late ? Self.tooLate : Self.discarded, earlierStays: true, now: now)
    case (.cancelling(let late, _), _): return discard(late ? Self.tooLate : Self.discarded, now: now)
    case (.opening, _), (.queued, _), (.waiting, _), (.settled, _), (.quiet, _), (.ended, _): return []
    }
  }

  private mutating func replyFailed(_ reason: String?, now: Int64) -> [Effect] {
    guard awaitsReply else { return [] }
    guard let reason else { return lostReply(now: now) }
    return giveUp("Typing the text failed: \(Wait.sentence(reason))", now: now)
  }

  private mutating func lostReply(now: Int64) -> [Effect] {
    giveUp("sbd didn't answer, so the text may be in the prompt.", now: now)
  }

  /// Ends a hold that has nothing more to type once a list says who reads the keys. A dialog would get the keys that
  /// the user still types, so the hold goes quiet for it. A hold that never typed anything keeps waiting for a claude
  /// that does not run yet.
  private mutating func listed(live: Bool, dialog: Bool, now: Int64) -> [Effect] {
    // `change` reads the whole text, and a queued hold gets a list each second for as long as the start waits.
    guard !isQueued, change == nil else { return [] }
    let settled: Bool
    switch phase {
    case .settled(_, let composed):
      guard !composed else { return [] }
      settled = true
    case .opening, .waiting:
      guard typed.isEmpty else { return [] }
      settled = false
    case .queued, .asking, .cancelling, .quiet, .ended: return []
    }
    if dialog {
      goQuiet(keeping: "\(Self.untyped) claude shows a dialog that you must answer first.", now: now)
    } else if live {
      clear(.ended)
    } else if settled {
      // A prompt that the user emptied again holds nothing to lose.
      guard !typed.isEmpty else {
        clear(.ended)
        return []
      }
      let (text, reason) = (text, "claude stopped after your text reached its prompt, so the text may be lost.")
      clear(.ended)
      return [waitedInQueue ? .keep(text: text, reason: reason, continues: false) : .notice(reason)]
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
    case .waiting where now >= expires: return untyped(Self.noPrompt, now: now)
    case .waiting(let next) where now >= next && !composing: return send(now: now)
    case .settled where composing: phase = .settled(until: now + Self.settledMs, composed: true)
    case .settled where change != nil:
      expires = now + Self.deadlineMs
      return send(now: now)
    case .settled(let until, true):
      phase = .settled(until: until)
      return [.refresh]
    // claude can have stopped, and only a list says so. The keys still go to sbd until then.
    case .settled where waitedInQueue && !typed.isEmpty: break
    case .settled(let until, _) where now >= until: clear(.ended)
    case .asking, .cancelling:
      guard now >= expires + Self.lostReplyMs else { break }
      return lostReply(now: now)
    case .quiet(_, let rest) where composing && rest != .discarded:
      phase = .quiet(until: now + Self.quietMs, rest: rest)
    case .quiet(let until, _) where now >= until: clear(.ended)
    case .opening, .queued, .waiting, .settled, .quiet, .ended: break
    }
    return []
  }

  private mutating func send(now: Int64) -> [Effect] {
    guard let change else { return [] }
    switch change {
    case .text: phase = .asking(becomes: text)
    case .deletes(let count): phase = .asking(becomes: String(typed.dropLast(count)))
    }
    let fromQueue = launch == nil ? queuedStart : nil
    return [.send(Request(change: change, launch: launch, pane: pane, fromQueue: fromQueue, expires: expires))]
  }

  /// Ends the hold at the deadline while a request is in flight. sbd can already be typing, so the reply decides
  /// what the user reads. A hold that waited in the queue keeps its text, so it goes on and takes the reply as any
  /// other.
  private mutating func expireRequest(now: Int64) {
    if case .asking(let becomes) = phase, now >= expires, !waitedInQueue {
      phase = .cancelling(late: true, becomes: becomes)
    }
  }

  /// Whether an end that the user did not choose hands the text back. Only Esc cancels a hold that waited.
  private var keepsText: Bool { waitedInQueue && !isCancelling }

  /// Ends the hold because sbd did not type the text. `cause` is a sentence.
  private mutating func untyped(_ cause: String, now: Int64) -> [Effect] {
    giveUp("\(keepsText ? Self.untyped : Self.discardedPrefix) \(cause)", now: now)
  }

  /// Ends the hold for a reason that the user did not choose. It hands the text back when the hold waited in the
  /// queue, and discards it otherwise.
  private mutating func giveUp(_ notice: String, now: Int64) -> [Effect] {
    guard keepsText else { return discard(notice, now: now) }
    let reason = notice + (typed.isEmpty ? "" : " claude's prompt may already hold some of it.")
    let text = text
    goQuiet(keeping: reason, now: now)
    return text.isEmpty ? [.notice(reason)] : keepRest(.text(text))
  }

  /// Ends the hold's own text, and swallows or keeps the rest of what the user types until they pause.
  private mutating func goQuiet(keeping reason: String, now: Int64) {
    clear(
      .quiet(until: now + Self.quietMs, rest: waitedInQueue ? .kept(reason: reason, continues: false) : .discarded))
  }

  /// Hands back the text that the key types in a quiet hold that keeps it.
  private mutating func keepRest(_ key: Key) -> [Effect] {
    guard case .quiet(let until, .kept(let reason, let continues)) = phase else { return [] }
    let more: String
    switch key {
    case .text(let text), .paste(let text): more = HeldText.cleaned(text)
    case .newline: more = "\n"
    case .delete, .cancel, .other, .click: return []
    }
    guard !more.isEmpty else { return [] }
    phase = .quiet(until: until, rest: .kept(reason: reason, continues: true))
    return [.keep(text: more, reason: reason, continues: continues)]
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
  private static let discardedPrefix = "Your text was discarded:"
  private static let untyped = "sbd didn't type your text:"
  private static let noPrompt = "claude's prompt didn't show within \(deadlineMs / 1000) seconds."
  private static let tooLate = "\(discardedPrefix) \(noPrompt)"
}
