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
      case .discarded: break
      case .dropComposed: composing = false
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
    _ outcome: HeldText.Outcome, launch: Int64? = nil, reason: String? = nil
  ) {
    handle(.reply(HeldText.Reply(outcome: outcome, launch: launch, reason: reason)))
  }

  /// Answers the request in flight as an sbd that typed it. A Delete removes one character from the prompt.
  mutating func typed(launch: Int64? = 7, pane: String = "%1 42") {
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

  /// `launch` is nil for a list from an sbd that doesn't send it.
  mutating func list(live: Bool = true, dialog: Bool = false, queued: Int64? = nil, launch: Int64? = nil) {
    handle(.listed(live: live, dialog: dialog, queued: queued, launch: launch))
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
    #expect(held.notices.allSatisfy { $0 == HeldInput.keyDidNothing })
  }

  /// A message that arrived during the hold waits for it, so text for a prompt that sbd emptied again still names
  /// the pane, and sbd does not make it wait for that message.
  @Test func textAfterEveryCharacterWasDeletedStillNamesThePane() {
    var held = Phase.asking.held
    held.keys([.delete, .delete])
    held.typeEverything()
    #expect(held.prompt.isEmpty)
    held.key(.cancel)
    #expect(held.notices == [HeldInput.keyDidNothing])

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

    #expect(held.keeps.map(\.text) == ["ab"])
    #expect(held.notices.isEmpty)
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
    held.list(live: false)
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

  /// The keys that the user still types must not answer the dialog.
  @Test(arguments: [true, false])
  func aSettledHoldGoesQuietWhenTheListShowsADialog(live: Bool) {
    var held = Self.settledHold()

    held.list(live: live, dialog: true)
    held.key(.text("y"))

    #expect(held.input.isQuiet)
    #expect(held.notices.isEmpty)
    #expect(held.sends.count == 1)
    held.list(live: false)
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
      #expect(held.keeps.first?.reason.contains("may be lost") == true)
    }
  }

  /// A settled hold whose prompt the user emptied again, so that no stop can lose anything.
  private static func emptiedHold() -> Held {
    var held = settledHold()
    held.keys([.delete, .delete])
    held.typeEverything()
    return held
  }

  @Test func aCancelledCompositionInAnEmptiedPromptStillEndsAfterFiveSecondsWithoutAList() {
    var held = Self.emptiedHold()
    held.composing = true
    held.advance(Self.settled + 1_000)
    held.composing = false

    held.advance(Self.settled - 1)
    #expect(held.input.captures)
    held.advance(1)

    #expect(!held.input.captures)
  }

  @Test func aSettledHoldWithAnEmptiedPromptEndsAfterFiveSecondsWithoutAList() {
    var held = Self.emptiedHold()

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
    #expect(held.notices == [HeldInput.keyDidNothing])
    #expect(held.sends.count == 1)
  }

  @Test(arguments: [HeldInput.Key.click, .newline, .text("c"), .text(""), .delete])
  func aKeyThatASettledHoldTakesSaysNothing(_ key: HeldInput.Key) {
    var held = Self.settledHold()

    held.key(key)

    #expect(held.input.captures)
    #expect(held.notices.isEmpty)
  }

  /// The overlay already says there that Return won't send the text.
  @Test(arguments: Phase.allCases)
  func aKeyThatAHoldWithTextToTypeDropsSaysNothing(_ phase: Phase) {
    var held = phase.held

    held.key(.other)

    #expect(held.notices.isEmpty)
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

  @Test func aFailedOpenKeepsTheTextAndGivesItsReason() {
    var held = Held()

    held.handle(.openFailed("the session is paused"))

    #expect(held.keeps.map(\.text) == ["ab"])
    #expect(held.keeps.first?.reason == "\(Self.didNotType) claude didn't start: the session is paused.")
    #expect(held.notices.isEmpty)
    #expect(held.input.isQuiet)
    held.runAMinute()
    #expect(held.sends.isEmpty)
  }

  // MARK: Discards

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

  /// claude can have stopped or started again, and the app gets only a sentence from sbd.
  @Test func escDuringARefusedRequestForTheRestSaysThatTheFirstPartMayBeLost() {
    var held = Phase.asking.held
    held.typed()
    held.key(.text("c"))
    held.key(.cancel)

    held.reply(.refused, reason: Self.reason)

    #expect(held.notices == ["Your text was discarded. The part that sbd \(Self.earlierMayBeLost)"])
    #expect(held.keeps.isEmpty)
  }

  /// What becomes of the request in flight.
  enum Answer: CaseIterable {
    case typed, refused, wait, sbdError, lost, none

    fileprivate func apply(to held: inout Held) {
      switch self {
      case .typed: held.typed()
      case .refused: held.reply(.refused, reason: HeldInputTests.reason)
      case .wait: held.reply(.wait, launch: 7)
      case .sbdError: held.handle(.replyFailed("tmux went away"))
      case .lost: held.handle(.replyFailed(nil))
      case .none:
        guard let expires = held.sends.last?.expires else {
          Issue.record("no request to wait for")
          return
        }
        held.advance(to: expires + HeldInputTests.lostReply)
      }
    }
  }

  /// sbd can already be typing, so the app reports only once it knows. `more` says whether the user typed text after
  /// the request, which is discarded either way.
  @Test(arguments: [true, false], Answer.allCases)
  func escWithARequestInFlightReportsAfterTheAnswer(more: Bool, answer: Answer) {
    var held = Phase.asking.held
    let expires = held.now + Self.deadline
    if more { held.key(.text("c")) }
    held.key(.cancel)
    #expect(held.notices.isEmpty)
    #expect(held.input.captures)

    if answer == .none {
      held.advance(to: expires + Self.lostReply - 1)
      #expect(held.notices.isEmpty)
      #expect(held.input.captures)
    }
    answer.apply(to: &held)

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

    let (early, late) = (run(ticked: false), run(ticked: true))
    #expect(early.input == late.input)
    #expect(early.sends == late.sends)
    #expect(early.notices == late.notices)
    #expect(early.keeps.isEmpty && late.keeps.isEmpty)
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

  static let afterDiscard = "You typed this right after you discarded your text, so the app kept it."
  static let notListed = "The app had not seen yet whether claude runs, so it kept this text."

  /// Keys that a hold without text of its own hands back, and the text that each one types.
  static let textKeys: [Named<(key: HeldInput.Key, text: String)>] = [
    Named("text", (.text("c\r\u{1B}"), "c\n")), Named("a paste", (.paste("c\r\nd"), "c\nd")),
    Named("Shift+Return", (.newline, "\n")),
  ]

  static let keysWithoutText: [HeldInput.Key] = [.delete, .cancel, .other, .text("")]

  /// Each key after a discard, and what the hold hands back for it.
  static let laterKeys: [Named<(key: HeldInput.Key, kept: [String])>] =
    textKeys.map { Named($0.testDescription, ($0.value.key, [$0.value.text])) }
    + keysWithoutText.map { Named("\($0)", ($0, [])) }

  private func expectKeptAfterDiscard(
    _ held: Held, _ texts: [String], sourceLocation: SourceLocation = #_sourceLocation
  ) {
    let expected = texts.enumerated().map { Held.Kept(text: $1, reason: Self.afterDiscard, continues: $0 > 0) }
    #expect(held.keeps == expected, sourceLocation: sourceLocation)
  }

  @Test(arguments: laterKeys + [Named("a click", (.click, []))])
  func aKeyAfterEscWithARequestInFlightIsKeptAndNeverSent(_ row: Named<(key: HeldInput.Key, kept: [String])>) {
    var held = Phase.asking.held
    held.key(.cancel)

    held.key(row.value.key)
    #expect(held.input.isCancelling)
    held.typed()

    expectKeptAfterDiscard(held, row.value.kept)
    #expect(held.sends.count == 1)
    #expect(held.notices == ["The text is already in the prompt."])
  }

  /// How the user's Esc ends a hold. No other end discards text.
  enum EscEnd: CaseIterable {
    case typed, typedWithTextLeft, refused, sbdError, lostReply, noAnswer, beforeOpen, whileWaiting

    /// The hold right after the key. The pane drops the text that the user composed until then.
    fileprivate func cancelled(composing: Bool) -> Held {
      var held = (self == .beforeOpen ? Phase.opening : self == .whileWaiting ? .waiting : .asking).held
      held.composing = composing
      if self == .typedWithTextLeft { held.key(.text("c")) }
      held.key(.cancel)
      return held
    }

    fileprivate func answer(_ held: inout Held) {
      switch self {
      case .typed, .typedWithTextLeft: Answer.typed.apply(to: &held)
      case .refused: Answer.refused.apply(to: &held)
      case .sbdError: Answer.sbdError.apply(to: &held)
      case .lostReply: Answer.lost.apply(to: &held)
      case .noAnswer: Answer.none.apply(to: &held)
      case .beforeOpen, .whileWaiting: break
      }
    }

    fileprivate func ended(composing: Bool) -> Held {
      var held = cancelled(composing: composing)
      answer(&held)
      return held
    }
  }

  /// The composed text was in no request, so each notice says that it was discarded, also one that waits for sbd's
  /// answer, whatever else the notice says about the prompt.
  @Test(arguments: EscEnd.allCases)
  func escWhileTheUserComposesSaysThatTheComposedTextWasDiscarded(_ end: EscEnd) throws {
    let plain = end.ended(composing: false)
    let composed = end.ended(composing: true)

    let notice = try #require(plain.notices.first)
    #expect(plain.notices.count == 1 && plain.input.isQuiet)
    #expect(!notice.contains(HeldInput.composedDiscarded))
    #expect(composed.notices == ["\(notice) \(HeldInput.composedDiscarded)"])
    #expect(composed.input.isQuiet)
    #expect(plain.keeps.isEmpty && composed.keeps.isEmpty)
  }

  /// A composition that begins after the key is new text, whether sbd has answered or not. `composedBefore` says that
  /// another one was under way at the key.
  @Test(arguments: EscEnd.allCases, [true, false])
  func aCompositionThatBeginsAfterEscLastsUntilItsCommitIsKept(_ end: EscEnd, composedBefore: Bool) {
    let reference = end.ended(composing: false)
    var held = end.cancelled(composing: composedBefore)
    held.composing = true

    end.answer(&held)
    held.list(live: false)
    held.advance(5 * Self.quiet)
    #expect(held.input.isQuiet)
    held.composing = false
    held.key(.text("に"))

    expectKeptAfterDiscard(held, ["に"])
    #expect(
      held.notices
        == reference.notices.map { composedBefore ? "\($0) \(HeldInput.composedDiscarded)" : $0 })
    #expect(held.sends == reference.sends)
    held.advance(Self.quiet)
    #expect(!held.input.captures)
  }

  @Test(arguments: EscEnd.allCases, [true, false])
  func aSecondCancelDropsTheCompositionThatBeganAfterTheFirst(_ end: EscEnd, answered: Bool) {
    var held = end.cancelled(composing: false)
    if answered { end.answer(&held) }
    held.composing = true
    let before = held

    held.key(.cancel)

    #expect(!held.composing)
    #expect(held.input.captures)
    #expect(held.keeps.isEmpty)
    #expect(held.notices == before.notices)
    #expect(held.sends == before.sends)
  }

  // MARK: Quiet

  private func discarded() -> Held {
    var held = Phase.waiting.held
    held.key(.cancel)
    held.list(live: false)
    return held
  }

  /// What the user still types must not reach the pane, where a dialog could read it.
  @Test func quietEndsOneSecondAfterTheDiscard() {
    var held = discarded()

    held.advance(Self.quiet - 1)
    #expect(held.input.captures)
    held.advance(1)

    #expect(!held.input.captures)
  }

  @Test(arguments: laterKeys)
  func eachKeyInQuietKeepsItsTextAndStartsTheSecondAgain(_ row: Named<(key: HeldInput.Key, kept: [String])>) {
    var held = discarded()
    let before = held

    held.advance(900)
    held.key(row.value.key)
    held.advance(Self.quiet - 1)
    #expect(held.input.captures)
    held.advance(1)

    #expect(!held.input.captures)
    expectKeptAfterDiscard(held, row.value.kept)
    #expect(held.sends == before.sends)
    #expect(held.notices == before.notices)
  }

  @Test(arguments: keysWithoutText)
  func aKeyWithoutTextLeavesTheTextKeptAfterADiscardAlone(_ key: HeldInput.Key) {
    var held = discarded()

    held.keys([.text("d"), key, .text("e")])

    expectKeptAfterDiscard(held, ["d", "e"])
    #expect(held.notices.count == 1)
  }

  /// The quiet second ends at the model's next tick, which can come 100 ms after it.
  @Test(arguments: laterKeys)
  func aKeyAfterTheQuietSecondAndBeforeItsTickIsKept(_ row: Named<(key: HeldInput.Key, kept: [String])>) {
    var held = discarded()
    held.now += Self.quiet + 10

    held.key(row.value.key)

    expectKeptAfterDiscard(held, row.value.kept)
    #expect(held.input.captures)
    #expect(held.sends.count == 1)
  }

  @Test func aClickEndsQuiet() {
    var held = discarded()

    held.key(.click)

    #expect(!held.input.captures)
  }

  @Test func aListDoesNotEndQuiet() {
    var held = discarded()

    held.list(live: true)

    #expect(held.input.isQuiet)
  }

  // MARK: Dismissed

  /// How a hold went quiet.
  enum QuietStart: CaseIterable {
    case refused, discarded

    fileprivate var held: Held {
      var held = (self == .refused ? Phase.asking : .waiting).held
      if self == .refused { held.reply(.refused, reason: HeldInputTests.reason) } else { held.key(.cancel) }
      return held
    }
  }

  /// What ends a quiet hold, once a new list has arrived too.
  enum QuietEnd: CaseIterable {
    case dismiss, click, pause

    fileprivate func apply(to held: inout Held) {
      switch self {
      case .dismiss: held.handle(.dismissed)
      case .click: held.key(.click)
      case .pause: held.advance(HeldInputTests.quiet)
      }
    }
  }

  nonisolated static let quietEnds = QuietStart.allCases.flatMap { start in
    QuietEnd.allCases.map { Named("\(start), \($0)", (start: start, end: $0)) }
  }

  @Test(arguments: quietEnds, [true, false])
  func aQuietHoldEndsOnceANewListAndItsEndCame(_ row: Named<(start: QuietStart, end: QuietEnd)>, listFirst: Bool) {
    var held = row.value.start.held

    if listFirst { held.list(live: false) } else { row.value.end.apply(to: &held) }
    #expect(held.input.isQuiet)
    if listFirst { row.value.end.apply(to: &held) } else { held.list(live: false) }

    #expect(!held.input.captures)
  }

  /// The app's last list can show a claude that has stopped since, and its pane would lose the key.
  @Test(arguments: quietEnds, [0, quiet, hour])
  func textTypedBeforeTheNextListIsKept(_ row: Named<(start: QuietStart, end: QuietEnd)>, later: Int64) {
    var held = row.value.start.held
    let before = held.keeps.count
    row.value.end.apply(to: &held)
    held.advance(later)

    held.key(.text("n"))
    held.key(.text("ew"))

    #expect(held.keeps.dropFirst(before).map(\.text) == ["n", "ew"])
    held.list(live: true)
    held.advance(Self.quiet)
    #expect(!held.input.captures)
  }

  /// The later text goes on from what the user typed right after the discard, if anything.
  @Test(arguments: QuietEnd.allCases, [true, false])
  func theReasonForTextTypedLaterAfterADiscardNamesTheMissingList(_ end: QuietEnd, typedBefore: Bool) {
    var held = QuietStart.discarded.held
    if typedBefore { held.key(.text("old")) }
    end.apply(to: &held)

    held.key(.text("new"))

    #expect(held.keeps.count == (typedBefore ? 2 : 1))
    #expect(held.keeps.last == Held.Kept(text: "new", reason: Self.notListed, continues: typedBefore))
  }

  nonisolated static let compositionEnds: [Named<(key: HeldInput.Key, listFirst: Bool)>] = [true, false].flatMap {
    [
      Named("a commit, list first: \($0)", (.text("に"), $0)), Named("a cancel, list first: \($0)", (.text(""), $0)),
      Named("a Ctrl-C, list first: \($0)", (.cancel, $0)),
    ]
  }

  /// Whatever ends the composition, the key after it goes to the terminal.
  @Test(arguments: quietEnds.filter { $0.value.end != .pause }, compositionEnds)
  func aReleasedHoldLastsUntilTheCompositionEnds(
    _ row: Named<(start: QuietStart, end: QuietEnd)>, _ composition: Named<(key: HeldInput.Key, listFirst: Bool)>
  ) {
    let (key, listFirst) = composition.value
    var held = row.value.start.held
    let before = held.keeps.count
    held.composing = true
    if listFirst { held.list(live: true) }
    row.value.end.apply(to: &held)
    if !listFirst { held.list(live: true) }
    held.advance(Self.hour)
    #expect(held.input.isQuiet)

    // The pane ends the composition before it gives the hold a commit or an Esc. Ctrl-C leaves that to the hold.
    if key != .cancel { held.composing = false }
    held.key(key)

    #expect(held.keeps.dropFirst(before).map(\.text) == (key == .text("に") ? ["に"] : []))
    #expect(!held.composing)
    #expect(!held.input.captures)
  }

  /// How the user released a hold if at all, whether a new list came, whether the hold lasts after a Ctrl-C over the
  /// composition, and the reason for the text that comes next.
  nonisolated static let cancelledCompositions: [Named<(end: QuietEnd?, listed: Bool, lasts: Bool, reason: String)>] = [
    Named("dismissed, listed", (.dismiss, true, false, "")), Named("clicked, listed", (.click, true, false, "")),
    Named("dismissed, no list", (.dismiss, false, true, notListed)),
    Named("clicked, no list", (.click, false, true, notListed)),
    Named("not released, listed", (nil, true, true, afterDiscard)),
    Named("not released, no list", (nil, false, true, afterDiscard)),
  ]

  /// The hold is where a tick right after the Ctrl-C would leave it, so the next key meets no hold that only waits
  /// for that tick.
  @Test(arguments: cancelledCompositions)
  func aCtrlCOverTheCompositionLeavesAQuietHoldAsATickWould(
    _ row: Named<(end: QuietEnd?, listed: Bool, lasts: Bool, reason: String)>
  ) {
    let (end, listed, lasts, reason) = row.value
    var held = QuietStart.discarded.held
    held.composing = true
    if listed { held.list(live: true) }
    end?.apply(to: &held)
    held.advance(Self.hour)

    held.key(.cancel)
    var ticked = held
    ticked.advance(0)

    #expect(!held.composing)
    #expect(held.input.captures == lasts)
    #expect(held.input == ticked.input)
    held.key(.text("new"))
    #expect(held.keeps == (lasts ? [Held.Kept(text: "new", reason: reason, continues: false)] : []))
  }

  @Test(arguments: [Phase.opening, .waiting, .asking])
  func aDismissChangesNothingWhileTheHoldHasTextToType(_ phase: Phase) {
    var held = phase.held
    let before = held.input

    held.handle(.dismissed)
    held.list(live: false)

    #expect(held.input == before)
  }

  // MARK: A queued start

  static let hour: Int64 = 60 * 60_000
  static let didNotType = "sbd didn't type your text:"

  /// How a hold came to its request in flight. What the app knew of the queue never decides whether text is kept.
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
    fileprivate var settled: Held { settled(launch: 7) }

    /// `launch` is what sbd's reply names.
    fileprivate func settled(launch: Int64?) -> Held {
      var held = asking
      held.typed(launch: launch)
      return held
    }
  }

  @Test func aQueuedHoldSendsNothingAndStaysForAnHour() {
    var held = Held(queued: "ab")

    for _ in 0..<60 { held.advance(Self.hour / 60) }

    #expect(held.input.isQueued)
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
    expectKeptAfterDiscard(held, ["c"])
    #expect(held.input.isQuiet)
    held.list(live: false)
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
  func anEndThatTheUserDidNotCauseKeepsAllText(_ asked: Asked, _ loss: Loss) throws {
    let (entrance, earlier) = (asked.entrance, asked.earlier)
    var held = entrance.asking
    held.key(.text("c"))
    if earlier {
      held.typed()
      held.key(.text("d"))
    }

    try loss.apply(to: &held)

    #expect(held.keeps.map(\.text) == [earlier ? "abcd" : "abc"])
    #expect(held.keeps.first?.continues == false)
    #expect(held.notices.isEmpty)
    let reason = held.keeps.first?.reason ?? ""
    if loss.namesTheCause { #expect(reason.hasPrefix(Self.didNotType)) }
    if loss == .refused || loss == .lateRefused { #expect(reason.contains(Self.reason)) }
    #expect(!reason.isEmpty)
    #expect(!reason.contains("discarded"))
    #expect(!reason.contains("abc"))
    #expect(held.input.isQuiet)
    let sent = held.sends.count
    held.runAMinute()
    #expect(held.sends.count == sent)
    #expect(held.input.captures)
    held.list(live: false)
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

  // MARK: The deadline with a request in flight

  /// A hold just past its deadline with its request in flight.
  private static func late(_ entrance: Entrance) -> Held {
    var held = entrance.asking
    held.advance(deadline)
    return held
  }

  @Test(arguments: Entrance.allCases)
  func theDeadlineDoesNotEndAHoldWhileARequestIsInFlight(_ entrance: Entrance) {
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

  @Test(arguments: Entrance.allCases)
  func aLateTypedReplySettlesTheHold(_ entrance: Entrance) {
    var held = Self.late(entrance)

    held.typed()

    #expect(held.input.isSettled)
    #expect(held.refreshes == 1)
    #expect(held.keeps.isEmpty)
    #expect(held.notices.isEmpty)
    held.list(live: true)
    #expect(!held.input.captures)
  }

  @Test(arguments: Entrance.allCases)
  func aLateTypedReplySendsTheRest(_ entrance: Entrance) {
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

  @Test(arguments: Entrance.allCases, [HeldText.Outcome.refused, .wait])
  func textTypedAfterTheDeadlineIsKeptWithTheRest(_ entrance: Entrance, _ outcome: HeldText.Outcome) {
    var held = Self.late(entrance)
    held.key(.text("c"))

    held.reply(outcome, reason: Self.reason)

    #expect(held.keeps.map(\.text) == ["abc"])
  }

  @Test(arguments: Entrance.allCases)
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
  @Test func aSettledHoldStaysUntilAListShowsWhetherItsTextIsLost() {
    var held = Self.settledHold()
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
    #expect(held.notices.count == 1)
    #expect(held.composing)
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
  @Test(arguments: [Loss.refused, .sbdError, .lost], Composition.allCases)
  func aFailedDeleteOfAllTheTextSaysWhyAtOnceWhileTheUserComposes(_ loss: Loss, _ composition: Composition) throws {
    var held = Entrance.startedQueued.settled
    held.keys([.delete, .delete])
    held.advance(0)
    held.composing = true

    try loss.apply(to: &held)

    try #require(held.notices.count == 1)
    #expect(held.notices[0].contains("may already hold some of it"))
    if loss == .refused { #expect(held.notices[0].contains(Self.reason)) }
    #expect(!held.notices[0].contains(HeldInput.composedDiscarded))
    switch composition {
    case .commits:
      held.composing = false
      held.key(.text("に"))
      #expect(held.keeps.map(\.text) == ["に"])
      #expect(held.keeps.first?.reason == held.notices[0])
    case .isCancelled:
      held.composing = false
      held.key(.cancel)
      held.list(live: false)
      held.advance(Self.quiet)
      #expect(!held.input.captures)
      #expect(held.keeps.isEmpty)
    case .goesOn:
      held.advance(5 * Self.quiet)
      #expect(held.input.captures)
      #expect(held.keeps.isEmpty)
    case .isCancelledBeforeAClick:
      held.composing = false
      held.list(live: false)
      held.key(.click)
      #expect(!held.input.captures)
      #expect(held.keeps.isEmpty)
    }
    #expect(held.notices.count == 1)
  }

  /// The model's timer ticks every 100 ms, so a reply can arrive after the deadline and before its tick.
  @Test(
    arguments: [
      HeldText.Reply(outcome: .typed, launch: 7, pane: "%1 42"), .init(outcome: .wait, launch: 7),
      .init(outcome: .refused, reason: reason), .init(outcome: .wait, queued: Held.queuedAt),
    ], [Entrance.neverQueued, .startedQueued])
  func aLateReplyReadsTheSameBeforeAndAfterItsTick(_ reply: HeldText.Reply, _ entrance: Entrance) {
    func run(ticked: Bool) -> Held {
      var held = entrance.asking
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

  // MARK: Esc after the deadline and in a hold that waited

  /// Esc is the user's own discard, before and after the deadline, whatever sbd then answers. Only text typed after it
  /// is kept, and that text changes neither the requests nor the notice.
  @Test(arguments: [true, false], Answer.allCases)
  func escKeepsOnlyTheTextTypedAfterIt(late: Bool, _ answer: Answer) {
    for entrance in Entrance.allCases {
      expectEscKeepsOnlyLaterText(late ? Self.late(entrance) : entrance.asking, answer)
    }
  }

  private func expectEscKeepsOnlyLaterText(_ asking: Held, _ answer: Answer) {
    func run(typingAfterEsc: Bool) -> Held {
      var held = asking
      held.keys([.text("c"), .cancel])
      if typingAfterEsc { held.key(.text("d")) }
      answer.apply(to: &held)
      if typingAfterEsc { held.key(.text("e")) }
      return held
    }

    let (silent, held) = (run(typingAfterEsc: false), run(typingAfterEsc: true))

    #expect(silent.keeps.isEmpty)
    #expect(silent.notices.count == 1)
    expectKeptAfterDiscard(held, ["d", "e"])
    #expect(held.notices == silent.notices)
    #expect(held.sends == silent.sends)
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

  // MARK: Lists after sbd typed

  @Test func aStopAfterTheUserEmptiedThePromptKeepsNothing() {
    var held = Entrance.startedQueued.settled
    held.keys([.delete, .delete])
    held.typeEverything()

    held.list(live: false)

    #expect(!held.input.captures)
    #expect(held.keeps.isEmpty)
    #expect(held.notices.isEmpty)
  }

  /// The prompt holds the first text, so only what the user types at the dialog has nowhere to go. A real pane sends
  /// an empty text before the text of each key.
  @Test(arguments: Entrance.allCases)
  func textTypedAtADialogThatEndedASettledHoldIsKept(_ entrance: Entrance) {
    var held = entrance.settled
    held.list(live: true, dialog: true)
    #expect(held.input.isQuiet)
    #expect(held.keeps.isEmpty)
    let sent = held.sends.count

    held.keys([.text(""), .text("y"), .text(""), .paste("z\r\n\u{1B}w")])

    #expect(held.keeps.map(\.text) == ["y", "z\nw"])
    #expect(held.keeps.map(\.continues) == [false, true])
    #expect(held.keeps.allSatisfy { $0.reason.contains("dialog") })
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

  // MARK: Another launch after sbd typed

  static let startedAgain =
    "claude started again after your text reached its prompt, so the text may be lost."

  /// The list shows a new claude as not live until it reports its start.
  @Test(arguments: Entrance.allCases, [true, false])
  func aRestartAfterTheTextReachedThePromptKeepsTheText(_ entrance: Entrance, live: Bool) {
    var held = entrance.settled
    let sent = held.sends.count

    held.list(live: live, launch: 8)

    #expect(held.keeps == [Held.Kept(text: "ab", reason: Self.startedAgain, continues: false)])
    #expect(held.notices.isEmpty)
    #expect(held.sends.count == sent)
    #expect(!held.input.captures)
  }

  /// The clock can move back between two launches, so a lower number names another launch too.
  @Test func aLaunchWithALowerNumberKeepsTheText() {
    var held = Self.settledHold()

    held.list(live: true, launch: 6)

    #expect(held.keeps == [Held.Kept(text: "ab", reason: Self.startedAgain, continues: false)])
  }

  /// The text of every batch was in the prompt that is gone.
  @Test func aRestartAfterSeveralBatchesKeepsAllOfTheirTextAsLastEdited() {
    var held = Self.settledHold()
    held.keys([.delete, .paste("c\nd")])
    held.typeEverything()
    #expect(held.prompt == "ac\nd")

    held.list(live: true, launch: 8)

    #expect(held.keeps == [Held.Kept(text: "ac\nd", reason: Self.startedAgain, continues: false)])
  }

  /// The keys that the user still types must not answer the new claude's dialog.
  @Test(arguments: Entrance.allCases, [true, false])
  func aRestartAtADialogKeepsTheTextAndWhatTheUserTypesNext(_ entrance: Entrance, live: Bool) {
    var held = entrance.settled
    let sent = held.sends.count

    held.list(live: live, dialog: true, launch: 8)

    #expect(held.keeps == [Held.Kept(text: "ab", reason: Self.startedAgain, continues: false)])
    #expect(held.input.isQuiet)
    held.keys([.text(""), .text("y"), .other])
    #expect(held.keeps.map(\.text) == ["ab", "y"])
    #expect(held.keeps.map(\.continues) == [false, true])
    #expect(held.notices.isEmpty)
    #expect(held.sends.count == sent)
  }

  @Test(arguments: [true, false])
  func theNextListAfterARestartAtADialogKeepsNothingMore(dialog: Bool) {
    var held = Self.settledHold()
    held.list(live: true, dialog: true, launch: 8)

    held.list(live: true, dialog: dialog, launch: 8)
    held.advance(Self.quiet)

    #expect(held.keeps.map(\.text) == ["ab"])
    #expect(!held.input.captures)
  }

  /// The launch that got the text and the launch that the list names. No pair shows a restart.
  static let noRestart: [Named<(typed: Int64?, listed: Int64?)>] = [
    Named("the same launch", (7, 7)), Named("a list without a launch", (7, nil)),
    Named("a reply without a launch", (nil, 8)), Named("no launch at all", (nil, nil)),
  ]

  @Test(arguments: Entrance.allCases, noRestart)
  func aRunningClaudeWithoutAnotherLaunchKeepsNothing(
    _ entrance: Entrance, _ row: Named<(typed: Int64?, listed: Int64?)>
  ) {
    var held = entrance.settled(launch: row.value.typed)

    held.list(live: true, launch: row.value.listed)

    #expect(!held.input.captures)
    #expect(held.keeps.isEmpty)
    #expect(held.notices.isEmpty)
  }

  @Test(arguments: [true, false], noRestart)
  func aDialogWithoutAnotherLaunchKeepsOnlyWhatTheUserTypesNext(
    live: Bool, _ row: Named<(typed: Int64?, listed: Int64?)>
  ) {
    var held = Entrance.neverQueued.settled(launch: row.value.typed)

    held.list(live: live, dialog: true, launch: row.value.listed)

    #expect(held.input.isQuiet)
    #expect(held.keeps.isEmpty)
    held.key(.text("y"))
    #expect(held.keeps.map(\.text) == ["y"])
    #expect(held.keeps.first?.continues == false)
  }

  @Test(arguments: Entrance.allCases, noRestart)
  func aStopWithoutAnotherLaunchSaysThatClaudeStopped(
    _ entrance: Entrance, _ row: Named<(typed: Int64?, listed: Int64?)>
  ) {
    var held = entrance.settled(launch: row.value.typed)

    held.list(live: false, launch: row.value.listed)

    let reason = "claude stopped after your text reached its prompt, so the text may be lost."
    #expect(held.keeps == [Held.Kept(text: "ab", reason: reason, continues: false)])
    #expect(held.notices.isEmpty)
    #expect(!held.input.captures)
  }

  @Test(arguments: [true, false], [true, false])
  func aRestartAfterTheUserEmptiedThePromptKeepsNothing(live: Bool, dialog: Bool) {
    var held = Self.emptiedHold()
    #expect(held.prompt.isEmpty)

    held.list(live: live, dialog: dialog, launch: 8)

    #expect(held.keeps.isEmpty)
    #expect(held.notices.isEmpty)
    #expect(held.input.captures == dialog)
    #expect(held.input.isQuiet == dialog)
  }

  /// The prompt never got any text, so a launch that differs from the one in a `wait` reply loses nothing.
  @Test func aRestartOfAHoldThatNeverTypedKeepsNothing() {
    var held = Phase.waiting.held
    held.keys([.delete, .delete])

    held.list(live: true, launch: 8)

    #expect(!held.input.captures)
    #expect(held.keeps.isEmpty)
    #expect(held.notices.isEmpty)
  }

  /// sbd refuses a request that names an earlier launch, and that refusal hands back the whole text.
  @Test(arguments: [true, false], [true, false])
  func aRestartWithTextLeftToTypeLeavesTheTextToSbdsRefusal(waits: Bool, dialog: Bool) {
    var held = Self.settledHold()
    held.key(.text("c"))
    if waits { held.reply(.wait, launch: 7) }

    held.list(live: true, dialog: dialog, launch: 8)

    #expect(held.keeps.isEmpty)
    #expect(held.input.text == "abc")
    if waits { held.advance(Self.retry) }
    #expect(held.input.awaitsReply)
    #expect(held.sends.last?.launch == 7)
    #expect(held.sends.last?.change == .text("c"))
    held.reply(.refused, reason: "claude started again")
    #expect(held.keeps.map(\.text) == ["abc"])
  }

  /// The composed text belongs to the same hold, so nothing is handed back until a list that the app asks for after
  /// the composition.
  @Test func aRestartWhileTheUserComposesKeepsTheTextOnceTheCompositionEnds() {
    var held = Self.settledHold()
    held.composing = true
    held.advance(Self.retry)
    held.list(live: true, launch: 8)
    #expect(held.keeps.isEmpty)
    #expect(held.input.isSettled)
    let asked = held.refreshes
    held.composing = false
    held.advance(Self.retry)
    #expect(held.refreshes == asked + 1)

    held.list(live: true, launch: 8)

    #expect(held.keeps == [Held.Kept(text: "ab", reason: Self.startedAgain, continues: false)])
    #expect(!held.input.captures)
  }

  // MARK: Quiet after kept text

  /// A hold whose text "ab" was kept, and that now swallows the rest of what the user types.
  private static func kept() -> Held {
    var held = Entrance.startedQueued.asking
    held.reply(.refused, reason: reason)
    held.list(live: false)
    return held
  }

  @Test(arguments: textKeys)
  func textInQuietGoesOnFromTheKeptText(_ row: Named<(key: HeldInput.Key, text: String)>) {
    var held = Self.kept()
    held.advance(900)

    held.key(row.value.key)

    #expect(held.keeps.map(\.text) == ["ab", row.value.text])
    #expect(held.keeps.map(\.continues) == [false, true])
    held.advance(Self.quiet - 1)
    #expect(held.input.captures)
    held.advance(1)
    #expect(!held.input.captures)
    #expect(held.notices.isEmpty)
  }

  @Test(arguments: keysWithoutText)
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
    held.list(live: false)
    held.advance(Self.quiet)
    #expect(!held.input.captures)
  }

  @Test func aCancelAfterKeptTextDropsOnlyTheComposition() {
    var held = Self.kept()
    held.composing = true

    held.key(.cancel)

    #expect(!held.composing)
    #expect(held.keeps.map(\.text) == ["ab"])
    #expect(held.notices.isEmpty)
  }

  @Test(arguments: QuietStart.allCases)
  func quietEndsASecondAfterTheUserCancelsTheComposition(_ start: QuietStart) {
    var held = start.held
    held.list(live: false)
    let before = held.keeps
    held.composing = true
    held.advance(5 * Self.quiet)
    #expect(held.input.captures)
    held.composing = false

    held.advance(Self.quiet)

    #expect(!held.input.captures)
    #expect(held.keeps == before)
  }
}
