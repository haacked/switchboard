import SwitchboardCore

/// The text that the user typed or pasted into a stopped session's Claude pane, from the first key until claude is
/// known to read the pane's keys itself, or the hold gives up the text. Only sbd types it into claude's prompt. Every
/// event carries the time, so the struct reads no clock.
///
/// The user can't be expected to type the text again, so only their own Esc discards it, and only what came before that
/// Esc. Any other end hands the text back to be kept. The app can miss that a start queued, so what it knows of the
/// queue must not decide this.
struct HeldInput: Equatable {
  enum Key: Equatable {
    /// Typed characters. A dead key is an empty text.
    case text(String)
    case paste(String)
    /// Shift+Return in a hold. In a running pane, Return or keypad Enter with any modifier but ⌘.
    case newline
    case delete
    /// Esc or Ctrl-C.
    case cancel
    case other
    case click

    /// Does to `text` what the key does to a prompt. A Delete leaves the first `kept` characters.
    func edit(_ text: inout String, keeping kept: Int = 0) {
      switch self {
      case .text(let more), .paste(let more): text += HeldText.cleaned(more)
      case .newline: text += "\n"
      case .delete: if text.count > kept { text.removeLast() }
      case .cancel, .other, .click: break
      }
    }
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
    /// dialog in claude's terminal. `queued` is when claude's start queued, if it waits behind the live cap. `launch`
    /// is the session's last launch, or nil from an sbd that doesn't send it.
    case listed(live: Bool, dialog: Bool, queued: Int64?, launch: Int64?)
    /// The user dismissed the card or the notice of a hold.
    case dismissed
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
    /// The user discarded the hold's text. What they add to the hold from now on is new.
    case discarded
    /// Ends the text that the user composes without a commit, because they discarded it.
    case dropComposed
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
    /// The user ended the hold. It lasts while a request is in flight, because sbd can already be typing.
    case cancelling(Cancel)
    /// The prompt holds all of the text, and no list has shown yet that claude reads the keys. A list can be older
    /// than the reply, so the hold still takes the keys. `until` is when the hold ends without such a list.
    /// `composed` says that the user composed text since the hold last asked for a list. A list can be older than
    /// the end of that composition, so the hold asks again.
    case settled(until: Int64, composed: Bool = false)
    /// The hold gave up the text, and the user can still be typing the rest of it. It ends once the user pauses or
    /// releases it, and never before a new list. An older one can show a claude that has stopped since, and the pane
    /// would lose the next key.
    case quiet(Quiet)
    case ended
  }

  private struct Cancel: Equatable {
    /// What the prompt holds once sbd has typed the request in flight.
    var becomes: String
    /// Whether the user discarded text that they were still composing.
    var composed: Bool
    var rest = Rest(reason: HeldInput.afterDiscard, followsDiscard: true)
  }

  private struct Quiet: Equatable {
    var until: Int64
    var rest: Rest
    /// Whether a list that the app asked for since the hold went quiet has arrived.
    var listed = false
    /// Whether the user dismissed what the hold showed or clicked in the terminal, so the hold needs no pause.
    var released = false
  }

  /// How the hold hands back the text that the user types after it gave up or discarded its own.
  private struct Rest: Equatable {
    var reason: String
    /// Whether `reason` says that the text came right after a discard, which stops being so once the user pauses.
    var followsDiscard = false
    /// Whether the text goes on from text that the hold handed back before.
    var continues = false

    mutating func keep(_ text: String) -> Effect {
      defer { continues = true }
      return .keep(text: text, reason: reason, continues: continues)
    }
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

  /// Whether the hold gave up its text, and keeps the rest of what the user types.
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
    if case .listed(_, _, let queued, _) = event, isQueued, queued != queuedStart { wait(now: now) }
    let effects: [Effect] =
      switch event {
      case .key(let key): take(key, now: now, composing: composing)
      case .opened(let queued): opened(queued: queued, now: now)
      case .openFailed(let reason):
        isOpening ? untyped("claude didn't start: \(Wait.sentence(reason))", now: now) : []
      case .reply(let reply): replied(reply, now: now)
      case .replyFailed(let reason): replyFailed(reason, now: now)
      case .listed(let live, let dialog, _, let launch):
        listed(live: live, dialog: dialog, launch: launch, now: now, composing: composing)
      case .dismissed: release()
      case .tick: []
      }
    // The pane drops the composition only after this returns.
    return effects + advance(now: now, composing: composing && !effects.contains(.dropComposed))
  }

  private mutating func take(_ key: Key, now: Int64, composing: Bool) -> [Effect] {
    switch phase {
    case .quiet where key == .click: return release()
    case .quiet(var quiet):
      quiet.until = now + Self.quietMs
      phase = .quiet(quiet)
      return keepRest(key)
    case .cancelling: return keepRest(key)
    case .ended: break
    case .opening, .queued, .waiting, .asking, .settled:
      // The prompt holds all of the text, so Esc discards nothing, and the key can't reach claude yet.
      if isSettled, key == .cancel || key == .other { return [.notice(Self.keyDidNothing)] }
      if key == .cancel { return cancel(now: now, composing: composing) }
      edit(key)
    }
    return []
  }

  /// Discards the text, and what the user composes at its end. With a request in flight, the notice waits for the
  /// answer.
  private mutating func cancel(now: Int64, composing: Bool) -> [Effect] {
    if case .asking(let becomes) = phase {
      phase = .cancelling(Cancel(becomes: becomes, composed: composing))
      return [.discarded, .dropComposed]
    }
    let cancel = Cancel(becomes: typed, composed: composing)
    return [.discarded, .dropComposed] + discard(cancel, Self.discarded, earlierStays: true, now: now)
  }

  /// A Delete never shortens the fixed part of the prompt. A batch in flight counts as typed.
  private mutating func edit(_ key: Key) {
    var limit = fixed
    if key == .delete, case .asking(let becomes) = phase { limit = fixedLength(after: becomes) }
    key.edit(&text, keeping: limit)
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
    switch (phase, reply.outcome) {
    case (.asking, .wait) where reply.queued != nil:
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
    case (.cancelling(let cancel), .typed):
      typed = cancel.becomes
      // sbd typed just now, so the prompt holds what it typed.
      return change == nil && !typed.isEmpty
        ? end(cancel, "The text is already in the prompt.", now: now)
        : discard(cancel, Self.discarded, earlierStays: true, now: now)
    case (.cancelling(let cancel), _): return discard(cancel, Self.discarded, now: now)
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
  private mutating func listed(
    live: Bool, dialog: Bool, launch listedLaunch: Int64?, now: Int64, composing: Bool
  ) -> [Effect] {
    if case .quiet(var quiet) = phase {
      quiet.listed = true
      phase = .quiet(quiet)
    }
    guard !composing else { return [] }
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
    // sbd typed into the prompt of `launch`, so the prompt or the dialog of another launch never got the text.
    if !typed.isEmpty, let launch, let listedLaunch, listedLaunch != launch {
      return keepTyped("claude started again", dialog: dialog, now: now)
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
      return keepTyped("claude stopped", dialog: false, now: now)
    }
    return []
  }

  /// Hands back the text of a prompt that is gone. The hold goes quiet for a dialog, and otherwise ends.
  private mutating func keepTyped(_ cause: String, dialog: Bool, now: Int64) -> [Effect] {
    let text = text
    goQuiet(keeping: "\(cause) after your text reached its prompt, so the text may be lost.", now: now)
    let kept = keepRest(.text(text))
    if !dialog { clear(.ended) }
    return kept
  }

  private mutating func release() -> [Effect] {
    guard case .quiet(var quiet) = phase else { return [] }
    quiet.released = true
    phase = .quiet(quiet)
    return []
  }

  /// Ends a quiet hold whose user paused or released it. Without a new list the hold goes on. Text that comes long
  /// after a discard then gets the reason that still applies.
  private mutating func endQuiet(_ quiet: Quiet) {
    guard !quiet.listed else { return clear(.ended) }
    var quiet = quiet
    if quiet.rest.followsDiscard { quiet.rest = Rest(reason: Self.notListed, continues: quiet.rest.continues) }
    phase = .quiet(quiet)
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
    case .settled where !typed.isEmpty: break
    case .settled(let until, _) where now >= until: clear(.ended)
    case .asking, .cancelling:
      guard now >= expires + Self.lostReplyMs else { break }
      return lostReply(now: now)
    case .quiet(var quiet) where composing:
      quiet.until = now + Self.quietMs
      phase = .quiet(quiet)
    case .quiet(let quiet) where quiet.released || now >= quiet.until: endQuiet(quiet)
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

  /// Ends the hold because sbd did not type the text. `cause` is a sentence.
  private mutating func untyped(_ cause: String, now: Int64) -> [Effect] {
    giveUp("\(Self.untyped) \(cause)", now: now)
  }

  /// Ends the hold for a reason that the user did not choose, and hands the text back. The text of a hold that the
  /// user already cancelled is discarded.
  private mutating func giveUp(_ notice: String, now: Int64) -> [Effect] {
    if case .cancelling(let cancel) = phase { return discard(cancel, notice, now: now) }
    let reason = notice + (typed.isEmpty ? "" : " claude's prompt may already hold some of it.")
    let text = text
    goQuiet(keeping: reason, now: now)
    return text.isEmpty ? [.notice(reason)] : keepRest(.text(text))
  }

  /// Ends the hold's own text, and keeps the rest of what the user types until they pause.
  private mutating func goQuiet(keeping reason: String, now: Int64) {
    clear(.quiet(Quiet(until: now + Self.quietMs, rest: Rest(reason: reason))))
  }

  /// Hands back the text that the key types after the hold gave up or discarded its own. Esc or Ctrl-C then discards
  /// only what the user composes.
  private mutating func keepRest(_ key: Key) -> [Effect] {
    let more: String
    switch key {
    case .text(let text), .paste(let text): more = HeldText.cleaned(text)
    case .newline: more = "\n"
    case .cancel: return [.dropComposed]
    case .delete, .other, .click: return []
    }
    guard !more.isEmpty else { return [] }
    switch phase {
    case .quiet(var quiet):
      defer { phase = .quiet(quiet) }
      return [quiet.rest.keep(more)]
    case .cancelling(var cancel):
      defer { phase = .cancelling(cancel) }
      return [cancel.rest.keep(more)]
    case .opening, .queued, .waiting, .asking, .settled, .ended: return []
    }
  }

  /// Discards what the prompt does not hold, in a hold that the user cancelled.
  /// `earlierStays` says that nothing happened to claude's prompt. After a refusal, an error, a lost reply, or the
  /// deadline, claude can have stopped or started again, and the part that sbd typed earlier can be gone.
  private mutating func discard(
    _ cancel: Cancel, _ notice: String, earlierStays: Bool = false, now: Int64
  ) -> [Effect] {
    let earlier = earlierStays ? "is still in the prompt." : "may be in the prompt or lost."
    return end(cancel, notice + (typed.isEmpty ? "" : " The part that sbd typed earlier \(earlier)"), now: now)
  }

  /// Ends a hold that the user cancelled. The quiet second follows, so that what they still type answers no dialog.
  private mutating func end(_ cancel: Cancel, _ notice: String, now: Int64) -> [Effect] {
    clear(.quiet(Quiet(until: now + Self.quietMs, rest: cancel.rest)))
    return [.notice(cancel.composed ? "\(notice) \(Self.composedDiscarded)" : notice)]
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
  private static let afterDiscard = "You typed this right after you discarded your text, so the app kept it."
  private static let notListed = "The app had not seen yet whether claude runs, so it kept this text."
  private static let untyped = "sbd didn't type your text:"
  private static let noPrompt = "claude's prompt didn't show within \(deadlineMs / 1000) seconds."
}
