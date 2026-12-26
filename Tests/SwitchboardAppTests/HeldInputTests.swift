import SwitchboardCore
import Testing

@testable import SwitchboardApp

/// Runs a `HeldInput` with a clock that the test moves, and records the effects that it answers with.
private struct Held {
  struct Send: Equatable {
    var text: String
    var launch: Int64?
    var expires: Int64
  }

  var input = HeldInput()
  var composing = false
  var now: Int64 = 1_000_000
  var sends: [Send] = []
  var replays: [[HeldInput.Key]] = []
  var notices: [String] = []

  /// A hold that `text` started, whose `open` has not answered.
  init(_ text: String = "ab") { key(.text(text)) }

  mutating func handle(_ event: HeldInput.Event) {
    for effect in input.handle(event, now: now, composing: composing) {
      switch effect {
      case .send(let text, let launch, let expires): sends.append(Send(text: text, launch: launch, expires: expires))
      case .replay(let keys): replays.append(keys)
      case .notice(let text): notices.append(text)
      }
    }
  }

  mutating func key(_ key: HeldInput.Key) { handle(.key(key)) }

  mutating func advance(_ ms: Int64) {
    now += ms
    handle(.tick)
  }

  mutating func advance(to time: Int64) { advance(time - now) }

  mutating func open() {
    handle(.opened)
    handle(.tick)
  }

  mutating func reply(_ outcome: HeldText.Outcome, launch: Int64? = nil, reason: String? = nil) {
    handle(.reply(HeldText.Reply(outcome: outcome, launch: launch, reason: reason)))
  }

  /// Moves the clock a minute on in steps, as the model's timer does.
  mutating func runAMinute() { for _ in 0..<240 { advance(250) } }
}

/// What the prompt holds after `keys` go to it while it holds `text`.
private func typing(_ keys: [HeldInput.Key], after text: String) -> String {
  keys.reduce(into: text) { text, key in
    switch key {
    case .text(let more), .paste(let more): text += more
    case .newline: text += "\n"
    case .delete: _ = text.popLast()
    case .cancel, .other, .click: Issue.record("\(key) types nothing")
    }
  }
}

@Suite struct HeldInputTests {
  static let deadline: Int64 = 30_000
  static let retry: Int64 = 500
  static let lostReply: Int64 = 5_000
  static let quiet: Int64 = 1_000
  static let reason = "claude shows a dialog"

  // MARK: Keys in each phase

  enum Phase: CaseIterable {
    case opening, waiting, asking

    fileprivate var held: Held {
      var held = Held("ab")
      if self == .opening { return held }
      held.open()
      if self == .waiting { held.reply(.wait, launch: 7) }
      return held
    }
  }

  static let edits: [Named<(key: HeldInput.Key, text: String)>] = [
    Named("text", (.text("c"), "abc")),
    Named("a dead key", (.text(""), "ab")),
    Named("a paste", (.paste("x\ny"), "abx\ny")),
    Named("Shift+Return", (.newline, "ab\n")),
    Named("Delete", (.delete, "a")),
    Named("Return or an arrow", (.other, "ab")),
    Named("a click", (.click, "ab")),
  ]

  @Test(arguments: Phase.allCases, edits)
  func aKeyChangesTheShownTextAndSendsNothing(phase: Phase, edit: Named<(key: HeldInput.Key, text: String)>) {
    var held = phase.held
    let before = held

    held.key(edit.value.key)

    #expect(held.input.text == edit.value.text)
    #expect(held.input.captures)
    #expect(held.sends == before.sends)
    #expect(held.replays.isEmpty)
    #expect(held.notices.isEmpty)
  }

  @Test(arguments: [Phase.opening, .waiting])
  func escWithNoRequestInFlightDiscardsAtOnce(_ phase: Phase) {
    var held = phase.held
    let sent = held.sends

    held.key(.cancel)

    #expect(held.notices.count == 1)
    #expect(held.notices.first?.lowercased().contains("discarded") == true)
    #expect(held.input.captures)
    held.runAMinute()
    #expect(held.sends == sent)
    #expect(held.replays.isEmpty)
  }

  /// `open` can answer after Esc discarded the text that waited for it.
  @Test func anOpenThatAnswersAfterEscSendsNothing() {
    var held = Held()
    held.key(.cancel)

    held.open()
    held.runAMinute()

    #expect(held.sends.isEmpty)
  }

  // MARK: Text

  @Test func deleteInAnEmptyTextKeepsTheHold() {
    var held = Held("a")

    held.key(.delete)
    held.key(.delete)

    #expect(held.input.text == "")
    #expect(held.input.captures)
  }

  @Test func deleteTakesAwayAWholeEmoji() {
    var held = Held("a👩‍👩‍👧")

    held.key(.delete)

    #expect(held.input.text == "a")
  }

  /// The overlay must show what sbd types.
  @Test(arguments: [HeldInput.Key.text("a\r\nb\u{1B}[201~\u{9B}"), .paste("a\r\nb\u{1B}[201~\u{9B}")])
  func textIsCleanedAsItArrives(_ key: HeldInput.Key) {
    var held = Held("")

    held.key(key)
    held.open()

    #expect(held.input.text == "a\nb[201~")
    #expect(held.sends.map(\.text) == ["a\nb[201~"])
  }

  /// A dead key starts a hold with no text. sbd proves the prompt for it all the same.
  @Test func anEmptyTextIsSentAndEndsWhenSbdAnswersTyped() {
    var held = Held("")
    held.open()
    #expect(held.sends.map(\.text) == [""])

    held.reply(.typed)

    #expect(!held.input.captures)
    #expect(held.notices.isEmpty)
  }

  /// The box is still empty after an empty request, so only sbd's paste makes a queued message wait behind the text
  /// that followed. That text goes in a request of its own and never through the terminal.
  @Test(arguments: [
    Named("text", [HeldInput.Key.text("c")]),
    Named("a paste", [.paste("x\ny")]),
    Named("a new line", [.newline]),
    Named("text with a delete", [.text("c"), .text("d"), .delete, .text("e")]),
  ])
  func textThatFollowedAnEmptyRequestGoesInARequestOfItsOwn(_ keys: Named<[HeldInput.Key]>) {
    var held = Held("")
    held.open()
    let expires = held.sends[0].expires
    for key in keys.value { held.key(key) }
    let shown = held.input.text

    held.reply(.typed, launch: 7)

    #expect(held.replays.isEmpty)
    #expect(held.input.captures)
    #expect(held.sends.map(\.text) == ["", shown])
    #expect(held.sends.last?.launch == 7)
    #expect(held.sends.last?.expires == expires)
    held.key(.text("z"))
    held.reply(.typed)
    #expect(held.replays == [[.text("z")]])
    #expect(!held.input.captures)
    #expect(held.notices.isEmpty)
  }

  @Test func textThatFollowedAnEmptyRequestWaitsWhileTheUserComposes() {
    var held = Held("")
    held.open()
    held.key(.text("c"))
    held.composing = true

    held.reply(.typed)
    held.advance(1_000)

    #expect(held.sends.count == 1)
    #expect(held.replays.isEmpty)
    #expect(held.input.captures)
  }

  /// Text that an input method has not committed is in no key yet. Its commit must not go through the terminal.
  @Test func anEmptyRequestAnsweredWhileTheUserComposesKeepsTheHold() {
    var held = Held("")
    held.open()
    held.composing = true

    held.reply(.typed, launch: 7)
    held.advance(1_000)

    #expect(held.input.captures)
    #expect(held.sends.map(\.text) == [""])
    held.composing = false
    held.key(.text("に"))
    #expect(held.sends.map(\.text) == ["", "に"])
    #expect(held.sends.last?.launch == 7)
    #expect(held.replays.isEmpty)
    #expect(held.notices.isEmpty)
  }

  /// Nothing is left to type, so the hold ends as after any empty request.
  @Test func textThatWasDeletedAgainAfterAnEmptyRequestEndsTheHold() {
    var held = Held("")
    held.open()
    held.key(.text("c"))
    held.key(.delete)

    held.reply(.typed)

    #expect(!held.input.captures)
    #expect(held.sends.count == 1)
    #expect(held.replays.isEmpty)
  }

  // MARK: Requests

  @Test func nothingIsSentBeforeOpenAnswers() {
    var held = Held()

    held.advance(2_000)
    #expect(held.sends.isEmpty)

    held.open()
    #expect(held.sends.count == 1)
  }

  @Test func theFirstRequestNamesNoLaunchAndExpiresThirtySecondsAfterOpen() {
    var held = Held()
    held.advance(2_000)

    held.open()

    #expect(held.sends == [Held.Send(text: "ab", launch: nil, expires: held.now + Self.deadline)])
  }

  @Test func aRequestInFlightIsTheOnlyOne() {
    var held = Phase.asking.held

    for _ in 0..<20 { held.advance(500) }

    #expect(held.sends.count == 1)
  }

  @Test func waitAsksAgainHalfASecondAfterTheReplyWithItsLaunchAndTheSameExpiry() throws {
    var held = Phase.asking.held
    let first = try #require(held.sends.first)
    held.advance(3_000)
    held.reply(.wait, launch: 7)

    held.advance(Self.retry - 1)
    #expect(held.sends.count == 1)
    held.advance(1)

    #expect(held.sends == [first, Held.Send(text: "ab", launch: 7, expires: first.expires)])
  }

  /// The text that the user composes belongs to the held text, so it must not arrive after it.
  @Test func nothingIsSentWhileTheUserComposes() {
    var held = Held("a")
    held.composing = true
    held.open()
    held.advance(5_000)
    #expect(held.sends.isEmpty)

    held.composing = false
    held.key(.text("é"))

    #expect(held.sends.map(\.text) == ["aé"])
  }

  @Test func theDeadlineEndsAHoldWhoseUserStillComposes() {
    var held = Held("a")
    held.composing = true
    held.open()

    held.advance(Self.deadline)

    #expect(held.sends.isEmpty)
    #expect(held.notices.count == 1)
  }

  /// A click in the pane sends another `open`, which answers in the middle of the hold.
  @Test(arguments: Phase.allCases.filter { $0 != .opening }, [true, false])
  func aLaterOpenChangesNothing(phase: Phase, fails: Bool) {
    var held = phase.held
    let before = held

    held.handle(fails ? .openFailed("the host is asleep") : .opened)

    #expect(held.input == before.input)
    #expect(held.sends == before.sends)
    #expect(held.notices.isEmpty)
  }

  // MARK: The tail

  static let tails: [Named<[HeldInput.Key]>] = [
    Named("nothing", []),
    Named("text", [.text("c"), .text("d")]),
    Named("text, a paste, and text", [.text("c"), .paste("x\ny"), .text("d")]),
    Named("a new line between text", [.text("c"), .newline, .text("d")]),
    Named("a delete in the tail", [.text("c"), .text("d"), .delete, .text("e")]),
    Named("a delete past the tail's start", [.text("c"), .delete, .delete, .text("d")]),
    Named("only a delete", [.delete]),
    Named("deletes past the text's start", [.text("c"), .delete, .delete, .delete, .delete, .delete, .text("d")]),
    Named("a delete of an emoji", [.paste("👩‍👩‍👧"), .delete, .text("c")]),
    Named("a delete of a new line", [.newline, .delete, .text("c")]),
    Named("keys that type nothing", [.other, .text("c"), .other, .click, .text("d")]),
  ]

  /// sbd types the sent text and the terminal replays the tail. The prompt must then hold what the overlay showed.
  @Test(arguments: tails)
  func afterTypedTheSentTextAndTheReplayGiveTheShownText(_ tail: Named<[HeldInput.Key]>) {
    var held = Phase.asking.held
    for key in tail.value { held.key(key) }
    let shown = held.input.text

    held.reply(.typed)

    #expect(shown == typing(tail.value.filter { $0 != .other && $0 != .click }, after: "ab"))
    #expect(typing(held.replays.flatMap { $0 }, after: "ab") == shown)
    #expect(!held.input.captures)
    #expect(held.notices.isEmpty)
  }

  /// A character can span two keys, and a mark can join the character that sbd already typed. The keys follow a
  /// request for `ab`. A Delete removes the last character as far as it arrived since the request.
  @Test(arguments: [
    Named(
      "a letter and a pasted mark", ([HeldInput.Key.text("e"), .paste("\u{301}"), .delete], "ab", [HeldInput.Key]())),
    Named("a mark in two pastes", ([.text("e"), .paste("\u{301}"), .paste("\u{302}"), .delete], "ab", [])),
    Named("a mark on the sent letter", ([.paste("\u{301}"), .delete], "ab", [])),
    Named("a mark after a new line", ([.newline, .paste("\u{301}"), .delete], "ab\n", [.newline])),
    Named("a mark after a delete of a sent letter", ([.delete, .paste("\u{301}"), .delete], "a", [.delete])),
    Named("two letters", ([.text("c"), .text("d"), .delete], "abc", [.text("c")])),
  ])
  func aDeleteRemovesACharacterThatSpansSeveralKeys(_ row: Named<([HeldInput.Key], String, [HeldInput.Key])>) {
    var held = Phase.asking.held
    for key in row.value.0 { held.key(key) }

    #expect(held.input.text == row.value.1)
    held.reply(.typed)
    #expect(held.replays.flatMap { $0 } == row.value.2)
  }

  /// Claude Code can show a long paste as one item, which one Delete removes.
  @Test(arguments: ["a\nb", String(repeating: "x", count: 201)])
  func aDeleteLeavesALongOrMultilineSentTextAlone(_ text: String) {
    var held = Held(text)
    held.open()

    held.key(.text("c"))
    held.key(.delete)
    held.key(.delete)

    #expect(held.input.text == text)
    held.reply(.typed)
    #expect(held.replays.isEmpty)
  }

  @Test func aDeleteEditsASentTextOfTheLongestDeletableLength() {
    var held = Held(String(repeating: "x", count: 200))
    held.open()

    held.key(.delete)

    #expect(held.input.text.count == 199)
    held.reply(.typed)
    #expect(held.replays == [[.delete]])
  }

  /// The accent joins the sent letter on the screen, but it is a character of its own in the replay.
  @Test func aDeleteInTheTailRemovesOnlyWhatFollowedTheRequest() {
    var held = Held("e")
    held.open()

    held.key(.text("\u{301}"))
    held.key(.delete)

    #expect(held.input.text == "e")
    held.reply(.typed)
    #expect(held.replays.isEmpty)
  }

  @Test(arguments: tails)
  func afterWaitTheNextRequestHoldsTheShownText(_ tail: Named<[HeldInput.Key]>) {
    var held = Phase.asking.held
    for key in tail.value { held.key(key) }
    let shown = held.input.text

    held.reply(.wait, launch: 7)
    held.advance(Self.retry)

    #expect(shown == typing(tail.value.filter { $0 != .other && $0 != .click }, after: "ab"))
    #expect(held.sends.map(\.text) == ["ab", shown])
    #expect(held.input.text == shown)
    #expect(held.replays.isEmpty)
  }

  /// A tail that `wait` merged into the text must not replay after the next request typed it.
  @Test func onlyTheKeysSinceTheLastRequestReplay() {
    var held = Phase.asking.held
    held.key(.text("c"))
    held.reply(.wait, launch: 7)
    held.key(.text("d"))
    held.advance(Self.retry)
    held.key(.text("e"))

    held.reply(.typed)

    #expect(held.sends.map(\.text) == ["ab", "abcd"])
    #expect(typing(held.replays.flatMap { $0 }, after: "") == "e")
  }

  // MARK: Discards

  @Test func aRefusalDiscardsTheTextAndGivesItsReason() {
    var held = Phase.asking.held
    held.key(.text("c"))

    held.reply(.refused, reason: Self.reason)

    #expect(held.notices.count == 1)
    #expect(held.notices.first?.lowercased().contains("discarded") == true)
    #expect(held.notices.first?.contains(Self.reason) == true)
    #expect(held.input.captures)
    held.runAMinute()
    #expect(held.sends.count == 1)
    #expect(held.replays.isEmpty)
  }

  @Test func aFailedOpenDiscardsTheTextAndGivesItsReason() {
    var held = Held()

    held.handle(.openFailed("the host is asleep"))

    #expect(held.notices.count == 1)
    #expect(held.notices.first?.lowercased().contains("discarded") == true)
    #expect(held.notices.first?.contains("the host is asleep") == true)
    held.runAMinute()
    #expect(held.sends.isEmpty)
  }

  @Test func anErrorFromSbdShowsSbdsReasonAndNothingIsSentAgain() {
    var held = Phase.asking.held
    held.key(.text("c"))

    held.handle(.replyFailed("tmux went away"))
    held.runAMinute()

    #expect(held.notices.count == 1)
    #expect(held.notices.first?.contains("tmux went away") == true)
    #expect(held.sends.count == 1)
    #expect(held.replays.isEmpty)
  }

  /// sbd can have typed the text before the connection broke, so a second request could type it twice.
  @Test func aLostReplySaysTheTextMayBeInThePromptAndNothingIsSentAgain() {
    var held = Phase.asking.held
    held.key(.text("c"))

    held.handle(.replyFailed(nil))
    held.runAMinute()

    #expect(held.notices.count == 1)
    #expect(held.notices.first?.contains("may be in the prompt") == true)
    #expect(held.sends.count == 1)
    #expect(held.replays.isEmpty)
  }

  // MARK: The deadline

  @Test func theDeadlineDiscardsATextThatStillWaits() {
    var held = Phase.asking.held
    let expires = held.now + Self.deadline
    held.advance(Self.deadline - 400)
    held.reply(.wait, launch: 7)

    held.advance(to: expires - 1)
    #expect(held.notices.isEmpty)
    held.advance(to: expires)

    #expect(held.notices.count == 1)
    #expect(held.notices.first?.lowercased().contains("discarded") == true)
    #expect(held.input.captures)
    held.runAMinute()
    #expect(held.sends.count == 1)
  }

  enum Ending: CaseIterable { case esc, deadline }
  enum Answer: CaseIterable { case typed, refused, wait, sbdError, lost, none }

  /// sbd can already be typing, so the app reports only once it knows. A tail that the user cancelled never replays.
  @Test(arguments: Ending.allCases, Answer.allCases)
  func endingWithARequestInFlightReportsAfterTheAnswer(ending: Ending, answer: Answer) {
    var held = Phase.asking.held
    let expires = held.now + Self.deadline
    held.key(.text("c"))
    switch ending {
    case .esc: held.key(.cancel)
    case .deadline: held.advance(to: expires)
    }
    #expect(held.notices.isEmpty)
    #expect(held.input.captures)

    switch answer {
    case .typed: held.reply(.typed)
    case .refused: held.reply(.refused, reason: Self.reason)
    case .wait: held.reply(.wait, launch: 7)
    case .sbdError: held.handle(.replyFailed("tmux went away"))
    case .lost: held.handle(.replyFailed(nil))
    case .none:
      held.advance(to: expires + Self.lostReply - 1)
      #expect(held.notices.isEmpty)
      #expect(held.input.captures)
      held.advance(to: expires + Self.lostReply)
    }

    #expect(held.notices.count == 1)
    let notice = held.notices.first ?? ""
    switch answer {
    case .typed:
      #expect(notice.contains("in the prompt"))
      #expect(!notice.contains("may be"))
    case .refused, .wait:
      #expect(notice.lowercased().contains("discarded"))
      #expect(!notice.contains("in the prompt"))
    case .sbdError: #expect(notice.contains("tmux went away"))
    case .lost, .none: #expect(notice.contains("may be in the prompt"))
    }
    held.runAMinute()
    #expect(held.sends.count == 1)
    #expect(held.replays.isEmpty)
    #expect(held.notices.count == 1)
  }

  /// sbd answers `typed` to an empty text and types nothing, so the prompt doesn't hold the discarded text.
  @Test(arguments: Ending.allCases)
  func endingWithAnEmptyRequestInFlightSaysTheTextWasDiscarded(_ ending: Ending) {
    var held = Held("")
    held.open()
    #expect(held.sends.map(\.text) == [""])
    held.key(.text("c"))
    switch ending {
    case .esc: held.key(.cancel)
    case .deadline: held.advance(Self.deadline)
    }

    held.reply(.typed)

    #expect(held.notices.count == 1)
    #expect(held.notices.first?.lowercased().contains("discarded") == true)
    #expect(held.notices.first?.contains("in the prompt") == false)
    #expect(held.replays.isEmpty)
  }

  /// The model's timer ticks every 100 ms, so a reply can arrive after the deadline and before its tick. The
  /// deadline ended the hold either way, so the keys since the request never replay.
  @Test(arguments: [HeldText.Outcome.typed, .refused, .wait])
  func aReplyAfterTheDeadlineReadsTheSameBeforeAndAfterItsTick(_ outcome: HeldText.Outcome) {
    func run(ticked: Bool) -> Held {
      var held = Phase.asking.held
      held.key(.text("c"))
      held.now += Self.deadline + 10
      if ticked { held.handle(.tick) }
      held.reply(outcome, launch: 7, reason: Self.reason)
      return held
    }

    let late = run(ticked: false)

    #expect(late.replays.isEmpty)
    #expect(late.notices.count == 1)
    #expect(late.notices == run(ticked: true).notices)
    #expect(late.notices.first?.contains("in the prompt") == (outcome == .typed))
    #expect(late.sends.count == 1)
  }

  @Test(arguments: [HeldInput.Key.cancel, .text("d")])
  func aKeyAfterTheDeadlineReadsTheSameBeforeAndAfterItsTick(_ key: HeldInput.Key) {
    func run(ticked: Bool) -> Held {
      var held = Phase.asking.held
      held.now += Self.deadline + 5
      if ticked { held.handle(.tick) }
      held.key(key)
      held.reply(key == .cancel ? .refused : .typed, reason: Self.reason)
      return held
    }

    #expect(run(ticked: false).notices == run(ticked: true).notices)
    #expect(run(ticked: false).replays.isEmpty)
  }

  /// A reply before the deadline is not late, however close.
  @Test func aTypedReplyJustBeforeTheDeadlineReplaysTheTail() {
    var held = Phase.asking.held
    held.key(.text("c"))
    held.now += Self.deadline - 1

    held.reply(.typed)

    #expect(held.replays == [[.text("c")]])
    #expect(held.notices.isEmpty)
  }

  static let everyKey: [HeldInput.Key] = [.text("z"), .paste("z"), .newline, .delete, .cancel, .other, .click]

  @Test(arguments: everyKey)
  func aKeyAfterEscWithARequestInFlightIsDropped(_ key: HeldInput.Key) {
    var held = Phase.asking.held
    held.key(.cancel)

    held.key(key)
    #expect(held.input.captures)
    held.reply(.typed)

    #expect(held.replays.isEmpty)
    #expect(held.sends.count == 1)
  }

  // MARK: Quiet

  private func refused() -> Held {
    var held = Phase.asking.held
    held.reply(.refused, reason: Self.reason)
    return held
  }

  /// The user is still typing the text that was discarded. Its rest must not reach the pane.
  @Test func quietEndsOneSecondAfterTheDiscard() {
    var held = refused()

    held.advance(Self.quiet - 1)
    #expect(held.input.captures)
    held.advance(1)

    #expect(!held.input.captures)
  }

  @Test(arguments: everyKey.filter { $0 != .click })
  func eachKeyInQuietIsDroppedAndStartsTheSecondAgain(_ key: HeldInput.Key) {
    var held = refused()
    let before = held

    held.advance(900)
    held.key(key)
    held.advance(Self.quiet - 1)
    #expect(held.input.captures)
    held.advance(1)

    #expect(!held.input.captures)
    #expect(held.sends == before.sends)
    #expect(held.notices == before.notices)
    #expect(held.replays.isEmpty)
  }

  /// The quiet second ends at the model's next tick, which can come 100 ms after it.
  @Test func aKeyAfterTheQuietSecondAndBeforeItsTickIsDropped() {
    var held = refused()
    held.now += Self.quiet + 10

    held.key(.text("z"))

    #expect(held.input.captures)
    #expect(held.replays.isEmpty)
    #expect(held.sends.count == 1)
  }

  @Test func aClickEndsQuiet() {
    var held = refused()

    held.key(.click)

    #expect(!held.input.captures)
  }
}
