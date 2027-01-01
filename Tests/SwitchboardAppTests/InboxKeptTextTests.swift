import SwiftUI
import SwitchboardCore
import Testing

@testable import SwitchboardApp

/// Where a session's kept text comes from.
private enum KeptSource: String, CaseIterable, CustomTestStringConvertible, Sendable {
  case reply, decision, card, option

  var testDescription: String { rawValue }

  /// Session `id` with an item or a card that has a text field.
  func session(_ id: String, card: Int64 = 1) throws -> SessionSummary {
    switch self {
    case .reply: return withDrafts(id, [.ready(replyTarget)])
    case .decision: return listed(id)
    case .card: return try carded(needsItem(id), kind: .permission, card: card)
    case .option:
      var s = needsItem(id)
      s.triage?.options = [TriageOption(label: "Something else", action: .reply)]
      return s
    }
  }

  @MainActor func type(_ text: String, on s: SessionSummary, in model: BoardModel) {
    switch self {
    case .reply:
      model.replyDraft(session: s.id, ref: "summary:1", number: 1, initial: "Draft 1").text = text
    case .decision: model.otherAnswerDraft(session: s.id, ref: "summary:1", decision: 1).text = text
    case .card: model.draft(for: s.cards[0]).message = text
    case .option: model.optionDraft(session: s.id, item: s.triage!, index: 0).text = text
    }
  }
}

/// A model that lists `items` and one working session per id of `kept`, each with text typed on a permission card
/// that has closed.
@MainActor
private func model(kept: [String], items: [SessionSummary] = []) throws -> BoardModel {
  let open = try kept.enumerated().map { i, id in try KeptSource.card.session(id, card: Int64(i + 1)) }
  let model = appliedModel(items + open)
  for s in open { KeptSource.card.type("Use the staging key", on: s, in: model) }
  model.apply(.success(items + open.map(closed)), followups: nil)
  try #require(Set(model.keptDrafts.map(\.session)) == Set(kept))
  model.show(.inbox)
  return model
}

/// The session at work, with no item and no card.
private func closed(_ s: SessionSummary) -> SessionSummary {
  var s = prompted(s)
  s.cards = []
  return s
}

@MainActor
private func inbox(_ model: BoardModel) -> HostedView {
  HostedView(
    HStack(spacing: 0) {
      InboxList(repos: model.repoLabels).frame(width: 280)
      InboxView()
    }
    .environmentObject(model).frame(width: 1000, height: 700))
}

/// A session that holds text the user typed and did not send stays in the Inbox after its item leaves.
@MainActor
@Suite struct InboxKeptText {
  @Test(arguments: KeptSource.allCases)
  private func aSessionWithKeptTextStaysInTheInbox(_ source: KeptSource) throws {
    let s = try source.session("a")
    let model = appliedModel([s])
    source.type("Use the staging key", on: s, in: model)

    model.apply(.success([closed(s)]), followups: nil)

    try #require(model.triage.isEmpty)
    #expect(model.currentInboxItem == "a")
    #expect(model.leftInboxItem == nil)
  }

  @Test func theInboxShowsTheTextInPlaceOfNothingNeedsYou() throws {
    let hosted = inbox(try model(kept: ["a"]))

    #expect(hosted.staticTexts("Nothing needs you").isEmpty)
    #expect(hosted.staticTexts("Use the staging key").count == 1)
    #expect(hosted.staticTexts("Left the Inbox: \(AttentionState.working.title)").isEmpty)
    #expect(hosted.elements.contains { $0.label.hasPrefix("Copy typed message") })
    #expect(hosted.elements.contains { $0.label.hasPrefix("Discard typed message") })
    // The row combines its texts into one label.
    #expect(hosted.elements.contains { $0.label.contains("1 typed message kept") })
  }

  /// A highlighted session with kept text doesn't join the Highlighted section, which comes first.
  @Test func theSessionsWithKeptTextComeAfterEveryItem() throws {
    var highlighted = prompted(needsItem("k2"))
    highlighted.highlighted = true
    let model = try model(
      kept: ["k1", "k2"], items: [needsItem("a", state: .canContinue), needsItem("b", state: .needsYou)])
    let list = model.allSessions.map { $0.id == "k2" ? highlighted : $0 }
    model.apply(.success(list), followups: nil)

    #expect(model.inboxRows == ["b", "a", "k1", "k2"])
    #expect(model.currentInboxItem == model.triage.first?.id)
  }

  @Test func theOldestSessionWithKeptTextComesFirst() throws {
    let model = try model(kept: ["k1", "k2"])
    var list = model.allSessions
    for i in list.indices { list[i].since = list[i].id == "k1" ? 20 : 10 }
    model.apply(.success(list), followups: nil)

    #expect(model.keptTextSessions.map(\.id) == ["k2", "k1"])
  }

  @Test func aSessionWithAnItemAndKeptTextIsListedOnce() throws {
    let model = try model(kept: ["a"])
    model.apply(.success([needsItem("a")]), followups: nil)

    try #require(model.keptDrafts.count == 1)
    #expect(model.inboxRows == ["a"])
    #expect(model.keptTextSessions.isEmpty)
  }

  @Test func keptTextCountsAsNothingThatNeedsTheUser() throws {
    let model = try model(kept: ["k"], items: [needsItem("a")])

    #expect(model.needsUser.map(\.id) == ["a"])
    #expect(model.viewCount(.inbox, now: 0) == 1)
    #expect(model.hiddenNeedingYou == 0)
  }

  // MARK: Moving through the list

  @Test func theListsKeysReachARowThatNextNeedingYouSkips() throws {
    let model = try model(kept: ["k"], items: [needsItem("a"), needsItem("b")])
    model.inboxFocus = "b"

    model.moveInbox(by: 1, wrap: false)
    #expect(model.inboxFocus == "k")
    model.selectAdjacentInboxItem(by: -1)
    #expect(model.inboxFocus == "b")

    model.selectNextNeedingYou()
    #expect(model.inboxFocus == "a")
    model.inboxFocus = "k"
    model.selectNextNeedingYou()
    #expect(model.inboxFocus == "a")
  }

  @Test func theAdjacentItemStepsMoveThroughAnInboxOfOnlyKeptText() throws {
    let model = try model(kept: ["k1", "k2"])

    model.selectAdjacentInboxItem(by: 1)

    #expect(model.currentInboxItem == "k2")
  }

  @Test func theAdjacentItemStepsReachARowFromOutsideTheInbox() throws {
    let model = try model(kept: ["k"], items: [needsItem("a")])
    model.selection = "a"

    model.selectAdjacentInboxItem(by: 1)

    #expect(model.selection == "k")
  }

  /// The last item's successor in the drawn list is the kept row, but a still needs an answer.
  @Test func anActionMovesToAnItemBeforeKeptText() throws {
    let model = try model(kept: ["k"], items: [needsItem("a"), needsItem("b")])
    model.inboxFocus = "b"

    let advance = try #require(model.inboxAdvance(for: "b"))
    model.completeInboxAdvance(advance)

    #expect(model.inboxFocus == "a")
  }

  @Test func anActionOnTheLastItemMovesToKeptText() throws {
    let model = try model(kept: ["k"], items: [needsItem("a")])

    let advance = try #require(model.inboxAdvance(for: "a"))
    model.completeInboxAdvance(advance)
    model.apply(.success(model.allSessions.map { $0.id == "a" ? closed($0) : $0 }), followups: nil)

    #expect(model.currentInboxItem == "k")
  }

  @Test func anAnswerToASessionWithKeptTextStaysOnIt() throws {
    let model = try model(kept: ["k"], items: [needsItem("a")])
    model.inboxFocus = "k"

    #expect(model.inboxAdvance(for: "k") == nil)
  }

  @Test func aPauseOfASessionWithKeptTextMovesToTheFirstItem() throws {
    let model = try model(kept: ["k"], items: [needsItem("a")])
    model.inboxFocus = "k"

    model.pause("k")

    #expect(model.inboxFocus == "a")
  }

  @Test func backIsOffWhenItsRemovedItemFallsBackToTheShownKeptText() throws {
    let model = try model(kept: ["k"], items: [needsItem("a")])
    model.inboxFocus = "a"
    model.inboxFocus = "k"

    model.apply(.success(model.allSessions.filter { $0.id == "k" }), followups: nil)

    try #require(model.currentInboxItem == "k")
    #expect(!model.canGoBack)
    #expect(!model.hasRecentPlaces)
  }

  // MARK: Until the text is gone

  @Test(arguments: [nil, "a"] as [String?])
  func discardingTheTextBringsTheEmptyInboxBack(_ focus: String?) throws {
    let model = try model(kept: ["a"])
    model.inboxFocus = focus

    model.discardKeptDraft(try #require(model.keptDrafts.first))

    #expect(model.inboxRows.isEmpty)
    #expect(model.currentInboxItem == nil)
    #expect(inbox(model).staticTexts("Nothing needs you").count == 1)
  }

  /// Without a focus, the next row shows as soon as the discarded one goes, before any refresh.
  @Test(arguments: [nil, "k1"] as [String?], [["k1"], ["k1", "k2"]])
  func backAfterADiscardReturnsToWhatTheInboxShowed(_ focus: String?, _ kept: [String]) throws {
    let model = try model(kept: kept)
    model.inboxFocus = focus

    model.discardKeptDraft(try #require(model.keptDrafts.first { $0.session == "k1" }))
    let shown = model.currentInboxItem
    model.show(.board)
    model.goBack()

    #expect(shown == kept.dropFirst().first)
    #expect(model.visibleView == .inbox)
    #expect(model.currentInboxItem == shown)
  }

  /// The filter hides the focused session a, so the Inbox shows the first row, which is b.
  @Test(arguments: [false, true])
  func aDiscardKeepsTheFocusOnASessionThatTheFilterHides(_ inOwnView: Bool) throws {
    let model = try model(kept: ["b"])
    model.apply(
      .success([prompted(orgSession("a", "haacked/x")), prompted(orgSession("b", "PostHog/posthog"))]), followups: nil)
    model.inboxFocus = "a"
    model.orgFilter = posthogOnly
    try #require(model.currentInboxItem == "b")
    if inOwnView { model.selection = "b" }

    model.discardKeptDraft(try #require(model.keptDrafts.first))
    model.showAll()

    #expect(model.inboxFocus == "a")
  }

  @Test func discardingOneOfTwoTextsStaysOnTheSession() throws {
    var s = try KeptSource.card.session("a")
    s.cards.append(try cardFixture(2, session: "a", kind: .permission))
    let model = appliedModel([s, needsItem("b")])
    for card in s.cards { model.draft(for: card).message = "Use the staging key" }
    model.apply(.success([closed(s), needsItem("b")]), followups: nil)
    model.show(.inbox)
    model.inboxFocus = "a"

    model.discardKeptDraft(try #require(model.keptDrafts.first))

    try #require(model.keptDrafts.count == 1)
    #expect(model.inboxFocus == "a")
  }

  @Test func discardingTheFocusedTextMovesToAnItemBeforeKeptText() throws {
    let model = try model(kept: ["k1", "k2"], items: [needsItem("a")])
    model.inboxFocus = "k1"

    model.discardKeptDraft(try #require(model.keptDrafts.first { $0.session == "k1" }))

    #expect(model.currentInboxItem == "a")
  }

  @Test func theSessionIsListedAfterARelaunch() async throws {
    let folder = try tempFolder()
    defer { try? FileManager.default.removeItem(atPath: folder) }
    let s = try KeptSource.card.session("a")
    let first = launched(folder, s)
    KeptSource.card.type("Use the staging key", on: s, in: first)
    await settle {
      (try? String(contentsOfFile: "\(folder)/drafts.json", encoding: .utf8))?.contains("staging") == true
    }

    #expect(launched(folder, closed(s)).inboxRows == ["a"])
  }

  // MARK: Under a filter

  @Test func anInboxWhoseFilterHidesKeptTextSaysSo() throws {
    let model = try model(kept: ["a"])
    model.apply(
      .success([prompted(orgSession("a", "haacked/x")), prompted(orgSession("b", "PostHog/posthog"))]), followups: nil)
    model.orgFilter = posthogOnly

    #expect(model.inboxRows.isEmpty)
    #expect(model.hiddenKeptText == 1)
    let hosted = inbox(model)
    #expect(hosted.staticTexts("Nothing needs you").isEmpty)
    #expect(hosted.staticTexts("Nothing in these orgs needs you").count == 1)
    #expect(hosted.elements.button("Show All") != nil)
  }

  @Test(arguments: [
    (0, 1, "1 session in an org the filter hides holds text that you typed and didn't send."),
    (0, 2, "2 sessions in orgs the filter hides hold text that you typed and didn't send."),
    (1, 2, "1 session in an org the filter hides needs you."),
  ])
  func theEmptyMessageNamesHiddenKeptTextAfterSessionsThatNeedYou(_ needing: Int, _ kept: Int, _ text: String) {
    #expect(InboxEmptyView.emptyMessage(hiddenNeedingYou: needing, hiddenKeptText: kept, scope: .orgs) == text)
  }
}
