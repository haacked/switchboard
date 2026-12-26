import SwitchboardCore
import Testing

@testable import SwitchboardApp

/// Runs a `HeldInput` with a clock that the test moves, and records the effects that it answers with. `prompt` stands
/// in for claude's prompt: it gets each request that the test answers with `typed`.
private struct Held {
  /// When the start that the hold waits for queued.
  static let queuedAt: Int64 = 900_000

  struct Kept: Equatable {
    var text: String
    var reason: String
    var continues: Bool
  }

  var input = HeldInput()
  var composing = false
  var now: Int64 = 1_000_000
  var sends: [HeldInput.Request] = []
  var notices: [String] = []
  var hints: [String] = []
  var keeps: [Kept] = []
  var refreshes = 0
  var prompt = ""

  /// A hold that `text` started, whose `open` has not answered.
  init(_ text: String = "ab") { key(.text(text)) }

  /// A hold that `text` started in a session whose start waits behind the live cap.
  init(queued text: String) {
    input = HeldInput(queued: Self.queuedAt)
    key(.text(text))
  }

  var changes: [HeldInput.Request.Change] { sends.map(\.change) }

  mutating func handle(_ event: HeldInput.Event) {
    for effect in input.handle(event, now: now, composing: composing) {
      switch effect {
      case .send(let request): sends.append(request)
      case .notice(let text): notices.append(text)
      case .hint(let text): hints.append(text)
      case .keep(let text, let reason, let continues):
        keeps.append(Kept(text: text, reason: reason, continues: continues))
      case .refresh: refreshes += 1
      }
    }
  }

  mutating func key(_ key: HeldInput.Key) { handle(.key(key)) }

  mutating func keys(_ keys: [HeldInput.Key]) { for key in keys { self.key(key) } }

  mutating func advance(_ ms: Int64) {
    now += ms
    handle(.tick)
  }

  mutating func advance(to time: Int64) { advance(time - now) }

  /// `queued` is when the start queued, if the answer of `open` shows that it waits behind the live cap.
  mutating func open(queued: Int64? = nil) {
    handle(.opened(queued: queued))
    handle(.tick)
  }

  mutating func reply(
    _ outcome: HeldText.Outcome, launch: Int64? = nil, reason: String? = nil, pane: String? = nil, queued: Int64? = nil
  ) {
    handle(.reply(HeldText.Reply(outcome: outcome, launch: launch, reason: reason, pane: pane, queued: queued)))
  }

  /// Answers the request in flight as an sbd that typed it. A Delete removes one character from the prompt.
  mutating func typed(launch: Int64 = 7, pane: String = "%1 42") {
    switch sends.last?.change {
    case .text(let text): prompt += text
    case .deletes(let count): prompt.removeLast(count)
    case nil: Issue.record("no request to answer")
    }
    handle(.reply(HeldText.Reply(outcome: .typed, launch: launch, pane: pane)))
  }

  /// Answers `typed` until the hold asks for nothing more.
  mutating func typeEverything() {
    for _ in 0..<20 where input.awaitsReply { typed() }
    if input.awaitsReply { Issue.record("the hold still asks after 20 requests") }
  }

  mutating func list(live: Bool = true, dialog: Bool = false, queued: Int64? = nil) {
    handle(.listed(live: live, dialog: dialog, queued: queued))
  }

  /// Answers the request in flight as an sbd whose live cap queued the start.
  mutating func replyQueued() { handle(.reply(HeldText.Reply(outcome: .wait, queued: Self.queuedAt))) }

  /// Moves the clock a minute on in steps, as the model's timer does.
  mutating func runAMinute() { for _ in 0..<240 { advance(250) } }
}

@Suite struct HeldInputTests {
  static let deadline: Int64 = 30_000
  static let retry: Int64 = 500
  static let lostReply: Int64 = 5_000
  static let quiet: Int64 = 1_000
  static let settled: Int64 = 5_000
  static let reason = "claude shows a dialog"
  static let earlierStays = "typed earlier is still in the prompt."
  static let earlierMayBeLost = "typed earlier may be in the prompt or lost."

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

  /// A hold whose prompt holds "ab" and that waits for a list.
  private static func settledHold() -> Held { Entrance.neverQueued.settled }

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
  func aKeyChangesTheTextAndSendsNothing(phase: Phase, edit: Named<(key: HeldInput.Key, text: String)>) {
    var held = phase.held
    let before = held

    held.key(edit.value.key)

    #expect(held.input.text == edit.value.text)
    #expect(held.input.unsent == edit.value.text)
    #expect(held.input.captures)
    #expect(held.sends == before.sends)
    #expect(held.notices.isEmpty)
  }

  @Test(arguments: [Phase.opening, .waiting])
  func escWithNoRequestInFlightDiscardsAtOnce(_ phase: Phase) {
    var held = phase.held
    let sent = held.sends

    held.key(.cancel)

    #expect(held.notices == ["Your text was discarded."])
    #expect(held.input.captures)
    #expect(held.input.isQuiet)
    held.runAMinute()
    #expect(held.sends == sent)
  }

  /// `open` can answer after Esc discarded the text that waited for it.
  @Test func anOpenThatAnswersAfterEscSendsNothing() {
    var held = Held()
    held.key(.cancel)

    held.open()
    held.runAMinute()

    #expect(held.sends.isEmpty)
    #expect(held.notices.count == 1)
  }

  @Test func deleteTakesAwayAWholeEmoji() {
    var held = Held("a👨‍👩‍👧")

    held.key(.delete)

    #expect(held.input.text == "a")
  }

  @Test(arguments: [HeldInput.Key.text("a\r\nb\u{1B}[201~\u{9B}"), .paste("a\r\nb\u{1B}[201~\u{9B}")])
  func textIsCleanedAsItArrives(_ key: HeldInput.Key) {
    var held = Held("")

    held.key(key)
    held.open()

    #expect(held.input.text == "a\nb[201~")
    #expect(held.changes == [.text("a\nb[201~")])
  }

  // MARK: Requests

  @Test func nothingIsSentBeforeOpenAnswers() {
    var held = Held()

    held.key(.text("c"))
    held.runAMinute()

    #expect(held.sends.isEmpty)
    #expect(held.input.captures)
  }

  @Test func theFirstRequestHoldsTheWholeTextAndNamesNoLaunchAndNoPane() {
    var held = Held()
    held.key(.paste("c\nd"))
    let opened = held.now

    held.open()

    #expect(
      held.sends == [
        HeldInput.Request(change: .text("abc\nd"), launch: nil, pane: nil, expires: opened + Self.deadline)
      ])
  }

  @Test func aRequestInFlightIsTheOnlyOne() {
    var held = Phase.asking.held

    held.key(.text("c"))
    held.advance(Self.deadline - 1)

    #expect(held.sends.count == 1)
  }

  @Test func waitAsksAgainHalfASecondAfterTheReplyWithItsLaunchAndTheSameExpiryAndTheTextSoFar() throws {
    var held = Phase.asking.held
    let first = try #require(held.sends.first)
    held.advance(300)
    held.key(.text("c"))

    held.reply(.wait, launch: 7)
    held.advance(Self.retry - 1)
    #expect(held.sends.count == 1)
    held.advance(1)

    #expect(
      held.sends == [first, HeldInput.Request(change: .text("abc"), launch: 7, pane: nil, expires: first.expires)])
  }

  /// Every key goes through sbd. The rest of the text is a request of its own, which names the pane and the launch
  /// of the reply, and has 30 seconds of its own.
  @Test func textThatArrivedDuringARequestGoesInTheNextRequestAtOnce() {
    var held = Phase.asking.held
    held.key(.text("cd"))
    held.advance(2_000)

    held.typed(launch: 7, pane: "%3 99")

    #expect(held.sends.count == 2)
    #expect(
      held.sends.last
        == HeldInput.Request(change: .text("cd"), launch: 7, pane: "%3 99", expires: held.now + Self.deadline))
    #expect(held.refreshes == 0)
    #expect(held.input.unsent == "cd")
  }

  @Test func aTypedReplyWithNothingLeftAsksForTheListAndKeepsTheKeys() {
    var held = Phase.asking.held

    held.typed()

    #expect(held.sends.count == 1)
    #expect(held.refreshes == 1)
    #expect(held.input.captures)
    #expect(held.input.isSettled)
    #expect(held.input.unsent.isEmpty)
    #expect(held.notices.isEmpty)
  }

  /// What the prompt holds, the keys that arrive while the request for it is in flight, and the requests that follow.
  struct Edit: CustomTestStringConvertible, Sendable {
    var testDescription: String
    var sent: String
    var keys: [HeldInput.Key]
    var changes: [HeldInput.Request.Change]
  }

  static let combining = "\u{301}"

  static let editsInFlight: [Edit] = [
    Edit(testDescription: "more text", sent: "ab", keys: [.text("c")], changes: [.text("c")]),
    Edit(
      testDescription: "a paste and a new line", sent: "ab", keys: [.paste("x\ny"), .newline],
      changes: [.text("x\ny\n")]),
    Edit(testDescription: "a Delete", sent: "ab", keys: [.delete], changes: [.deletes(1)]),
    Edit(testDescription: "two Deletes", sent: "ab", keys: [.delete, .delete], changes: [.deletes(2)]),
    Edit(
      testDescription: "more Deletes than characters", sent: "ab", keys: [.delete, .delete, .delete],
      changes: [.deletes(2)]),
    Edit(
      testDescription: "a Delete, then text", sent: "ab", keys: [.delete, .text("x")],
      changes: [.deletes(1), .text("x")]),
    Edit(testDescription: "the same character typed again", sent: "ab", keys: [.delete, .text("b")], changes: []),
    Edit(testDescription: "text, then its Delete", sent: "ab", keys: [.text("c"), .delete], changes: []),
    Edit(
      testDescription: "text, then two Deletes", sent: "ab", keys: [.text("c"), .delete, .delete],
      changes: [.deletes(1)]),
    // The character spans a typed letter and a pasted mark.
    Edit(
      testDescription: "a letter, a mark that joins it, and a Delete", sent: "x",
      keys: [.text("e"), .paste(combining), .delete], changes: []),
    Edit(
      testDescription: "a mark that joins the sent letter", sent: "e", keys: [.paste(combining)],
      changes: [.text(combining)]),
    Edit(
      testDescription: "a mark that joins the sent letter, and a Delete", sent: "e",
      keys: [.paste(combining), .delete], changes: [.deletes(1)]),
    Edit(
      testDescription: "a mark that joins the sent letter, a Delete, and text", sent: "xe",
      keys: [.paste(combining), .delete, .text("y")], changes: [.deletes(1), .text("y")]),
    Edit(
      testDescription: "the same letter in another form", sent: "\u{E9}", keys: [.delete, .text("e" + combining)],
      changes: [.deletes(1), .text("e" + combining)]),
    Edit(testDescription: "a Delete of an emoji", sent: "a👨‍👩‍👧", keys: [.delete], changes: [.deletes(1)]),
    Edit(testDescription: "only keys that type nothing", sent: "ab", keys: [.other, .click, .text("")], changes: []),
  ]

  @Test(arguments: editsInFlight)
  func thePromptGetsTheDifferenceBetweenItsTextAndTheUsers(_ edit: Edit) {
    var held = Held(edit.sent)
    held.open()
    held.keys(edit.keys)

    held.typeEverything()

    #expect(Array(held.changes.dropFirst()) == edit.changes)
    #expect(held.prompt.unicodeScalars.elementsEqual(held.input.text.unicodeScalars))
    #expect(held.input.isSettled)
    #expect(held.input.unsent.isEmpty)
    #expect(held.notices.isEmpty)
    for request in held.sends.dropFirst() {
      #expect(request.launch == 7)
      #expect(request.pane == "%1 42")
    }
  }

  /// The same keys after the reply, while the hold waits for the list.
  @Test(arguments: editsInFlight)
  func aSettledHoldStillTakesTheKeysAndSendsThemThroughSbd(_ edit: Edit) {
    var held = Held(edit.sent)
    held.open()
    held.typed()
    #expect(held.input.isSettled)

    for key in edit.keys {
      held.key(key)
      held.typeEverything()
    }

    #expect(held.prompt.unicodeScalars.elementsEqual(held.input.text.unicodeScalars))
    #expect(held.input.isSettled)
    #expect(held.input.captures)
    #expect(held.notices.isEmpty)
  }

  /// A message that arrived during the hold waits for it, so text for a prompt that sbd emptied again still names
  /// the pane, and sbd does not make it wait for that message.
  @Test func textAfterEveryCharacterWasDeletedStillNamesThePane() {
    var held = Phase.asking.held
    held.keys([.delete, .delete])
    held.typeEverything()
    #expect(held.prompt.isEmpty)
    held.key(.cancel)
    #expect(held.notices.isEmpty)

    held.key(.text("z"))

    #expect(held.sends.last?.change == .text("z"))
    #expect(held.sends.last?.pane == "%1 42")
    #expect(held.sends.last?.launch == 7)
  }

  @Test func waitToARequestForTheRestAsksAgainWithItsPaneAndItsOwnExpiry() throws {
    var held = Phase.asking.held
    held.key(.text("c"))
    held.typed()
    let rest = try #require(held.sends.last)

    held.reply(.wait, launch: 7)
    held.advance(Self.retry)

    #expect(held.sends.count == 3)
    #expect(held.sends.last == rest)
    #expect(held.prompt == "ab")
  }

  /// The user took back what a waiting request would have added, so nothing is left to ask for.
  @Test func aWaitingRequestWhoseTextWasDeletedAgainSettles() {
    var held = Phase.asking.held
    held.key(.text("c"))
    held.typed()
    held.reply(.wait, launch: 7)

    held.key(.delete)

    #expect(held.sends.count == 2)
    #expect(held.input.isSettled)
    #expect(held.refreshes == 1)
  }

  // MARK: Delete into typed text

  /// Claude Code can show a long or multi-line paste as one item, which one Delete removes whole.
  @Test(arguments: ["a\nb", String(repeating: "x", count: 201)], [true, false])
  func aDeleteLeavesALongOrMultilineTypedTextAlone(_ text: String, inFlight: Bool) {
    var held = Held(text)
    held.open()
    if !inFlight { held.typed() }

    held.key(.delete)
    if inFlight { held.typed() }

    #expect(held.input.text == text)
    #expect(held.changes == [.text(text)])
  }

  /// The limit is per batch. A short batch after a fixed one can be deleted, also while it is in flight, and the
  /// fixed one stays.
  @Test(arguments: ["a\nb", String(repeating: "x", count: 201)], [true, false])
  func aDeleteRemovesAShortBatchAfterALongOrMultilineOne(_ text: String, inFlight: Bool) {
    var held = Held(text)
    held.open()
    held.typed()
    held.key(.text("cd"))
    if !inFlight { held.typed() }

    held.keys([.delete, .delete, .delete])
    held.typeEverything()

    #expect(held.input.text == text)
    #expect(held.prompt == text)
    #expect(held.changes.prefix(2) == [.text(text), .text("cd")])
    #expect(held.input.isSettled)
  }

  /// Short batches can add up to more Deletes than one request may ask for.
  @Test func deletesOfSeveralShortBatchesGoInRequestsThatSbdAccepts() {
    let batch = String(repeating: "x", count: 150)
    var held = Held(batch)
    held.open()
    held.typed()
    held.key(.text(batch))
    held.typed()
    held.key(.text("y"))

    held.keys(Array(repeating: .delete, count: 251))
    held.typeEverything()

    #expect(
      held.changes == [.text(batch), .text(batch), .text("y"), .deletes(HeldText.maxDeletes), .deletes(51)])
    #expect(held.prompt.count == 50)
    #expect(held.input.isSettled)
  }

  @Test func aDeleteEditsATypedTextOfTheLongestDeletableLength() {
    let text = String(repeating: "x", count: 200)
    var held = Held(text)
    held.open()
    held.typed()

    held.key(.delete)

    #expect(held.changes == [.text(text), .deletes(1)])
  }

  @Test func aDeleteRemovesWhatFollowedALongTypedTextAndThenStops() {
    let text = String(repeating: "x", count: 201)
    var held = Held(text)
    held.open()

    held.keys([.text("yz"), .delete, .delete, .delete])
    held.typeEverything()

    #expect(held.input.text == text)
    #expect(held.changes == [.text(text)])
  }

  /// No request ever asks for more Deletes than sbd accepts.
  @Test func noRequestDeletesMoreThanSbdAccepts() {
    var held = Held(String(repeating: "x", count: 200))
    held.open()
    held.keys(Array(repeating: .delete, count: 250))
    held.typeEverything()

    #expect(held.changes.last == .deletes(HeldText.maxDeletes))
    #expect(held.prompt.isEmpty)
  }

  // MARK: Text that an input method composes

  @Test func nothingIsSentWhileTheUserComposes() {
    var held = Held()
    held.composing = true

    held.open()
    held.advance(5_000)
    #expect(held.sends.isEmpty)
    held.composing = false
    held.key(.text("に"))

    #expect(held.changes == [.text("abに")])
  }

  /// The text that the user composes when the reply arrives goes through sbd like any other.
  @Test func textComposedAcrossAReplyGoesInARequestOfItsOwn() {
    var held = Phase.asking.held
    held.composing = true

    held.typed()
    held.list(live: true)
    held.advance(Self.settled + 1_000)
    #expect(held.input.captures)
    #expect(held.sends.count == 1)
    held.composing = false
    held.key(.text("に"))

    #expect(held.changes == [.text("ab"), .text("に")])
    #expect(held.sends.last?.pane == "%1 42")
  }

  @Test func theDeadlineEndsAHoldWhoseUserStillComposes() {
    var held = Phase.waiting.held
    held.composing = true

    held.advance(Self.deadline)

    #expect(held.notices.count == 1)
    #expect(held.sends.count == 1)
  }

  // MARK: A hold with no text

  /// A dead key or a Delete of the only character leaves a hold with nothing to type. It sends no request, so no
  /// reply of sbd can say that claude runs.
  private static func emptyHold(opened: Bool) -> Held {
    var held = Held("a")
    held.key(.delete)
    if opened { held.open() }
    return held
  }

  @Test(arguments: [true, false])
  func aHoldWithNoTextSendsNothing(opened: Bool) {
    var held = Self.emptyHold(opened: opened)

    held.advance(Self.deadline - 1)

    #expect(held.sends.isEmpty)
    #expect(held.input.captures)
    #expect(held.notices.isEmpty)
  }

  @Test func aHoldWithNoTextEndsSilentlyAtTheDeadline() {
    var held = Self.emptyHold(opened: true)

    held.advance(Self.deadline)

    #expect(!held.input.captures)
    #expect(held.notices.isEmpty)
    #expect(held.sends.isEmpty)
  }

  @Test(arguments: [true, false])
  func aHoldWithNoTextEndsWhenTheListShowsClaudeRunning(opened: Bool) {
    var held = Self.emptyHold(opened: opened)

    held.list(live: true)

    #expect(!held.input.captures)
    #expect(held.notices.isEmpty)
  }

  @Test(arguments: [true, false])
  func aHoldWithNoTextGoesQuietWhenTheListShowsADialog(live: Bool) {
    var held = Self.emptyHold(opened: true)

    held.list(live: live, dialog: true)

    #expect(held.input.isQuiet)
    #expect(held.notices.isEmpty)
    held.advance(Self.quiet)
    #expect(!held.input.captures)
  }

  @Test func aHoldWithNoTextKeepsWaitingWhileTheListShowsClaudeStopped() {
    var held = Self.emptyHold(opened: true)

    held.list(live: false)
    held.key(.text("z"))

    #expect(held.changes == [.text("z")])
    #expect(held.notices.isEmpty)
  }

  /// The text that the user composes belongs to the hold.
  @Test func aHoldWithNoTextStaysWhileTheUserComposes() {
    var held = Self.emptyHold(opened: true)
    held.composing = true

    held.list(live: true)
    held.advance(Self.deadline + 1_000)
    #expect(held.input.captures)
    held.composing = false
    held.key(.text("に"))

    #expect(held.changes == [.text("に")])
    #expect(held.notices.isEmpty)
  }

  @Test func aListDoesNotEndAHoldThatStillHasTextToType() {
    for phase in Phase.allCases {
      var held = phase.held
      let before = held.sends

      held.list(live: true)
      held.list(live: true, dialog: true)
      held.list(live: false)

      #expect(held.input.captures, "\(phase)")
      #expect(!held.input.isQuiet, "\(phase)")
      #expect(held.input.text == "ab", "\(phase)")
      #expect(held.sends == before, "\(phase)")
      #expect(held.notices.isEmpty, "\(phase)")
    }
  }

  // MARK: Settled

  @Test func aSettledHoldEndsWhenTheListShowsClaudeRunning() {
    var held = Self.settledHold()

    held.list(live: true)

    #expect(!held.input.captures)
    #expect(held.notices.isEmpty)
  }

  @Test func aSettledHoldEndsWithANoticeWhenTheListShowsClaudeStopped() {
    var held = Self.settledHold()

    held.list(live: false)

    #expect(!held.input.captures)
    #expect(held.notices.count == 1)
    #expect(held.notices.first?.contains("may be lost") == true)
  }

  /// The keys that the user still types must not answer the dialog.
  @Test(arguments: [true, false])
  func aSettledHoldGoesQuietWhenTheListShowsADialog(live: Bool) {
    var held = Self.settledHold()

    held.list(live: live, dialog: true)
    held.key(.text("y"))

    #expect(held.input.isQuiet)
    #expect(held.notices.isEmpty)
    #expect(held.sends.count == 1)
    held.advance(Self.quiet)
    #expect(!held.input.captures)
  }

  /// Nothing is in the prompt that the stop could have lost.
  @Test func aSettledHoldWhoseTextTheUserDeletedEndsWithoutANoticeWhenTheListShowsClaudeStopped() {
    var held = Self.settledHold()
    held.keys([.delete, .delete])
    held.typeEverything()
    #expect(held.input.isSettled)
    #expect(held.prompt.isEmpty)

    held.list(live: false)

    #expect(!held.input.captures)
    #expect(held.notices.isEmpty)
  }

  /// Lists are ignored while the user composes, and the five seconds can pass meanwhile. A composition that the
  /// user cancels leaves the hold waiting for a list that the app asks for after it. A list from before can be
  /// older than a stop or a dialog.
  @Test(arguments: [false, true])
  func aCancelledCompositionInASettledHoldWaitsForANewerList(dialog: Bool) {
    var held = Self.settledHold()
    held.composing = true
    held.advance(Self.settled + 1_000)
    held.list(live: false, dialog: dialog)
    #expect(held.input.isSettled)
    let asked = held.refreshes
    held.composing = false

    held.list(live: true)
    #expect(held.input.isSettled)
    #expect(held.refreshes == asked + 1)
    held.advance(Self.settled - 1)
    #expect(held.input.isSettled)
    held.list(live: false, dialog: dialog)

    if dialog {
      #expect(held.input.isQuiet)
      #expect(held.notices.isEmpty)
    } else {
      #expect(!held.input.captures)
      #expect(held.notices.first?.contains("may be lost") == true)
    }
  }

  @Test func aCancelledCompositionInASettledHoldStillEndsAfterFiveSecondsWithoutAList() {
    var held = Self.settledHold()
    held.composing = true
    held.advance(Self.settled + 1_000)
    held.composing = false

    held.advance(Self.settled - 1)
    #expect(held.input.captures)
    held.advance(1)

    #expect(!held.input.captures)
  }

  @Test func aSettledHoldEndsAfterFiveSecondsWithoutAList() {
    var held = Self.settledHold()

    held.advance(Self.settled - 1)
    #expect(held.input.captures)
    held.advance(1)

    #expect(!held.input.captures)
    #expect(held.notices.isEmpty)
  }

  /// The list can arrive while the next request is in flight. It says nothing about the text of that request.
  @Test func aListDuringARequestForTheRestDoesNotEndTheHold() {
    var held = Self.settledHold()
    held.key(.text("c"))
    #expect(held.sends.count == 2)

    held.list(live: true)
    #expect(held.input.captures)
    held.typed()

    #expect(held.input.isSettled)
    #expect(held.refreshes == 2)
    held.list(live: true)
    #expect(!held.input.captures)
  }

  /// Nothing is left to discard, and the key can't reach claude yet. The user learns that it did nothing.
  @Test(arguments: [HeldInput.Key.cancel, .other])
  func aKeyThatASettledHoldDropsSaysSo(_ key: HeldInput.Key) {
    var held = Self.settledHold()

    held.key(key)

    #expect(held.input.isSettled)
    #expect(held.notices.isEmpty)
    #expect(held.hints == [HeldInput.keyDidNothing])
    #expect(held.sends.count == 1)
  }

  @Test(arguments: [HeldInput.Key.click, .newline, .text("c"), .text(""), .delete])
  func aKeyThatASettledHoldTakesSaysNothing(_ key: HeldInput.Key) {
    var held = Self.settledHold()

    held.key(key)

    #expect(held.input.captures)
    #expect(held.hints.isEmpty)
    #expect(held.notices.isEmpty)
  }

  /// The overlay already says there that Return won't send the text.
  @Test(arguments: Phase.allCases)
  func aKeyThatAHoldWithTextToTypeDropsSaysNothing(_ phase: Phase) {
    var held = phase.held

    held.key(.other)

    #expect(held.hints.isEmpty)
  }

  // MARK: Open

  @Test(arguments: Phase.allCases.filter { $0 != .opening }, [true, false])
  func aLaterOpenChangesNothing(phase: Phase, fails: Bool) {
    var held = phase.held
    let before = held

    held.handle(fails ? .openFailed("no room") : .opened(queued: Self.otherStart))

    #expect(held.input == before.input)
    #expect(held.sends == before.sends)
    #expect(held.notices.isEmpty)
  }

  @Test func aFailedOpenDiscardsTheTextAndGivesItsReason() {
    var held = Held()

    held.handle(.openFailed("the session is paused"))

    #expect(held.notices == ["Your text was discarded because claude didn't start: the session is paused."])
    #expect(held.input.isQuiet)
    held.runAMinute()
    #expect(held.sends.isEmpty)
  }

  // MARK: Discards

  /// How a request ends without `typed`, and what the notice holds then.
  enum Failure: CaseIterable {
    case refused, sbdError, lost, deadline

    fileprivate func apply(to held: inout Held) {
      switch self {
      case .refused: held.reply(.refused, reason: HeldInputTests.reason)
      case .sbdError: held.handle(.replyFailed("tmux went away"))
      case .lost: held.handle(.replyFailed(nil))
      case .deadline:
        held.reply(.wait, launch: 7)
        held.advance(HeldInputTests.deadline)
      }
    }

    var notice: String {
      switch self {
      case .refused: "Your text was discarded: claude shows a dialog."
      case .sbdError: "Typing the text failed: tmux went away."
      case .lost: "sbd didn't answer, so the text may be in the prompt."
      case .deadline: "Your text was discarded: claude's prompt didn't show within 30 seconds."
      }
    }
  }

  @Test(arguments: Failure.allCases)
  func aRequestThatSbdDidNotTypeDiscardsTheTextAndNothingIsSentAgain(_ failure: Failure) {
    var held = Phase.asking.held
    held.key(.text("c"))

    failure.apply(to: &held)

    #expect(held.notices == [failure.notice])
    #expect(held.input.isQuiet)
    #expect(held.input.text.isEmpty)
    let sent = held.sends.count
    held.runAMinute()
    #expect(held.sends.count == sent)
    #expect(!held.input.captures)
  }

  /// claude can have stopped or started again, and the app gets only a sentence from sbd. So no refusal says that
  /// the first part is still in the prompt.
  @Test(arguments: [reason, "claude started again after you typed", "claude is not running"])
  func aRefusedRequestForTheRestSaysThatTheFirstPartMayBeLost(_ reason: String) {
    var held = Phase.asking.held
    held.key(.text("c"))
    held.typed()

    held.reply(.refused, reason: reason)

    #expect(held.notices == ["Your text was discarded: \(reason). The part that sbd \(Self.earlierMayBeLost)"])
    #expect(held.input.isQuiet)
  }

  /// Every discard is followed by the quiet second. The notice also says that the first part
  /// may be in the prompt or lost.
  @Test(arguments: Failure.allCases)
  func aRequestForTheRestThatSbdDidNotTypeSaysThatTheFirstPartMayBeLost(_ failure: Failure) {
    var held = Phase.asking.held
    held.key(.text("c"))
    held.typed()

    failure.apply(to: &held)

    #expect(held.notices.count == 1)
    #expect(held.notices.first == "\(failure.notice) The part that sbd \(Self.earlierMayBeLost)")
    #expect(held.input.isQuiet)
    held.key(.other)
    held.advance(Self.quiet - 1)
    #expect(held.input.captures)
  }

  @Test func escWithTextLeftAfterTheFirstPartSaysThatTheFirstPartStays() {
    var held = Phase.asking.held
    held.typed()
    held.composing = true
    held.key(.text("c"))

    held.key(.cancel)

    #expect(
      held.notices == ["Your text was discarded. The part that sbd \(Self.earlierStays) \(HeldInput.composedDiscarded)"]
    )
    #expect(held.input.isQuiet)
  }

  /// sbd typed the request that Esc found in flight, so the prompt holds it.
  @Test func escDuringARequestForTheRestSaysThatTheFirstPartStaysOnceSbdTyped() {
    var held = Phase.asking.held
    held.typed()
    held.key(.text("c"))
    held.keys([.text("d"), .cancel])

    held.typed()

    #expect(held.notices == ["Your text was discarded. The part that sbd \(Self.earlierStays)"])
  }

  enum Ending: CaseIterable { case esc, deadline }
  enum Answer: CaseIterable { case typed, refused, wait, sbdError, lost, none }

  struct Ended: Sendable, CustomTestStringConvertible {
    var ending: Ending
    var more: Bool

    var testDescription: String { "\(ending)\(more ? " with more text" : "")" }
  }

  /// sbd can already be typing, so the app reports only once it knows. `more` says whether the user typed text after
  /// the request, which is discarded either way.
  @Test(
    arguments: Ending.allCases.flatMap { ending in [true, false].map { Ended(ending: ending, more: $0) } },
    Answer.allCases)
  func endingWithARequestInFlightReportsAfterTheAnswer(_ ended: Ended, answer: Answer) {
    let (ending, more) = (ended.ending, ended.more)
    var held = Phase.asking.held
    let expires = held.now + Self.deadline
    if more { held.key(.text("c")) }
    switch ending {
    case .esc: held.key(.cancel)
    case .deadline: held.advance(to: expires)
    }
    #expect(held.notices.isEmpty)
    #expect(held.input.captures)

    switch answer {
    case .typed: held.typed()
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
      #expect(notice.lowercased().contains("discarded") == more)
    case .refused, .wait:
      #expect(notice.lowercased().contains("discarded"))
      #expect(!notice.contains("in the prompt"))
    case .sbdError: #expect(notice.contains("tmux went away"))
    case .lost, .none: #expect(notice.contains("may be in the prompt"))
    }
    #expect(held.input.isQuiet)
    held.runAMinute()
    #expect(held.sends.count == 1)
    #expect(held.notices.count == 1)
    #expect(held.refreshes == 0)
  }

  /// The model's timer ticks every 100 ms, so a reply can arrive after the deadline and before its tick. The
  /// deadline ended the hold either way, so the text since the request is never sent.
  @Test(arguments: [HeldText.Outcome.typed, .refused, .wait])
  func aReplyAfterTheDeadlineReadsTheSameBeforeAndAfterItsTick(_ outcome: HeldText.Outcome) {
    func run(ticked: Bool) -> Held {
      var held = Phase.asking.held
      held.key(.text("c"))
      held.now += Self.deadline + 10
      if ticked { held.handle(.tick) }
      if outcome == .typed { held.typed() } else { held.reply(outcome, launch: 7, reason: Self.reason) }
      return held
    }

    let late = run(ticked: false)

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
    #expect(run(ticked: false).sends.count == 1)
  }

  /// A reply before the deadline is not late, however close.
  @Test func aTypedReplyJustBeforeTheDeadlineSendsTheRest() {
    var held = Phase.asking.held
    held.key(.text("c"))
    held.now += Self.deadline - 1

    held.typed()

    #expect(held.changes == [.text("ab"), .text("c")])
    #expect(held.notices.isEmpty)
  }

  static let everyKey: [HeldInput.Key] = [.text("z"), .paste("z"), .newline, .delete, .cancel, .other, .click]

  @Test(arguments: everyKey)
  func aKeyAfterEscWithARequestInFlightIsDropped(_ key: HeldInput.Key) {
    var held = Phase.asking.held
    held.key(.cancel)

    held.key(key)
    #expect(held.input.captures)
    held.typed()

    #expect(held.sends.count == 1)
    #expect(held.notices == ["The text is already in the prompt."])
  }

  /// How a hold ends with a notice.
  enum End: CaseIterable {
    case typedAfterEsc, typedAfterTheDeadline, typedAfterEscWithTextLeft, refused, sbdError, lostReply
    case lostReplyAfterTheDeadline, deadlineWhileWaiting, openFailed

    /// A hold at its end, and the notice without a composition.
    fileprivate func ended(composing: Bool) -> Held {
      var held = (self == .openFailed ? Phase.opening : self == .deadlineWhileWaiting ? .waiting : .asking).held
      held.composing = composing
      switch self {
      case .typedAfterEsc:
        held.key(.cancel)
        held.typed()
      case .typedAfterTheDeadline:
        held.now += HeldInputTests.deadline
        held.typed()
      case .typedAfterEscWithTextLeft:
        held.key(.text("c"))
        held.key(.cancel)
        held.typed()
      case .refused: held.reply(.refused, reason: HeldInputTests.reason)
      case .sbdError: held.handle(.replyFailed("tmux failed"))
      case .lostReply: held.handle(.replyFailed(nil))
      case .lostReplyAfterTheDeadline: held.advance(HeldInputTests.deadline + HeldInputTests.lostReply)
      case .deadlineWhileWaiting: held.advance(HeldInputTests.deadline)
      case .openFailed: held.handle(.openFailed("the session is paused"))
      }
      return held
    }
  }

  /// The pane drops the text that an input method still composes whenever a hold ends with a notice. That text was
  /// in no request, so each notice says that it was discarded, whatever else the notice says about the prompt.
  @Test(arguments: End.allCases)
  func aHoldThatEndsWhileTheUserComposesSaysThatTheComposedTextWasDiscarded(_ end: End) throws {
    let plain = end.ended(composing: false)
    let composed = end.ended(composing: true)

    let notice = try #require(plain.notices.first)
    #expect(plain.notices.count == 1 && plain.input.isQuiet)
    #expect(!notice.contains(HeldInput.composedDiscarded))
    #expect(composed.notices == ["\(notice) \(HeldInput.composedDiscarded)"])
    #expect(composed.input.isQuiet)
  }

  @Test func aTypedReplyAfterEscOrTheDeadlineSaysThatTheTextIsInThePrompt() {
    for end in [End.typedAfterEsc, .typedAfterTheDeadline] {
      #expect(end.ended(composing: false).notices == ["The text is already in the prompt."])
    }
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
  }

  /// The quiet second ends at the model's next tick, which can come 100 ms after it.
  @Test func aKeyAfterTheQuietSecondAndBeforeItsTickIsDropped() {
    var held = refused()
    held.now += Self.quiet + 10

    held.key(.text("z"))

    #expect(held.input.captures)
    #expect(held.sends.count == 1)
  }

  @Test func aClickEndsQuiet() {
    var held = refused()

    held.key(.click)

    #expect(!held.input.captures)
  }

  @Test func aListDoesNotEndQuiet() {
    var held = refused()

    held.list(live: true)

    #expect(held.input.isQuiet)
  }

  // MARK: A queued start

  static let hour: Int64 = 60 * 60_000
  static let didNotType = "sbd didn't type your text:"

  /// How a hold came to its request in flight. Only one that waited in the queue keeps its text.
  enum Entrance: CaseIterable {
    case neverQueued, startedQueued, queuedByAReply, queuedByOpen

    static let waited: [Entrance] = [.startedQueued, .queuedByAReply, .queuedByOpen]

    /// A hold with "ab" that waits for the start `Held.queuedAt`, or nil for a hold that never waited.
    fileprivate var inQueue: Held? {
      switch self {
      case .neverQueued: return nil
      case .startedQueued: return Held(queued: "ab")
      case .queuedByAReply:
        var held = Phase.asking.held
        held.replyQueued()
        return held
      case .queuedByOpen:
        var held = Held("ab")
        held.open(queued: Held.queuedAt)
        return held
      }
    }

    /// A hold whose request for "ab" is in flight.
    fileprivate var asking: Held {
      guard var held = inQueue else { return Phase.asking.held }
      held.list(live: false)
      return held
    }

    /// A hold whose prompt holds "ab" and that waits for a list.
    fileprivate var settled: Held {
      var held = asking
      held.typed()
      return held
    }
  }

  @Test func aQueuedHoldSendsNothingAndStaysForAnHour() {
    var held = Held(queued: "ab")

    for _ in 0..<60 { held.advance(Self.hour / 60) }

    #expect(held.input.isQueued)
    #expect(held.input.waitedInQueue)
    #expect(held.input.captures)
    #expect(held.input.text == "ab")
    #expect(held.sends.isEmpty)
    #expect(held.refreshes == 0)
    #expect(held.notices.isEmpty)
    #expect(held.keeps.isEmpty)
  }

  @Test(arguments: edits)
  func aKeyChangesTheTextOfAQueuedHoldAndSendsNothing(_ edit: Named<(key: HeldInput.Key, text: String)>) {
    var held = Held(queued: "ab")

    held.key(edit.value.key)

    #expect(held.input.isQueued)
    #expect(held.input.text == edit.value.text)
    #expect(held.sends.isEmpty)
    #expect(held.notices.isEmpty)
  }

  @Test func escDiscardsTheTextOfAQueuedHold() {
    var held = Held(queued: "ab")

    held.key(.cancel)
    held.key(.text("c"))

    #expect(held.notices == ["Your text was discarded."])
    #expect(held.keeps.isEmpty)
    #expect(held.input.isQuiet)
    held.advance(Self.quiet)
    #expect(!held.input.captures)
    #expect(held.sends.isEmpty)
  }

  /// A click can have sent an `open` before the hold began.
  @Test(arguments: [true, false])
  func anAnswerOfOpenChangesNothingInAQueuedHold(fails: Bool) {
    var held = Held(queued: "ab")
    let before = held

    held.handle(fails ? .openFailed("no room") : .opened(queued: Self.otherStart))

    #expect(held.input == before.input)
    #expect(held.sends.isEmpty)
    #expect(held.notices.isEmpty)
  }

  @Test(arguments: [true, false])
  func aListWithoutTheQueueSendsAtOnceWithAFreshDeadline(live: Bool) throws {
    var held = Held(queued: "ab")
    held.advance(Self.hour)

    held.list(live: live)

    #expect(!held.input.isQueued)
    #expect(held.input.waitedInQueue)
    try #require(held.sends.count == 1)
    #expect(held.sends[0].change == .text("ab"))
    #expect(held.sends[0].launch == nil)
    #expect(held.sends[0].pane == nil)
    #expect(held.sends[0].fromQueue == Held.queuedAt)
    #expect(held.sends[0].expires == held.now + Self.deadline)
  }

  @Test(arguments: [true, false])
  func aListThatStillShowsTheQueueChangesNothing(dialog: Bool) {
    var held = Held(queued: "ab")
    let before = held

    held.list(live: false, dialog: dialog, queued: Held.queuedAt)

    #expect(held.input == before.input)
    #expect(held.sends.isEmpty)
  }

  /// Only a queued reply puts a hold that already asks into the queue.
  @Test(arguments: Phase.allCases)
  func aListThatShowsTheQueueChangesNothingInAnotherPhase(_ phase: Phase) {
    var held = phase.held
    let before = held

    held.list(live: false, queued: Held.queuedAt)

    #expect(held.input == before.input)
    #expect(held.sends == before.sends)
    #expect(held.notices.isEmpty)
  }

  @Test func aStartThatRunsWhileTheUserComposesSendsNothingUntilTheCommit() {
    var held = Held(queued: "ab")
    held.composing = true

    held.list()
    held.advance(5_000)
    #expect(!held.input.isQueued)
    #expect(held.sends.isEmpty)
    held.composing = false
    held.key(.text("に"))

    #expect(held.changes == [.text("abに")])
    #expect(held.sends.first?.fromQueue == Held.queuedAt)
  }

  @Test func aQueuedHoldWithNoTextEndsOnlyWhenClaudeRuns() {
    var held = Held(queued: "a")
    held.key(.delete)
    held.advance(Self.hour)

    held.list(live: false, queued: Held.queuedAt)
    #expect(held.input.isQueued)
    held.list(live: true)

    #expect(!held.input.captures)
    #expect(held.sends.isEmpty)
    #expect(held.notices.isEmpty)
    #expect(held.keeps.isEmpty)
  }

  /// The list can show that the start ran before claude runs.
  @Test func aQueuedHoldWithNoTextStaysUntilClaudeRuns() {
    var held = Held(queued: "a")
    held.key(.delete)

    held.list(live: false)
    #expect(held.input.captures)
    held.key(.text("z"))

    #expect(held.changes == [.text("z")])
    #expect(held.sends.first?.fromQueue == Held.queuedAt)
  }

  /// The launch that the text is for has not happened, so the request after the queue names none. The start can also
  /// queue again.
  @Test func aQueuedReplyPutsTheHoldInTheQueueEachTime() {
    var held = Phase.asking.held

    for round in 1...3 {
      held.replyQueued()
      #expect(held.input.isQueued)
      #expect(held.input.waitedInQueue)
      held.advance(Self.hour)
      #expect(held.sends.count == round)

      held.list(live: false)

      #expect(held.sends.count == round + 1)
      #expect(held.sends.last?.launch == nil)
      #expect(held.sends.last?.fromQueue == Held.queuedAt)
      #expect(held.sends.last?.expires == held.now + Self.deadline)
    }
    #expect(held.notices.isEmpty)
    #expect(held.keeps.isEmpty)
  }

  // MARK: A queued start that `open` or a list names

  /// What follows an `open` whose answer shows that the start waits behind the live cap.
  enum AfterQueuedOpen: CaseIterable {
    case anHour, anHourOfComposing, aListWithTheStart, anotherOpen, aFailedOpen
  }

  /// The start can wait for hours, so the hold has no deadline and sends no request that names no start.
  @Test(arguments: AfterQueuedOpen.allCases)
  func anOpenThatShowsAQueuedStartPutsTheHoldInTheQueue(_ next: AfterQueuedOpen) {
    var held = Held("ab")

    held.open(queued: Held.queuedAt)
    switch next {
    case .anHour: for _ in 0..<60 { held.advance(Self.hour / 60) }
    case .anHourOfComposing:
      held.composing = true
      for _ in 0..<60 { held.advance(Self.hour / 60) }
    case .aListWithTheStart: held.list(live: false, queued: Held.queuedAt)
    case .anotherOpen: held.open()
    case .aFailedOpen: held.handle(.openFailed("no room"))
    }

    #expect(held.input.isQueued)
    #expect(held.input.waitedInQueue)
    #expect(held.input.text == "ab")
    #expect(held.sends.isEmpty)
    #expect(held.notices.isEmpty)
    #expect(held.keeps.isEmpty)
  }

  @Test func escDiscardsTheTextOfAHoldThatOpenPutInTheQueue() {
    var held = Held("ab")
    held.open(queued: Held.queuedAt)

    held.key(.cancel)

    #expect(held.notices == ["Your text was discarded."])
    #expect(held.keeps.isEmpty)
    #expect(held.sends.isEmpty)
  }

  /// An older sbd's answer names no start, and so does the answer for a start that did not queue.
  @Test func anOpenThatShowsNoQueuedStartSendsTheTextWithoutAStart() {
    var held = Held("ab")

    held.open()

    #expect(!held.input.isQueued)
    #expect(!held.input.waitedInQueue)
    #expect(held.changes == [.text("ab")])
    #expect(held.sends.first?.fromQueue == nil)
  }

  static let otherStart = Held.queuedAt + 5

  /// What a list shows of the queue to a hold that waits for the start `Held.queuedAt`.
  enum ListedStart: CaseIterable {
    case theSame, none, another

    var since: Int64? {
      switch self {
      case .theSame: Held.queuedAt
      case .none: nil
      case .another: HeldInputTests.otherStart
      }
    }
  }

  /// Only sbd knows whether the start that the text waited for ran, so the hold asks it and names that start.
  @Test(arguments: Entrance.waited, ListedStart.allCases)
  func aQueuedHoldAsksSbdOnceAListNoLongerShowsItsStart(_ entrance: Entrance, _ listed: ListedStart) throws {
    var held = try #require(entrance.inQueue)
    held.advance(Self.hour)
    let sent = held.sends.count

    held.list(live: false, queued: listed.since)

    guard listed != .theSame else {
      #expect(held.input.isQueued)
      #expect(held.sends.count == sent)
      return
    }
    #expect(!held.input.isQueued)
    #expect(held.input.waitedInQueue)
    try #require(held.sends.count == sent + 1)
    #expect(held.sends.last?.change == .text("ab"))
    #expect(held.sends.last?.fromQueue == Held.queuedAt)
    #expect(held.sends.last?.launch == nil)
    #expect(held.sends.last?.expires == held.now + Self.deadline)
  }

  /// sbd refuses the text of a start that another one replaced, so the user gets it back while the new start waits.
  @Test(arguments: Entrance.waited)
  func theTextOfAStartThatAnotherOneReplacedIsKeptAtOnce(_ entrance: Entrance) throws {
    var held = try #require(entrance.inQueue)
    held.key(.text("c"))

    held.list(live: false, queued: Self.otherStart)
    held.reply(.refused, reason: "claude's start is not the one that your text waited for")

    #expect(held.keeps.map(\.text) == ["abc"])
    #expect(held.keeps.first?.reason.hasPrefix(Self.didNotType) == true)
    #expect(held.notices.isEmpty)
    #expect(held.input.isQuiet)
  }

  /// A list can be wrong about the start. sbd's answer then names the start that waits, and the hold waits for it.
  @Test(arguments: Entrance.waited)
  func aQueuedReplyAfterAListWithAnotherStartPutsTheHoldBackInTheQueue(_ entrance: Entrance) throws {
    var held = try #require(entrance.inQueue)
    held.list(live: false, queued: Self.otherStart)
    let sent = held.sends.count
    #expect(!held.input.isQueued)

    held.replyQueued()
    held.list(live: false, queued: Held.queuedAt)
    held.advance(Self.hour)

    #expect(held.input.isQueued)
    #expect(held.sends.count == sent)
    #expect(held.keeps.isEmpty)
    #expect(held.notices.isEmpty)
  }

  @Test func aListWithAnotherStartSendsNothingWhileTheUserComposes() {
    var held = Held(queued: "ab")
    held.composing = true

    held.list(live: false, queued: Self.otherStart)
    held.advance(5_000)
    #expect(held.sends.isEmpty)
    held.composing = false
    held.key(.text("に"))

    #expect(held.changes == [.text("abに")])
    #expect(held.sends.first?.fromQueue == Held.queuedAt)
  }

  @Test func aQueuedHoldWithNoTextSendsNothingForAnotherStart() {
    var held = Held(queued: "a")
    held.key(.delete)

    held.list(live: false, queued: Self.otherStart)

    #expect(!held.input.isQueued)
    #expect(held.sends.isEmpty)
    #expect(held.input.captures)
    #expect(held.notices.isEmpty)
    #expect(held.keeps.isEmpty)
  }

  /// sbd checks a named launch itself, so only a request without one says that the text waited in the queue.
  @Test(arguments: Entrance.allCases)
  func aRequestSaysThatTheTextWaitedInTheQueueUntilItNamesALaunch(_ entrance: Entrance) {
    var held = entrance.asking
    let waited = entrance != .neverQueued
    #expect(held.sends.last?.fromQueue == (waited ? Held.queuedAt : nil))

    held.reply(.wait)
    held.advance(Self.retry)
    #expect(held.sends.last?.launch == nil)
    #expect(held.sends.last?.fromQueue == (waited ? Held.queuedAt : nil))
    held.reply(.wait, launch: 7)
    held.advance(Self.retry)
    #expect(held.sends.last?.launch == 7)
    #expect(held.sends.last?.fromQueue == nil)
    held.typed()
    held.key(.text("c"))

    #expect(held.sends.last?.change == .text("c"))
    #expect(held.sends.last?.fromQueue == nil)
  }

  // MARK: Kept text

  /// Each way that a hold ends without the user's Esc, while a request for text is in flight or waits.
  enum Loss: CaseIterable {
    case refused, sbdError, lost, deadline, lateRefused, lateWait, lateError, lateLost, noAnswer

    /// Whether the reason starts with the sentence for a refusal and for the deadline.
    var namesTheCause: Bool { [.refused, .deadline, .lateRefused, .lateWait].contains(self) }

    fileprivate func apply(to held: inout Held) throws {
      let expires = try #require(held.sends.last?.expires)
      switch self {
      case .refused, .sbdError, .lost, .deadline: break
      case .lateRefused, .lateWait, .lateError, .lateLost, .noAnswer: held.advance(to: expires)
      }
      #expect(held.keeps.isEmpty)
      #expect(held.notices.isEmpty)
      switch self {
      case .refused, .lateRefused: held.reply(.refused, reason: HeldInputTests.reason)
      case .sbdError, .lateError: held.handle(.replyFailed("tmux went away"))
      case .lost, .lateLost: held.handle(.replyFailed(nil))
      case .deadline:
        held.reply(.wait, launch: 7)
        held.advance(to: expires)
      case .lateWait: held.reply(.wait, launch: 7)
      case .noAnswer:
        held.advance(to: expires + HeldInputTests.lostReply - 1)
        #expect(held.keeps.isEmpty)
        #expect(held.notices.isEmpty)
        held.advance(1)
      }
    }
  }

  struct Asked: Sendable, CustomTestStringConvertible {
    var entrance: Entrance
    /// Whether sbd typed a first part, which claude can have lost since then.
    var earlier: Bool

    var testDescription: String { "\(entrance)\(earlier ? " with an earlier part" : "")" }

    static let all = Entrance.allCases.flatMap { entrance in
      [true, false].map { Asked(entrance: entrance, earlier: $0) }
    }
  }

  @Test(arguments: Asked.all, Loss.allCases)
  func anEndThatTheUserDidNotCauseKeepsAllTextOfAHoldThatWaited(_ asked: Asked, _ loss: Loss) throws {
    let (entrance, earlier) = (asked.entrance, asked.earlier)
    var held = entrance.asking
    held.key(.text("c"))
    if earlier {
      held.typed()
      held.key(.text("d"))
    }

    try loss.apply(to: &held)

    if entrance == .neverQueued {
      #expect(held.keeps.isEmpty)
      #expect(held.notices.count == 1)
    } else {
      #expect(held.keeps.map(\.text) == [earlier ? "abcd" : "abc"])
      #expect(held.keeps.first?.continues == false)
      #expect(held.notices.isEmpty)
      let reason = held.keeps.first?.reason ?? ""
      if loss.namesTheCause { #expect(reason.hasPrefix(Self.didNotType)) }
      if loss == .refused || loss == .lateRefused { #expect(reason.contains(Self.reason)) }
      #expect(!reason.isEmpty)
      #expect(!reason.contains("discarded"))
      #expect(!reason.contains("abc"))
    }
    #expect(held.input.isQuiet)
    let sent = held.sends.count
    held.runAMinute()
    #expect(held.sends.count == sent)
    #expect(!held.input.captures)
  }

  @Test(arguments: Loss.allCases)
  func aKeptReasonSaysThatThePromptMayHoldAnEarlierPart(_ loss: Loss) throws {
    var plain = Entrance.startedQueued.asking
    var partly = Entrance.startedQueued.settled
    partly.key(.text("c"))

    try loss.apply(to: &plain)
    try loss.apply(to: &partly)

    let reason = try #require(partly.keeps.first?.reason)
    #expect(reason != plain.keeps.first?.reason)
    #expect(reason.contains("may"))
    #expect(reason.contains("prompt"))
  }

  /// A Delete takes the character out of the kept text too, although the prompt can still hold it.
  @Test func theKeptTextIsTheTextAsTheUserLastEditedIt() {
    var held = Entrance.startedQueued.asking
    held.keys([.delete, .text("x"), .newline])

    held.reply(.refused, reason: Self.reason)

    #expect(held.keeps.map(\.text) == ["ax\n"])
  }

  // MARK: The deadline of a hold that waited, with a request in flight

  /// A hold that waited, just past its deadline with its request in flight.
  private static func late(_ entrance: Entrance) -> Held {
    var held = entrance.asking
    held.advance(deadline)
    return held
  }

  @Test(arguments: Entrance.waited)
  func theDeadlineDoesNotEndAHoldThatWaitedWhileARequestIsInFlight(_ entrance: Entrance) {
    var held = Self.late(entrance)
    let sent = held.sends.count

    held.keys([.text("c"), .delete, .paste("d\ne")])

    #expect(!held.input.isCancelling)
    #expect(!held.input.isQuiet)
    #expect(held.input.text == "abd\ne")
    #expect(held.sends.count == sent)
    #expect(held.keeps.isEmpty)
    #expect(held.notices.isEmpty)
  }

  @Test(arguments: Entrance.waited)
  func aLateTypedReplySettlesAHoldThatWaited(_ entrance: Entrance) {
    var held = Self.late(entrance)

    held.typed()

    #expect(held.input.isSettled)
    #expect(held.refreshes == 1)
    #expect(held.keeps.isEmpty)
    #expect(held.notices.isEmpty)
    held.list(live: true)
    #expect(!held.input.captures)
  }

  @Test(arguments: Entrance.waited)
  func aLateTypedReplySendsTheRestOfAHoldThatWaited(_ entrance: Entrance) {
    var held = Self.late(entrance)
    held.key(.text("c"))

    held.typed()

    #expect(held.sends.last?.change == .text("c"))
    #expect(held.sends.last?.launch == 7)
    #expect(held.sends.last?.pane == "%1 42")
    #expect(held.sends.last?.expires == held.now + Self.deadline)
    #expect(held.keeps.isEmpty)
    #expect(held.notices.isEmpty)
  }

  @Test(arguments: Entrance.waited, [HeldText.Outcome.refused, .wait])
  func textTypedAfterTheDeadlineIsKeptWithTheRest(_ entrance: Entrance, _ outcome: HeldText.Outcome) {
    var held = Self.late(entrance)
    held.key(.text("c"))

    held.reply(outcome, reason: Self.reason)

    #expect(held.keeps.map(\.text) == ["abc"])
  }

  @Test(arguments: Entrance.waited)
  func aLateQueuedReplyPutsTheHoldBackInTheQueue(_ entrance: Entrance) {
    var held = Self.late(entrance)
    let sent = held.sends.count

    held.replyQueued()
    held.advance(Self.hour)

    #expect(held.input.isQueued)
    #expect(held.input.text == "ab")
    #expect(held.sends.count == sent)
    #expect(held.keeps.isEmpty)
    #expect(held.notices.isEmpty)
  }

  /// sbd typed nothing and the start still waits, so the hold goes into the queue also when it had not waited before.
  @Test func aLateQueuedReplyPutsAHoldThatNeverWaitedInTheQueue() {
    var held = Phase.asking.held
    held.advance(Self.deadline)

    held.replyQueued()

    #expect(held.input.isQueued)
    #expect(held.input.waitedInQueue)
    #expect(held.input.text == "ab")
    #expect(held.notices.isEmpty)
    #expect(held.keeps.isEmpty)
  }

  // MARK: A queued start that ran before the hold knew of it

  /// What sbd answers about a claude that a queued start ran, and what then ends the hold.
  fileprivate static let ranFromTheQueue: [Named<@Sendable (inout Held) -> Void>] = [
    Named("refused") { $0.reply(.refused, reason: reason, queued: Held.queuedAt) },
    Named("waits, then the deadline") {
      $0.reply(.wait, launch: 7, queued: Held.queuedAt)
      $0.advance(deadline)
    },
    Named("typed, then claude stopped") {
      $0.reply(.typed, launch: 7, pane: "%1 42", queued: Held.queuedAt)
      $0.list(live: false)
    },
  ]

  @Test(arguments: ranFromTheQueue, [false, true])
  fileprivate func aReplyFromAClaudeThatAQueuedStartRanKeepsTheText(
    _ end: Named<@Sendable (inout Held) -> Void>, late: Bool
  ) {
    var held = Phase.asking.held
    if late { held.advance(Self.deadline) }

    end.value(&held)

    #expect(held.keeps.map(\.text) == ["ab"])
    #expect(held.notices.isEmpty)
    #expect(!held.input.isQueued)
  }

  @Test func escStillDiscardsWhenTheReplySaysThatTheStartWasQueued() {
    var held = Phase.asking.held
    held.key(.cancel)

    held.reply(.refused, reason: Self.reason, queued: Held.queuedAt)

    #expect(held.keeps.isEmpty)
    #expect(held.notices == ["Your text was discarded."])
  }

  /// The hold goes on when the start turns out to be queued, so it must not lack what the user typed meanwhile.
  @Test func keysWhileALateReplyIsAwaitedStayInAHoldThatThenQueues() {
    var held = Phase.asking.held
    held.advance(Self.deadline)
    held.keys([.text("cde"), .delete, .newline])

    held.replyQueued()

    #expect(held.input.isQueued)
    #expect(held.input.text == "abcd\n")
  }

  @Test func escWhileALateReplyIsAwaitedStillDiscards() {
    var held = Phase.asking.held
    held.advance(Self.deadline)
    held.key(.cancel)

    held.replyQueued()

    #expect(held.notices == ["Your text was discarded."])
    #expect(!held.input.isQueued)
  }

  /// claude can have stopped right after sbd typed. Only a list says so, and a slow refresh takes longer than the
  /// time that a hold otherwise waits for one.
  @Test func aHoldThatWaitedStaysUntilAListShowsWhetherItsTextIsLost() {
    var held = Entrance.startedQueued.settled
    held.advance(10 * Self.settled)
    #expect(held.input.captures)

    held.list(live: false)

    #expect(held.keeps.map(\.text) == ["ab"])
  }

  /// The user deleted what sbd typed and composes new text, so the hold's own text is empty when it ends.
  @Test func textComposedInAnEmptiedPromptIsKept() {
    var held = Entrance.startedQueued.settled
    held.keys([.delete, .delete])
    held.advance(0)
    held.composing = true

    held.reply(.refused, reason: Self.reason)
    #expect(held.notices.isEmpty)
    held.composing = false
    held.key(.text("に"))

    #expect(held.keeps.map(\.text) == ["に"])
    #expect(held.keeps.first?.reason.contains(Self.reason) == true)
  }

  /// The hold has no text to hand back, and claude's prompt can still hold what the user deleted.
  @Test func aRefusedDeleteOfAllTheTextSaysThatThePromptMayHoldIt() {
    var held = Entrance.startedQueued.settled
    held.keys([.delete, .delete])
    held.advance(0)

    held.reply(.refused, reason: Self.reason)

    #expect(held.keeps.isEmpty)
    #expect(held.notices.count == 1)
    #expect(held.notices.first?.contains(Self.reason) == true)
    #expect(held.notices.first?.contains("may already hold some of it") == true)
  }

  /// What the user does with a composition that was under way when sbd refused to delete the hold's last text.
  enum Composition: CaseIterable {
    case commits, isCancelled, goesOn, isCancelledBeforeAClick
  }

  /// The hold has no text to hand back, so only the reason tells the user that the prompt can still hold the text.
  /// A notice would drop the composed text, which the hold keeps once the user commits it.
  @Test(arguments: [Loss.refused, .sbdError, .lost], Composition.allCases)
  func aFailedDeleteOfAllTheTextSaysWhyAtOnceWhileTheUserComposes(_ loss: Loss, _ composition: Composition) throws {
    var held = Entrance.startedQueued.settled
    held.keys([.delete, .delete])
    held.advance(0)
    held.composing = true

    try loss.apply(to: &held)

    #expect(held.notices.isEmpty)
    try #require(held.hints.count == 1)
    #expect(held.hints[0].contains("may already hold some of it"))
    if loss == .refused { #expect(held.hints[0].contains(Self.reason)) }
    #expect(!held.hints[0].contains(HeldInput.composedDiscarded))
    switch composition {
    case .commits:
      held.composing = false
      held.key(.text("に"))
      #expect(held.keeps.map(\.text) == ["に"])
      #expect(held.keeps.first?.reason == held.hints[0])
    case .isCancelled:
      held.composing = false
      held.key(.cancel)
      held.advance(Self.quiet)
      #expect(!held.input.captures)
      #expect(held.keeps.isEmpty)
    case .goesOn:
      held.advance(5 * Self.quiet)
      #expect(held.input.captures)
      #expect(held.keeps.isEmpty)
    case .isCancelledBeforeAClick:
      held.composing = false
      held.key(.click)
      #expect(!held.input.captures)
      #expect(held.keeps.isEmpty)
    }
    #expect(held.hints.count == 1)
    #expect(held.notices.isEmpty)
  }

  /// The model's timer ticks every 100 ms, so a reply can arrive after the deadline and before its tick.
  @Test(arguments: [
    HeldText.Reply(outcome: .typed, launch: 7, pane: "%1 42"), .init(outcome: .wait, launch: 7),
    .init(outcome: .refused, reason: reason), .init(outcome: .wait, queued: Held.queuedAt),
  ])
  func aLateReplyToAHoldThatWaitedReadsTheSameBeforeAndAfterItsTick(_ reply: HeldText.Reply) {
    func run(ticked: Bool) -> Held {
      var held = Entrance.startedQueued.asking
      held.key(.text("c"))
      held.now += Self.deadline + 10
      if ticked { held.handle(.tick) }
      held.handle(.reply(reply))
      return held
    }

    let (early, late) = (run(ticked: false), run(ticked: true))

    #expect(early.input == late.input)
    #expect(early.keeps == late.keeps)
    #expect(early.sends == late.sends)
    #expect(early.notices == late.notices)
  }

  // MARK: Esc in a hold that waited

  /// Esc is the user's own discard, before and after the deadline, whatever sbd then answers.
  @Test(arguments: [true, false], Answer.allCases)
  func escNeverKeepsText(late: Bool, _ answer: Answer) throws {
    var held = late ? Self.late(.startedQueued) : Entrance.startedQueued.asking
    let expires = try #require(held.sends.last?.expires)
    held.keys([.text("c"), .cancel])

    switch answer {
    case .typed: held.typed()
    case .refused: held.reply(.refused, reason: Self.reason)
    case .wait: held.reply(.wait, launch: 7)
    case .sbdError: held.handle(.replyFailed("tmux went away"))
    case .lost: held.handle(.replyFailed(nil))
    case .none: held.advance(to: expires + Self.lostReply)
    }
    held.key(.text("d"))

    #expect(held.keeps.isEmpty)
    #expect(held.notices.count == 1)
    #expect(held.input.isQuiet)
  }

  /// The prompt never got the text, so a start that queued must not bring the hold back.
  @Test(arguments: [true, false])
  func aQueuedReplyAfterEscDiscards(late: Bool) {
    var held = late ? Self.late(.startedQueued) : Phase.asking.held
    held.key(.cancel)

    held.replyQueued()

    #expect(!held.input.isQueued)
    #expect(held.input.isQuiet)
    #expect(held.notices == ["Your text was discarded."])
    #expect(held.keeps.isEmpty)
  }

  // MARK: Lists after sbd typed for a hold that waited

  @Test(arguments: Entrance.waited)
  func aStopAfterTheTextReachedThePromptKeepsTheText(_ entrance: Entrance) {
    var held = entrance.settled

    held.list(live: false)

    #expect(held.keeps.map(\.text) == ["ab"])
    #expect(held.keeps.first?.continues == false)
    #expect(held.keeps.first?.reason.isEmpty == false)
    #expect(held.notices.isEmpty)
  }

  @Test func aStopAfterTheUserEmptiedThePromptKeepsNothing() {
    var held = Entrance.startedQueued.settled
    held.keys([.delete, .delete])
    held.typeEverything()

    held.list(live: false)

    #expect(!held.input.captures)
    #expect(held.keeps.isEmpty)
    #expect(held.notices.isEmpty)
  }

  @Test func aRunningClaudeAfterTypedKeepsNothing() {
    var held = Entrance.startedQueued.settled

    held.list(live: true)

    #expect(!held.input.captures)
    #expect(held.keeps.isEmpty)
    #expect(held.notices.isEmpty)
  }

  /// The prompt holds the first text, so only what the user types at the dialog has nowhere to go. A real pane sends
  /// an empty text before the text of each key.
  @Test(arguments: Entrance.allCases)
  func textTypedAtADialogThatEndedASettledHoldIsKeptOnlyWhenTheHoldWaited(_ entrance: Entrance) {
    var held = entrance.settled
    held.list(live: true, dialog: true)
    #expect(held.input.isQuiet)
    #expect(held.keeps.isEmpty)
    let sent = held.sends.count

    held.keys([.text(""), .text("y"), .text(""), .paste("z\r\n\u{1B}w")])

    if entrance == .neverQueued {
      #expect(held.keeps.isEmpty)
    } else {
      #expect(held.keeps.map(\.text) == ["y", "z\nw"])
      #expect(held.keeps.map(\.continues) == [false, true])
      #expect(held.keeps.allSatisfy { $0.reason.contains("dialog") })
    }
    #expect(held.notices.isEmpty)
    #expect(held.sends.count == sent)
  }

  /// The hold has no text when the dialog shows, but the user can still be typing.
  @Test func textTypedAtADialogThatEndedAnEmptyHoldThatWaitedIsKept() {
    var held = Held(queued: "a")
    held.key(.delete)

    held.list(live: true, dialog: true)
    held.key(.text("y"))

    #expect(held.keeps.map(\.text) == ["y"])
    #expect(held.keeps.first?.continues == false)
    #expect(held.sends.isEmpty)
  }

  // MARK: Quiet after kept text

  /// A hold whose text "ab" was kept, and that now swallows the rest of what the user types.
  private static func kept() -> Held {
    var held = Entrance.startedQueued.asking
    held.reply(.refused, reason: reason)
    return held
  }

  @Test(arguments: [
    Named("text", (HeldInput.Key.text("c\r\u{1B}"), "c\n")), Named("a paste", (.paste("c\r\nd"), "c\nd")),
    Named("Shift+Return", (.newline, "\n")),
  ])
  func textInQuietGoesOnFromTheKeptText(_ row: Named<(HeldInput.Key, String)>) {
    var held = Self.kept()
    held.advance(900)

    held.key(row.value.0)

    #expect(held.keeps.map(\.text) == ["ab", row.value.1])
    #expect(held.keeps.map(\.continues) == [false, true])
    held.advance(Self.quiet - 1)
    #expect(held.input.captures)
    held.advance(1)
    #expect(!held.input.captures)
    #expect(held.notices.isEmpty)
  }

  @Test(arguments: [HeldInput.Key.delete, .cancel, .other, .text("")])
  func aKeyWithoutTextInQuietLeavesTheKeptTextAlone(_ key: HeldInput.Key) {
    var held = Self.kept()

    held.key(key)

    #expect(held.keeps.map(\.text) == ["ab"])
    #expect(held.notices.isEmpty)
    #expect(held.input.captures)
  }

  @Test func aClickEndsQuietAfterKeptText() {
    var held = Self.kept()

    held.key(.click)

    #expect(!held.input.captures)
    #expect(held.keeps.map(\.text) == ["ab"])
  }

  /// The composition can begin before the text is kept or during quiet. Its commit belongs to the kept text.
  @Test(arguments: [true, false])
  func quietAfterKeptTextLastsUntilTheUserCommits(composingBefore: Bool) {
    var held = Entrance.startedQueued.asking
    held.composing = composingBefore
    held.reply(.refused, reason: Self.reason)
    held.composing = true

    held.advance(500)
    held.advance(5 * Self.quiet)
    #expect(held.input.captures)
    held.composing = false
    held.key(.text("に"))

    #expect(held.keeps.map(\.text) == ["ab", "に"])
    #expect(held.keeps.map(\.continues) == [false, true])
    #expect(held.keeps.allSatisfy { !$0.reason.contains(HeldInput.composedDiscarded) })
    #expect(held.notices.isEmpty)
    held.advance(Self.quiet)
    #expect(!held.input.captures)
  }

  @Test func aClickWhileTheUserComposesDoesNotEndQuietAfterKeptText() {
    var held = Self.kept()
    held.composing = true

    held.key(.click)
    #expect(held.input.captures)
    held.composing = false
    held.key(.text("に"))

    #expect(held.keeps.map(\.text) == ["ab", "に"])
  }

  @Test func quietAfterKeptTextEndsWhenTheUserCancelsTheComposition() {
    var held = Self.kept()
    held.composing = true
    held.advance(5 * Self.quiet)
    held.composing = false

    held.advance(Self.quiet)

    #expect(!held.input.captures)
    #expect(held.keeps.map(\.text) == ["ab"])
  }
}
