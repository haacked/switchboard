import AppKit
import Foundation
import SwitchboardCore
import Testing

@testable import SwitchboardApp

private let first = "sab2cd"
private let second = "sab3cd"

private func item(_ id: String, ref: String = "stop:1") -> SessionSummary {
  var s = needsItem(id)
  s.triage?.ref = ref
  return s
}

@MainActor
private func activityModel(_ list: [SessionSummary] = [item(first), item(second)]) -> BoardModel {
  let model = appliedModel(list)
  model.activity.enabled = true
  model.showsMainWindow = { true }
  return model
}

@MainActor
private func inboxModel(_ list: [SessionSummary] = [item(first), item(second)]) -> BoardModel {
  let model = activityModel(list)
  model.show(.inbox)
  model.inboxFocus = first
  return model
}

@MainActor
private func shownEvents(_ model: BoardModel) -> [ActivityEvent] {
  model.activity.buffer.filter { $0.kind == "inbox.shown" }
}

/// Refreshes the model twice, a settle time apart, with the same item on screen.
@MainActor
private func stayOnItem(_ model: BoardModel, at t: Int64 = 1000) {
  model.isAppActive = { true }
  model.noteInboxShown(at: t)
  model.noteInboxShown(at: t + BoardModel.settleMs)
}

@MainActor
@Suite struct BoardModelPlaceTests {
  enum Screen: CaseIterable {
    case inbox, inboxTerminal, session, board, loops

    var place: JSON {
      switch self {
      case .inbox: "inbox"
      case .inboxTerminal: "inbox-terminal"
      case .session: "session"
      case .board: "board"
      case .loops: "other"
      }
    }

    @MainActor func show(_ model: BoardModel) {
      switch self {
      case .inbox: model.show(.inbox)
      case .inboxTerminal:
        model.show(.inbox)
        model.showingTerminal = true
      case .session: model.selection = first
      case .board: model.show(.board)
      case .loops: model.show(.loops)
      }
    }
  }

  // MARK: Place

  @Test(arguments: Screen.allCases)
  func anActionNamesTheScreenItCameFrom(_ screen: Screen) async {
    let model = activityModel()
    screen.show(model)

    let sent = await firstSent(model) { model.setDone(first, true) }

    #expect(sent.op == "done")
    #expect(sent.args["place"] == screen.place)
  }

  @Test func eachKindOfActionNamesItsPlace() async {
    let actions: [(String, @MainActor (BoardModel) -> Void)] = [
      ("send", { $0.send(first, "hello", ref: "stop:1") }),
      ("choose", { $0.choose(first, ref: "stop:1", option: 1, action: .send) }),
      ("ack", { $0.acknowledge(first) }),
      ("merge", { $0.merge(first) }),
      ("pause", { $0.pause(first) }),
      ("snooze", { $0.snooze(first, until: Date(timeIntervalSinceNow: 3600)) }),
    ]
    for (op, action) in actions {
      let (model, sent) = recordingModel([item(first), item(second)])
      model.activity.enabled = true
      model.show(.inbox)
      model.inboxFocus = first

      action(model)
      await sent.wait(for: op)

      #expect(sent.value.first { $0.op == op }?.args["place"] == "inbox", "\(op)")
    }
  }

  @Test func anAnswerToAnotherSessionsCardOnTheShownItemIsInTheInbox() async throws {
    let model = inboxModel([
      try carded(item(first), kind: .send, card: 2), try carded(item(second), kind: .send, card: 3),
    ])
    let card = try #require(model.sessions.first { $0.id == second }?.cards.first)

    let sent = await firstSent(model) { model.answer(card, behavior: "deny") }

    #expect(sent.op == "answer")
    #expect(sent.args["session"] == .string(second))
    #expect(sent.args["place"] == "inbox")
  }

  @Test func aMergeInABatchTakesTheBatchsPlace() async {
    let (model, sent) = recordingModel([item(first), item(second)])
    model.activity.enabled = true
    model.show(.board)

    model.merge(second, place: .inbox)
    await sent.wait(for: "merge")

    #expect(sent.value.first { $0.op == "merge" }?.args["place"] == "inbox")
  }

  @Test(arguments: Screen.allCases, ["pause", "resume"])
  func aProjectActionNamesTheScreenItCameFrom(_ screen: Screen, _ op: String) async {
    let model = activityModel()
    screen.show(model)

    let sent = await firstSent(model) { op == "pause" ? model.pauseGroup("g1") : model.resumeGroup("g1") }

    #expect(sent.op == op)
    #expect(sent.args["group"] == "g1")
    #expect(sent.args["place"] == (screen == .board ? "board" : "other"))
  }

  /// The Operator holds the wait, and the Inbox shows it on the item of the session that owns it.
  @Test(arguments: Screen.allCases)
  func clearingAWaitThatAnotherSessionHoldsNamesThePlaceOfTheItem(_ screen: Screen) async {
    let model = activityModel()
    screen.show(model)

    let sent = await firstSent(model) { model.clearWait(second, wait: "w1", item: first) }

    #expect(sent.op == "clear-wait")
    #expect(sent.args["session"] == .string(second))
    #expect(sent.args["place"] == screen.place)
  }

  @Test func thePlaceIsTheOneAtTheClick() async {
    let model = inboxModel()

    let sent = await firstSent(model) {
      model.setDone(first, true)
      model.show(.board)
    }

    #expect(sent.args["place"] == "inbox")
  }

  @Test(arguments: [true, false])
  func aRequestNamesNoPlaceWhileTheLogIsOff(_ project: Bool) async {
    let model = inboxModel()
    model.activityEnabled(false)

    let sent = await firstSent(model) { project ? model.pauseGroup("g1") : model.setDone(first, true) }

    #expect(sent.args["place"] == nil)
  }

  // MARK: Via

  @Test func aReplyToTheItemThatTheInboxShowsIsViaTheInbox() async {
    let model = inboxModel()

    let sent = await firstSent(model) { model.send(first, "hello", ref: "stop:1") }

    #expect(sent.args["via"] == "inbox")
  }

  @Test(arguments: [Screen.session, .board])
  func aMessageWithARefFromAnotherScreenIsViaTheField(_ screen: Screen) async {
    let model = activityModel()
    screen.show(model)

    let sent = await firstSent(model) { model.send(first, "hello", ref: "stop:1") }

    #expect(sent.args["via"] == "field")
    #expect(sent.args["ref"] == "stop:1")
  }

  @Test func aMessageToAnItemThatTheInboxDoesNotShowIsViaTheField() async {
    let model = inboxModel()

    let sent = await firstSent(model) { model.send(second, "hello", ref: "stop:1") }

    #expect(sent.args["via"] == "field")
  }

  // MARK: Shown

  @Test func anItemThatStaysOnScreenRecordsOneShownEvent() {
    let model = inboxModel()

    stayOnItem(model)

    #expect(shownEvents(model).map(\.session) == [first])
  }

  @Test func anItemIsNotRecordedBeforeItsSecondPasses() {
    let model = inboxModel()
    model.isAppActive = { true }

    model.noteInboxShown(at: 1000)
    model.noteInboxShown(at: 1000 + BoardModel.settleMs - 1)

    #expect(shownEvents(model).isEmpty)
  }

  /// The user enters the Inbox from a session and leaves a second later, before the timer of the entry runs.
  @Test(arguments: [false, true])
  func aStayThatIsRecordedHasItsMoveIntoTheInbox(_ clicks: Bool) throws {
    let model = activityModel()
    model.isAppActive = { true }
    model.selection = second
    model.settleNavigation(try #require(model.activity.pendingNav).token)
    model.show(.inbox)
    model.inboxFocus = first
    model.activity.pendingNav?.t -= BoardModel.settleMs
    model.activity.inboxShown?.t -= BoardModel.settleMs
    if clicks { model.inboxFocus = first }

    model.show(.board)

    let navs = model.activity.buffer.filter { $0.kind == "nav" }
    #expect(shownEvents(model).count == 1)
    #expect(navs.map { $0.data["to"] } == ["session", "inbox"])
    #expect(try #require(navs.last).t <= (try #require(shownEvents(model).first).t))
  }

  @Test func anItemThatStaysLongerIsRecordedOnce() {
    let model = inboxModel()

    stayOnItem(model)
    model.noteInboxShown(at: 60_000)

    #expect(shownEvents(model).map(\.t) == [1000])
  }

  /// Whether the app is in front, whether its main window is open, and whether the item counts as shown.
  @Test(arguments: [(true, true, true), (true, false, false), (false, true, false), (false, false, false)])
  func anItemIsShownOnlyInTheMainWindowOfTheAppInFront(_ active: Bool, _ window: Bool, _ shown: Bool) {
    let model = inboxModel()
    model.isAppActive = { active }
    model.showsMainWindow = { window }

    model.noteInboxShown(at: 1000)
    model.noteInboxShown(at: 60_000)

    #expect(shownEvents(model).count == (shown ? 1 : 0))
  }

  enum Break: CaseIterable {
    case none, leaveAndReturn, anotherItemAndBack, paneAndBack, backgroundAndBack

    @MainActor func run(_ model: BoardModel) {
      switch self {
      case .none: break
      case .leaveAndReturn:
        model.show(.board)
        model.show(.inbox)
      case .anotherItemAndBack:
        model.inboxFocus = second
        model.inboxFocus = first
      case .paneAndBack:
        model.showingTerminal = true
        model.showingTerminal = false
      case .backgroundAndBack:
        model.isAppActive = { false }
        model.noteInboxShown()
        model.isAppActive = { true }
        model.noteInboxShown()
      }
    }
  }

  /// What happens between two refreshes that are a settle time apart. Only an unbroken stay counts as shown.
  @Test(arguments: Break.allCases)
  func aStayThatIsBrokenBetweenTwoRefreshesStartsAgain(_ between: Break) {
    let model = inboxModel()
    model.isAppActive = { true }
    let start = nowMs() - BoardModel.settleMs / 2
    model.noteInboxShown(at: start)

    between.run(model)
    model.noteInboxShown(at: start + BoardModel.settleMs)

    #expect(shownEvents(model).count == (between == .none ? 1 : 0))
  }

  /// The app's own notifications break the stay, with no refresh while the app is in the background.
  @Test func aMoveOfTheAppToTheBackgroundAndBackBreaksTheStay() {
    let model = inboxModel()
    model.isAppActive = { true }
    model.observeActivity()
    let start = nowMs() - BoardModel.settleMs / 2
    model.noteInboxShown(at: start)

    model.isAppActive = { false }
    NotificationCenter.default.post(name: NSApplication.didResignActiveNotification, object: nil)
    model.isAppActive = { true }
    NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: nil)
    model.noteInboxShown(at: start + BoardModel.settleMs)

    let moves = model.activity.buffer.filter { $0.kind == "app" }.compactMap { $0.data["event"]?.string }
    #expect(moves == ["launch", "deactivate", "activate"])
    #expect(shownEvents(model).isEmpty)
  }

  enum StayEnd: CaseIterable {
    case leave, anotherItem, pane, background, windowCloses, refresh

    @MainActor func run(_ model: BoardModel) {
      switch self {
      case .leave: model.show(.board)
      case .anotherItem: model.inboxFocus = second
      case .pane: model.showingTerminal = true
      case .background:
        model.isAppActive = { false }
        NotificationCenter.default.post(name: NSApplication.didResignActiveNotification, object: nil)
      case .windowCloses:
        model.showsMainWindow = { false }
        NotificationCenter.default.post(name: NSWindow.didMiniaturizeNotification, object: nil)
      case .refresh: model.noteInboxShown()
      }
    }
  }

  /// A stay that began `ago` ms before it ends, with or without a refresh before its second passed. A stay of a
  /// second is recorded whatever ends it.
  @Test(arguments: StayEnd.allCases, [(1300, true), (1300, false), (500, true), (500, false)] as [(Int64, Bool)])
  func aStayOfASecondIsRecordedWhenItEnds(_ end: StayEnd, _ stay: (Int64, Bool)) {
    let (ago, refreshed) = stay
    let model = inboxModel()
    model.isAppActive = { true }
    model.observeActivity()
    let start = nowMs() - ago
    model.noteInboxShown(at: start)
    if refreshed { model.noteInboxShown(at: start + 400) }

    end.run(model)

    #expect(shownEvents(model).map(\.t) == (ago >= BoardModel.settleMs ? [start] : []))
    #expect(shownEvents(model).allSatisfy { $0.session == first && $0.data["terminal"]?.bool == false })
  }

  @Test func aStayThatEndedIsNotRecordedAgain() {
    let model = inboxModel()
    model.isAppActive = { true }
    let start = nowMs() - 1300
    model.noteInboxShown(at: start)

    model.show(.board)
    model.noteInboxShown()
    model.show(.inbox)
    model.noteInboxShown()

    #expect(shownEvents(model).map(\.t) == [start])
  }

  struct Front: Sendable, CustomTestStringConvertible {
    var testDescription: String
    /// Whether the app is active and whether its main window is open, before and after the notification.
    var from: (active: Bool, window: Bool)
    var to: (active: Bool, window: Bool)
    var notification: Notification.Name
    var events: [String]
  }

  nonisolated static let fronts: [Front] = [
    Front(
      testDescription: "the app resigns", from: (true, true), to: (false, true),
      notification: NSApplication.didResignActiveNotification, events: ["activate", "deactivate"]),
    Front(
      testDescription: "the app activates with its main window open", from: (false, true), to: (true, true),
      notification: NSApplication.didBecomeActiveNotification, events: ["deactivate", "activate"]),
    Front(
      testDescription: "the app activates with only Settings open", from: (false, false), to: (true, false),
      notification: NSApplication.didBecomeActiveNotification, events: ["deactivate"]),
    Front(
      testDescription: "the main window is minimized while the app stays active", from: (true, true),
      to: (true, false), notification: NSWindow.didMiniaturizeNotification, events: ["activate", "deactivate"]),
    Front(
      testDescription: "the main window opens while the app stays active", from: (true, false), to: (true, true),
      notification: NSWindow.didBecomeMainNotification, events: ["deactivate", "activate"]),
    Front(
      testDescription: "another window becomes main while the main window stays open", from: (true, true),
      to: (true, true), notification: NSWindow.didBecomeMainNotification, events: ["activate"]),
    Front(
      testDescription: "the main window opens while the app is in the background", from: (false, false),
      to: (false, true), notification: NSWindow.didBecomeMainNotification, events: ["deactivate"]),
  ]

  /// The app's `activate` and `deactivate` events say whether its main window is in front.
  @Test(arguments: fronts)
  func theAppIsInFrontOnlyWhileItIsActiveWithItsMainWindowOpen(_ row: Front) {
    let model = inboxModel()
    model.observeActivity()
    (model.isAppActive, model.showsMainWindow) = ({ row.from.active }, { row.from.window })
    NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: nil)

    (model.isAppActive, model.showsMainWindow) = ({ row.to.active }, { row.to.window })
    NotificationCenter.default.post(name: row.notification, object: nil)

    let moves = model.activity.buffer.filter { $0.kind == "app" }.compactMap { $0.data["event"]?.string }
    #expect(moves == ["launch"] + row.events)
  }

  /// The main window closes at 0.5 s and opens again, with the app active throughout, and a refresh comes 1 s after
  /// the stay began. Neither stay lasted a second.
  @Test func aCloseOfTheMainWindowBreaksTheStay() async {
    let model = inboxModel()
    model.isAppActive = { true }
    model.observeActivity()
    let start = nowMs() - 500
    model.noteInboxShown(at: start)

    model.showsMainWindow = { false }
    NotificationCenter.default.post(name: NSWindow.willCloseNotification, object: nil)
    await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }
    model.showsMainWindow = { true }
    NotificationCenter.default.post(name: NSWindow.didBecomeMainNotification, object: nil)
    model.noteInboxShown(at: start + BoardModel.settleMs)

    let moves = model.activity.buffer.filter { $0.kind == "app" }.compactMap { $0.data["event"]?.string }
    #expect(moves == ["launch", "deactivate", "activate"])
    #expect(shownEvents(model).isEmpty)
  }

  @Test(arguments: [Screen.inbox, .inboxTerminal])
  func aShownEventNamesThePane(_ screen: Screen) {
    let model = inboxModel()
    screen.show(model)

    stayOnItem(model)

    #expect(shownEvents(model).map(\.data) == [["terminal": .bool(screen == .inboxTerminal)]])
  }

  @Test func aChangeOfThePaneIsShownAgain() {
    let model = inboxModel()
    model.isAppActive = { true }
    let start = nowMs() + 60_000
    model.noteInboxShown(at: start)
    model.noteInboxShown(at: start + BoardModel.settleMs)

    model.showingTerminal = true
    model.noteInboxShown(at: start + 10 * BoardModel.settleMs)

    #expect(shownEvents(model).map { $0.data["terminal"]?.bool } == [false, true])
  }

  @Test func leavingWithinTheSecondStartsItAgain() {
    let model = inboxModel()
    model.isAppActive = { true }
    let start = nowMs() - BoardModel.settleMs / 2
    model.noteInboxShown(at: start)

    model.show(.board)
    model.noteInboxShown()
    model.show(.inbox)
    model.noteInboxShown(at: start + BoardModel.settleMs)

    #expect(shownEvents(model).isEmpty)
  }

  @Test func aNewItemOfTheSameSessionIsRecordedAgain() {
    let model = inboxModel()
    stayOnItem(model)

    model.apply(.success([item(first, ref: "stop:2"), item(second)]), followups: nil)
    // Applying the list starts the new item's stay at the real time.
    stayOnItem(model, at: nowMs() + 60_000)

    #expect(shownEvents(model).map(\.session) == [first, first])
  }

  @Test func aShownEventLeavesOutTheRefAndPassesSbdsRules() throws {
    let model = inboxModel([item(first, ref: "rule:Fix the secret project")])

    stayOnItem(model, at: nowMs())

    let event = try #require(shownEvents(model).first)
    #expect(!event.data.text.contains("rule:"))
    #expect(ActivityKinds.accepts(event))
  }

  @Test func sbdRefusesAShownEventThatCarriesARef() {
    let event = ActivityEvent(t: nowMs(), kind: "inbox.shown", session: first, data: ["ref": "rule:secret"])

    #expect(!ActivityKinds.accepts(event))
  }

  @Test func nothingIsShownWhileTheLogIsOff() {
    let model = inboxModel()
    model.activityEnabled(false)

    stayOnItem(model)

    #expect(shownEvents(model).isEmpty)
  }

  // MARK: Errors

  @Test func aFailedActionNamesItsSession() async throws {
    let model = activityModel()
    model.send = { _, _ in throw APIError("secret failure") }

    model.setDone(first, true)
    await settle { model.activity.buffer.contains { $0.kind == "error" } }

    let error = try #require(model.activity.buffer.first { $0.kind == "error" })
    #expect(error.session == first)
    #expect(error.data == ["where": "done", "code": "refused"])
    #expect(ActivityKinds.accepts(error))
  }

  @Test func aFailedOpenOfATerminalNamesItsSession() throws {
    let model = activityModel()

    model.terminalObserver(first).failed(APIError("secret failure"))

    let error = try #require(model.activity.buffer.first { $0.kind == "error" })
    #expect(error.session == first)
    #expect(error.data == ["where": "open", "code": "refused"])
  }

  // MARK: Build

  @Test func aFlushPutsNoBuildInsideItsEvents() async throws {
    let sent = await firstRequest { model in
      model.activity.enabled = true
      model.recordActivity("app", ["event": "launch"])
      model.flushActivity(force: true)
    }

    #expect(sent.op == "activity-record")
    let event = try #require(sent.args["events"]?.array?.first)
    #expect(event["build"]?.string == nil)
  }
}
