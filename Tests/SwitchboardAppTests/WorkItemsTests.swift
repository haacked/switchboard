import Foundation
import SwiftUI
import SwitchboardCore
import Testing
import os

@testable import SwitchboardApp

private func item(_ id: String, _ title: String = "", section: String? = nil) -> WorkItem {
  WorkItem(
    source: "fixture", id: id, title: title.isEmpty ? "Item \(id)" : title, section: section, repo: "acme/ledger")
}

/// Item A without a repository.
private func bareItem() -> WorkItem {
  var bare = item("A")
  bare.repo = nil
  return bare
}

private func list(_ items: [WorkItem], error: String? = nil, polledAt: Int64? = 1) -> WorkItemList {
  WorkItemList(source: "fixture", view: "open", items: items, polledAt: polledAt, error: error)
}

private func source(
  _ id: String = "fixture", title: String = "Fixture", symbol: String = "shippingbox",
  views: [String] = ["open", "mine"],
  state: SourceDescriptor.State = .ready, ownPrompt: Bool? = nil, links: SourceDescriptor.Links? = nil,
  signIn: SignInProgress? = nil, sessionMcp: Bool? = nil
) -> SourceDescriptor {
  SourceDescriptor(
    id: id, title: title, symbol: symbol, kind: .extension, views: views.map { .init(id: $0, title: $0.capitalized) },
    state: state, ownPrompt: ownPrompt, links: links, signIn: signIn, sessionMcp: sessionMcp)
}

private let openPage = WorkItemsState.Page(source: "fixture", view: "open")

/// A model on the fixture's tab, whose list has `items`.
@MainActor private func itemsModel(_ items: [WorkItem], on model: BoardModel? = nil) -> BoardModel {
  let model = model ?? offlineModel()
  model.issueList = IssueList(
    viewer: nil, issues: [], sources: [], team: IssueTeam(), presets: [IssuePreset(name: "plain", prompt: "{url}")],
    defaultPreset: "plain")
  model.apply(itemSources: [source()])
  model.show(.source("fixture"))
  model.apply(itemList: list(items), for: openPage)
  return model
}

@MainActor private func shownNotice(_ model: BoardModel) -> WorkItemsNotice? {
  model.itemSource("fixture").flatMap { model.itemsNotice(model.itemsContent(of: $0), of: $0) }
}

@Suite struct WorkItemsContentTests {
  @Test(
    arguments: [
      (.needsSignIn, .needsSignIn), (.needsSettings, .needsSettings), (.needsApproval, .needsApproval),
      (.failed("broken"), .failed("broken")), (.ready, .loading),
    ] as [(SourceDescriptor.State, WorkItemsContent)])
  func aSourceWithNoListShowsItsState(_ state: SourceDescriptor.State, _ content: WorkItemsContent) {
    #expect(WorkItemsContent.of(state, list: nil, refusal: nil, query: "") == content)
  }

  @Test func aFailedFirstReadIsAFailureAndNotAnEndlessSkeleton() throws {
    #expect(WorkItemsContent.of(.ready, list: nil, refusal: "no sbd", query: "") == .failed("no sbd"))
    let unread = list([], error: "bad file", polledAt: nil)
    #expect(WorkItemsContent.of(.ready, list: unread, refusal: nil, query: "") == .failed("bad file"))
  }

  @Test func aFailureAfterAReadKeepsTheItems() throws {
    let read = list([item("A")], error: "bad file")
    let sections = [WorkItemSection(title: nil, items: [item("A")])]

    #expect(WorkItemsContent.of(.failed("bad file"), list: read, refusal: nil, query: "") == .sections(sections))
  }

  @Test func anEmptyViewAndASearchWithNoMatchDiffer() throws {
    #expect(WorkItemsContent.of(.ready, list: list([]), refusal: nil, query: "x") == .empty)
    #expect(WorkItemsContent.of(.ready, list: list([item("A")]), refusal: nil, query: "x") == .noMatch)
  }

  @Test func theSearchMatchesEachWordInAnyFieldCaseAndAccent() {
    let found = item("SEC-12", "Rotate the clé")

    #expect(found.matches("sec CLE"))
    #expect(found.matches("ledger"))
    #expect(!found.matches("sec missing"))
  }

  @Test func eachStateThatHidesTheListHasANotice() throws {
    for content in [.needsSignIn, .needsSettings, .needsApproval, .failed("why")] as [WorkItemsContent] {
      #expect(try #require(WorkItemsNotice(content, source: "Fixture", id: "fixture")).title.contains("Fixture"))
    }
    #expect(WorkItemsNotice(.empty, source: "Fixture", id: "fixture") == nil)
  }

  @Test(
    arguments: [(.needsSettings, "sb ext set acme.tickets"), (.needsApproval, "sb ext approve acme.tickets")]
      as [(WorkItemsContent, String)])
  func aNoticeNamesTheCommandThatHelps(_ content: WorkItemsContent, _ command: String) throws {
    #expect(try #require(WorkItemsNotice(content, source: "Tickets", id: "acme.tickets")).text.contains(command))
  }
}

@Suite struct WorkItemsSignInNoticeTests {
  private static let idle = SignInProgress(signedIn: false, waiting: false)
  private static let signedIn = SignInProgress(signedIn: true, waiting: false)
  private static let refused = SignInProgress(signedIn: false, waiting: false, error: "the user refused")
  private static let waiting = SignInProgress(signedIn: false, waiting: true)
  private static let waitingAgain = SignInProgress(signedIn: true, waiting: true)
  private static let browser = "Waiting for your browser…"

  private func notice(_ content: WorkItemsContent, _ signIn: SignInProgress?) -> WorkItemsNotice? {
    WorkItemsNotice(content, source: "Tickets", id: "acme.tickets", signIn: signIn)
  }

  /// What the tab shows in place of the list, how far the sign-in is, the notice's buttons, and what its text says.
  @Test(
    arguments: [
      (.needsSignIn, idle, ["Sign In"], "sign in"),
      (.needsSignIn, waiting, ["Open Again", "Cancel"], browser),
      (.needsSignIn, refused, ["Sign In"], "the user refused"),
      (.failed("the Keychain is locked"), idle, ["Try Again", "Sign In Again"], "the Keychain is locked"),
      (.failed("no answer"), signedIn, ["Try Again", "Sign In Again"], "no answer"),
      (.failed("no answer"), nil, ["Try Again"], "no answer"),
      (.failed("no answer"), waitingAgain, ["Open Again", "Cancel"], browser),
    ] as [(WorkItemsContent, SignInProgress?, [String], String)])
  func aNoticeOffersWhatHelpsNow(
    _ content: WorkItemsContent, _ signIn: SignInProgress?, _ buttons: [String], _ text: String
  ) throws {
    let shown = try #require(notice(content, signIn))

    #expect(shown.buttons.map(\.title) == buttons)
    #expect("\(shown.title)\n\(shown.text)".contains(text), "\(shown)")
  }

  /// sbd refuses a sign-in to an extension that isn't approved, whatever the last sign-in did.
  @Test(
    arguments: [(.needsApproval, "Review…"), (.needsSettings, "Open Settings…")] as [(WorkItemsContent, String)],
    [idle, refused, waiting, signedIn, nil])
  func aSourceThatNeedsSomethingElseFirstOffersThatAndNoSignIn(
    _ need: (content: WorkItemsContent, button: String), _ signIn: SignInProgress?
  ) throws {
    let titles = try #require(notice(need.content, signIn)).buttons.map(\.title)

    #expect(titles.sorted() == [need.button, "Try Again"].sorted())
  }

  @Test(arguments: [.loading, .empty, .noMatch, .sections([])] as [WorkItemsContent])
  func aSignedInSourceThatShowsItsListHasNoNotice(_ content: WorkItemsContent) {
    #expect(notice(content, Self.signedIn) == nil)
  }

  /// A failed Sign In Again says why beside the read's own error.
  @Test func aFailedReadsNoticeShowsBothErrors() throws {
    let text = try #require(notice(.failed("the Keychain is locked"), Self.refused)).text

    #expect(text.contains("the user refused") && text.contains("the Keychain is locked"))
  }

  /// An sbd or a source that says nothing about a sign-in in the browser gets no button for one.
  @Test func aNeededSignInWithoutProgressOffersOnlyTryAgain() throws {
    #expect(try #require(notice(.needsSignIn, nil)).buttons.map(\.title) == ["Try Again"])
  }

  @Test func theWaitingNoticeSaysThatTheBrowserDidNotOpen() throws {
    let signIn = SignInProgress(signedIn: false, waiting: true, error: "no browser")

    #expect(try #require(notice(.needsSignIn, signIn)).text == "no browser")
  }

  /// What VoiceOver says when the first progress turns into the second.
  @Test(
    arguments: [
      (idle, waiting, browser),
      (waiting, signedIn, "You're signed in to Tickets"),
      (waitingAgain, signedIn, "You're signed in to Tickets"),
      (idle, signedIn, "You're signed in to Tickets"),
      (waiting, refused, "the user refused"),
      (signedIn, refused, "the user refused"),
      (waiting, SignInProgress(signedIn: false, waiting: true, error: "no browser"), "no browser"),
      (waiting, idle, nil), (refused, idle, nil), (signedIn, idle, nil), (nil, signedIn, nil), (signedIn, nil, nil),
    ] as [(SignInProgress?, SignInProgress?, String?)])
  func voiceOverHearsHowTheSignInGoes(_ old: SignInProgress?, _ new: SignInProgress?, _ text: String?) {
    #expect(SignInProgress.announcement(from: old, to: new, source: "Tickets") == text)
  }

  /// A cancelled Sign In Again keeps the earlier sign-in, so it ends as one that worked does.
  @Test func voiceOverSaysNothingForACancelledSignInAgain() {
    func text(from old: SignInProgress) -> String? {
      SignInProgress.announcement(from: old, to: Self.signedIn, source: "Tickets", cancelled: true)
    }

    #expect(text(from: Self.waitingAgain) == nil)
    #expect(text(from: Self.waiting) == "You're signed in to Tickets", "sbd was already saving the tokens")
  }

  /// The progress of a Sign In Again that gets a question ends as one that worked does, and the progress of a second
  /// question doesn't change at all.
  @Test(
    arguments: [
      (waitingAgain, signedIn), (waiting, idle), (idle, idle), (signedIn, signedIn), (idle, signedIn),
    ] as [(SignInProgress, SignInProgress)])
  func voiceOverReadsTheQuestion(_ old: SignInProgress, _ new: SignInProgress) {
    let text = SignInProgress.announcement(from: old, to: new, source: "Tickets", question: .sample)

    #expect(text == ApprovedSignIn.sample.text(for: "Tickets"))
  }

  @Test func voiceOverReadsEachQuestionOnce() {
    let first = SignInQuestion(id: UUID(), hosts: .sample)
    let second = SignInQuestion(id: UUID(), hosts: .sample)
    func text(_ old: (SignInProgress, SignInQuestion?), _ new: (SignInProgress, SignInQuestion?)) -> String? {
      AnnouncedSignIn(progress: new.0, question: new.1)
        .announcement(after: .init(progress: old.0, question: old.1), source: "Tickets", cancelled: false)
    }
    let question = ApprovedSignIn.sample.text(for: "Tickets")

    #expect(text((Self.idle, nil), (Self.idle, first)) == question)
    #expect(text((Self.idle, first), (Self.idle, second)) == question)
    #expect(text((Self.waitingAgain, first), (Self.signedIn, first)) == nil)
    #expect(text((Self.waiting, nil), (Self.signedIn, nil)) == "You're signed in to Tickets")
  }

  @Test(
    arguments: [
      (nil, nil, nil), (false, idle, nil),
      (true, nil, "The session gets Tickets's MCP server."),
      (
        true, idle,
        "The session gets Tickets's MCP server and signs in to it itself."
      ),
    ] as [(Bool?, SignInProgress?, String?)])
  func startSaysThatTheSessionGetsTheServer(_ sessionMcp: Bool?, _ signIn: SignInProgress?, _ caption: String?) {
    #expect(source(title: "Tickets", signIn: signIn, sessionMcp: sessionMcp).sessionServerCaption == caption)
  }

  @Test func aDescriptorOfAnOlderSbdHasNoSignIn() throws {
    let text = """
      {"id": "fixture", "title": "Fixture", "symbol": "tray", "kind": "extension", "actions": [],
       "views": [{"id": "open", "title": "Open"}], "state": {"kind": "ready"}, "runsCode": false}
      """

    let source = try JSONCoding.decode(SourceDescriptor.self, from: text)

    #expect(source.id == "fixture" && source.state == .ready)
    #expect(source.signIn == nil && source.sessionMcp == nil)
  }
}

@MainActor
@Suite struct BoardModelSignInTests {
  private static let idle = SignInProgress(signedIn: false, waiting: false)

  /// A model on the tab of a source that needs a sign-in, whose `send` never opens a browser. sbd refuses a sign-in
  /// with `refusal` while it holds text.
  private func signInModel(
    refusal: OSAllocatedUnfairLock<String?> = .init(initialState: nil)
  ) throws -> (BoardModel, SentRequests) {
    let model = offlineModel()
    model.apply(itemSources: [source(state: .needsSignIn, signIn: Self.idle)])
    model.show(.source("fixture"))
    let sent = SentRequests()
    let start = try JSON(
      encoding: SignInStart(
        attempt: "a1", url: "https://auth.example.com/authorize", timeoutSeconds: 300, opened: true))
    model.send = { op, args in
      sent.append(op, args)
      guard op == "extension-signin" else { return .null }
      if let refusal = refusal.withLock({ $0 }) { throw Refusal(description: refusal) }
      return start
    }
    return (model, sent)
  }

  /// Holds the first sign-in request until the semaphore's signal and then fails it. Later ones succeed at once.
  private func holdFirstSignIn(
    _ model: BoardModel, _ sent: SentRequests, thenFail error: String
  ) -> DispatchSemaphore {
    let release = DispatchSemaphore(value: 0)
    let calls = Counter()
    model.send = { op, args in
      sent.append(op, args)
      guard op == "extension-signin" else { return .null }
      guard calls.increment() == 1 else { return .null }
      release.wait()
      throw Refusal(description: error)
    }
    return release
  }

  private func signInRequests(_ sent: SentRequests) -> [String] { sent.ops.filter { $0.hasPrefix("extension-") } }

  /// The 5 second poll shows how the sign-in goes, so the app doesn't wait for its end.
  @Test func signInSendsOneRequestAndNoWait() async throws {
    let (model, sent) = try signInModel()

    model.signIn(to: "fixture")
    await sent.wait(for: "extension-signin")
    try await Task.sleep(for: .milliseconds(100))

    #expect(signInRequests(sent) == ["extension-signin"])
    #expect(sent.value.first { $0.op == "extension-signin" }?.args == ["id": "fixture"])
    #expect(model.actionError == nil)
  }

  /// sbd answers a sign-in only after it asked two servers for their metadata, which can take 30 seconds.
  @Test func aCancelReachesSbdWhileTheSignInRequestIsOnItsWay() async throws {
    let (model, sent) = try signInModel()
    let release = DispatchSemaphore(value: 0)
    let answered = Counter()
    defer { release.signal() }
    model.send = { op, args in
      sent.append(op, args)
      guard op == "extension-signin" else { return .null }
      release.wait()
      answered.increment()
      return .null
    }
    model.signIn(to: "fixture")
    await sent.wait(for: "extension-signin")

    model.cancelSignIn(of: "fixture")
    await sent.wait(for: "extension-signin-cancel")

    #expect(signInRequests(sent) == ["extension-signin", "extension-signin-cancel"])
    #expect(sent.value.last { $0.op == "extension-signin-cancel" }?.args == ["id": "fixture"])
    #expect(answered.value == 0)
  }

  @Test func onlyANewerSignInMakesTheModelForgetACancel() async throws {
    let (model, sent) = try signInModel()
    func poll(waiting: Bool, askedAt: Int64) {
      let signIn = SignInProgress(signedIn: true, waiting: waiting)
      model.apply(itemSources: [source(signIn: signIn)], askedAt: askedAt)
    }
    func isCancel() -> Bool? { model.work.signIns["fixture"]?.isCancel }
    poll(waiting: true, askedAt: nowMs())

    model.cancelSignIn(of: "fixture")
    await sent.wait(for: "extension-signin-cancel")
    #expect(isCancel() == true)
    let cancelled = try #require(model.work.signIns["fixture"]).askedAt
    poll(waiting: false, askedAt: cancelled + 1)
    #expect(isCancel() == true)
    poll(waiting: true, askedAt: 0)
    #expect(isCancel() == true, "the poll began before the cancel")
    poll(waiting: false, askedAt: cancelled + 1)
    poll(waiting: true, askedAt: cancelled)
    #expect(isCancel() == true, "the poll began in the cancel's millisecond")

    poll(waiting: false, askedAt: cancelled + 1)
    poll(waiting: true, askedAt: cancelled + 1)
    #expect(isCancel() == false)
  }

  /// The next sign-in can be another person's. sbd answers no items until its first read with that sign-in.
  @Test func theItemsOfAnEarlierSignInDoNotComeBack() throws {
    let model = itemsModel([item("A")])
    try #require(model.work.lists[openPage]?.items.count == 1)

    model.apply(itemSources: [source(state: .needsSignIn, signIn: Self.idle)])
    model.apply(itemSources: [source(signIn: SignInProgress(signedIn: true, waiting: false))])
    model.apply(itemList: list([], error: "no answer", polledAt: nil), for: openPage)

    #expect(model.work.lists[openPage]?.items.isEmpty == true)
  }

  /// sbd fails the request of a sign-in that a cancel or a newer sign-in ended. That is no news to the user.
  @Test(arguments: [true, false]) func theLateFailureOfAnEndedSignInShowsNothing(_ cancels: Bool) async throws {
    let (model, sent) = try signInModel()
    let release = holdFirstSignIn(model, sent, thenFail: "a newer sign-in replaced this one")
    func notice() -> WorkItemsNotice? { shownNotice(model) }
    model.signIn(to: "fixture")
    await sent.wait(for: "extension-signin")
    #expect(notice()?.buttons.map(\.title) == ["Open Again", "Cancel"])

    if cancels {
      model.cancelSignIn(of: "fixture")
      await sent.wait(for: "extension-signin-cancel")
    } else {
      model.signIn(to: "fixture")
      await settle { model.work.signIns["fixture"]?.isSending == false }
    }
    let shown = notice()
    #expect(shown?.buttons.map(\.title) == (cancels ? ["Sign In"] : ["Open Again", "Cancel"]))
    release.signal()
    try await Task.sleep(for: .milliseconds(200))

    #expect(notice() == shown)
  }

  /// The sign-in still waits, so the user can visit the page another way or open it again.
  @Test func aBrowserThatDidNotOpenShowsWhileTheSignInWaits() async throws {
    let (model, _) = try signInModel()
    let start = try JSON(
      encoding: SignInStart(
        attempt: "a1", url: "https://auth.example.com/authorize", timeoutSeconds: 300, opened: false,
        openError: "no browser"))
    model.send = { op, _ in op == "extension-signin" ? start : .null }
    func notice() -> WorkItemsNotice? { shownNotice(model) }

    model.signIn(to: "fixture")
    await settle { notice()?.text.contains("no browser") == true }
    #expect(notice()?.text.contains("no browser") == true)
    #expect(notice()?.buttons.map(\.title) == ["Open Again", "Cancel"])

    model.apply(itemSources: [source(state: .needsSignIn, signIn: Self.idle)])
    model.apply(itemSources: [source(state: .needsSignIn, signIn: SignInProgress(signedIn: false, waiting: true))])
    #expect(notice()?.text.contains("no browser") == false)
  }

  /// What the polls list after sbd refused a click, with one more poll that lists the source as it was at the click.
  enum Fix: String, CaseIterable, Sendable {
    case newManifest, approval, removal

    func polls(_ error: String) -> [[SourceDescriptor]] {
      func needsSignIn(_ error: String? = nil) -> [SourceDescriptor] {
        [source(state: .needsSignIn, signIn: SignInProgress(signedIn: false, waiting: false, error: error))]
      }
      switch self {
      case .newManifest: return [needsSignIn(error), needsSignIn()]
      case .approval:
        return [[source(state: .needsApproval, signIn: .init(signedIn: false, waiting: false))], needsSignIn()]
      case .removal: return [[], needsSignIn()]
      }
    }
  }

  private func refusedModel(_ error: String) async throws -> (BoardModel, () -> String?) {
    let (model, _) = try signInModel(refusal: .init(initialState: error))
    let text = { shownNotice(model)?.text }
    model.signIn(to: "fixture")
    await settle { model.work.signIns["fixture"]?.problem != nil }
    #expect(text() == error)
    return (model, text)
  }

  @Test(arguments: Fix.allCases) func anErrorGoesOnceItsCauseIsFixed(_ fix: Fix) async throws {
    let (model, text) = try await refusedModel("no client")

    for poll in fix.polls("no client") { model.apply(itemSources: poll) }

    #expect(text()?.contains("no client") == false)
  }

  /// sbd keeps no error of a request that it never got, so only the app can show it.
  @Test func anErrorThatSbdDoesNotKnowStaysWhileNothingChanges() async throws {
    let (model, text) = try await refusedModel("no answer from sbd")

    model.apply(itemSources: [source(state: .needsSignIn, signIn: Self.idle)])

    #expect(text() == "no answer from sbd")
  }

  /// The answer to an older request must not count for a source that left the list and came back.
  @Test func aRemovedSourcesRequestDoesNotAnswerForTheNewSource() async throws {
    let (model, sent) = try signInModel()
    let release = holdFirstSignIn(model, sent, thenFail: "the old one failed")
    model.signIn(to: "fixture")
    await sent.wait(for: "extension-signin")
    model.apply(itemSources: [])
    model.apply(itemSources: [source(state: .needsSignIn, signIn: Self.idle)])
    model.signIn(to: "fixture")
    await settle { model.work.signIns["fixture"]?.isSending == false }

    release.signal()
    try await Task.sleep(for: .milliseconds(200))

    #expect(model.work.signIns["fixture"]?.problem == nil)
  }

  /// A poll that read the sources before the sign-in began can arrive after its answer.
  @Test func anOlderPollDoesNotHideThatTheBrowserDidNotOpen() async throws {
    let (model, _) = try signInModel()
    let start = try JSON(
      encoding: SignInStart(
        attempt: "a1", url: "https://auth.example.com/authorize", timeoutSeconds: 300, opened: false,
        openError: "no browser"))
    model.send = { op, _ in op == "extension-signin" ? start : .null }
    model.signIn(to: "fixture")
    await settle { model.work.signIns["fixture"]?.problem != nil }

    model.apply(itemSources: [source(state: .needsSignIn, signIn: Self.idle)], askedAt: 0)
    model.apply(itemSources: [source(state: .needsSignIn, signIn: SignInProgress(signedIn: false, waiting: true))])

    let notice = try #require(shownNotice(model))
    #expect(notice.text.contains("no browser"))
  }

  /// The error of each request can quote text that a server chose.
  @Test(arguments: ["refused", "unopened", "cancel"]) func anErrorShowsNoTerminalCode(_ kind: String) async throws {
    let (model, _) = try signInModel()
    let bad = "no\u{1B}[31m answer\u{7}\nhere"
    let start = try JSON(
      encoding: SignInStart(attempt: "a1", url: "u", timeoutSeconds: 300, opened: false, openError: bad))
    model.send = { op, _ in
      guard op.hasPrefix("extension-") else { return .null }
      if kind == "unopened" { return start }
      throw Refusal(description: bad)
    }
    if kind == "cancel" {
      model.apply(itemSources: [source(state: .needsSignIn, signIn: SignInProgress(signedIn: false, waiting: true))])
      model.cancelSignIn(of: "fixture")
    } else {
      model.signIn(to: "fixture")
    }
    await settle { model.work.signIns["fixture"]?.problem != nil }

    let notice = try #require(shownNotice(model))
    #expect(notice.text.hasSuffix("no answer here"), "\(notice.text.debugDescription)")
  }

  @Test func aRefusedCancelShowsWhileTheSignInWaits() async throws {
    let (model, _) = try signInModel()
    model.apply(itemSources: [source(state: .needsSignIn, signIn: SignInProgress(signedIn: false, waiting: true))])
    model.send = { op, _ in
      if op == "extension-signin-cancel" { throw Refusal(description: "no answer from sbd") }
      return .null
    }
    func notice() -> WorkItemsNotice? { shownNotice(model) }

    model.cancelSignIn(of: "fixture")
    await settle { notice()?.text == "no answer from sbd" }

    #expect(notice()?.text == "no answer from sbd")
    #expect(model.actionError == nil)
  }

  @Test func aRefusedSignInShowsInTheNoticeUntilTheNextOne() async throws {
    let refusal = OSAllocatedUnfairLock<String?>(initialState: "no answer from the server")
    let (model, sent) = try signInModel(refusal: refusal)
    let shown = { shownNotice(model)?.text.contains("no answer from the server") == true }
    #expect(!shown())

    model.signIn(to: "fixture")
    await settle { shown() }

    #expect(shown())
    #expect(shownNotice(model)?.buttons.map(\.title) == ["Sign In"])
    #expect(model.actionError == nil)

    refusal.withLock { $0 = nil }
    model.signIn(to: "fixture")
    await settle { sent.ops.count { $0 == "extension-signin" } == 2 && !shown() }

    #expect(!shown())
  }

  @Test func theNoticeFollowsTheSourceThatEachPollLists() throws {
    let (model, _) = try signInModel()
    func buttons() -> [String]? {
      shownNotice(model)?.buttons.map(\.title)
    }
    #expect(buttons() == ["Sign In"])

    model.apply(itemSources: [source(state: .needsSignIn, signIn: SignInProgress(signedIn: false, waiting: true))])
    #expect(buttons() == ["Open Again", "Cancel"])

    model.apply(itemSources: [source(signIn: SignInProgress(signedIn: true, waiting: false))])
    model.apply(itemList: list([item("A")]), for: openPage)
    #expect(buttons() == nil)
    #expect(model.shownItems(of: "fixture").map(\.id) == ["A"])
  }
}

/// sbd can answer a sign-in with a question about its hosts.
extension BoardModelSignInTests {
  private func question(_ model: BoardModel) -> SignInQuestion? { model.signInQuestion(of: "fixture") }

  private func progress(_ model: BoardModel) -> SignInProgress? {
    model.itemSource("fixture").flatMap { model.signInProgress(of: $0) }
  }

  private func startReply() throws -> JSON {
    try JSON(
      encoding: SignInStart(
        attempt: "a1", url: "https://auth.example.com/authorize", timeoutSeconds: 300, opened: true))
  }

  /// A model that sent a sign-in to `source` and got the question about `hosts`. sbd begins the sign-in once a
  /// request names exactly these hosts.
  private func askedModel(
    _ source: SourceDescriptor? = nil, about hosts: SignInHosts = .sample, listed: Bool = true
  ) async throws -> (BoardModel, SentRequests) {
    let (model, sent) = try signInModel()
    if let source { model.apply(itemSources: [source]) }
    if !listed { model.apply(itemSources: []) }
    let asked = ApprovedSignIn(server: ApprovedSignIn.sample.server, hosts: hosts)
    let asks = try JSON(encoding: SignInAnswer.question(asked))
    let yes = try JSON(encoding: asked)
    let start = try startReply()
    model.send = { op, args in
      sent.append(op, args)
      guard op == "extension-signin" else { return .null }
      // sbd's reply comes in a later millisecond than the request, and the tests of the read times depend on it.
      Thread.sleep(forTimeInterval: 0.002)
      return args["answer"] == yes ? start : asks
    }
    model.signIn(to: "fixture")
    await settle { question(model) != nil }
    try #require(question(model) != nil)
    return (model, sent)
  }

  private func hostedTab(_ model: BoardModel) -> HostedView {
    HostedView(WorkItemsView(sourceID: "fixture").environmentObject(model).frame(width: 900, height: 600))
  }

  /// Open Again gets the question while the source already waits.
  @Test(arguments: [false, true]) func aQuestionIsNoWaitingSignIn(_ isOpenAgain: Bool) async throws {
    let before = source(state: .needsSignIn, signIn: SignInProgress(signedIn: false, waiting: isOpenAgain))

    let (model, sent) = try await askedModel(before)

    #expect(question(model)?.hosts == .sample)
    #expect(progress(model) == Self.idle)
    #expect(shownNotice(model)?.title != SignInProgress.waitingText)
    #expect(model.actionError == nil)
    #expect(signInRequests(sent) == ["extension-signin"])
    #expect(sent.value.first { $0.op == "extension-signin" }?.args == ["id": "fixture"])
  }

  @Test func theYesSendsTheHostsAndBeginsTheSignIn() async throws {
    let (model, sent) = try await askedModel()

    model.signIn(to: "fixture", answer: .sample)
    #expect(question(model) == nil)
    await settle { model.work.signIns["fixture"]?.isSending == false }

    #expect(signInRequests(sent) == ["extension-signin", "extension-signin"])
    let answer = try JSON(encoding: ApprovedSignIn.sample)
    #expect(sent.value.last { $0.op == "extension-signin" }?.args == ["id": "fixture", "answer": answer])
    #expect(question(model) == nil)
    #expect(progress(model)?.waiting == true)
  }

  /// sbd asks again when the hosts changed between the question and the yes.
  @Test func aYesToOldHostsGetsANewQuestion() async throws {
    let (model, sent) = try await askedModel(about: .changed)
    let first = try #require(question(model))

    model.signIn(to: "fixture", answer: .sample)
    await settle { question(model) != nil }

    let second = try #require(question(model))
    #expect(second.asked == .changed)
    #expect(second.id != first.id)
    let answered = try JSON(encoding: ApprovedSignIn.sample)
    #expect(sent.value.last { $0.op == "extension-signin" }?.args["answer"] == answered)
    #expect(progress(model)?.waiting == false)
  }

  /// Nothing waits in sbd after a question, and a cancel could end a sign-in that `sb ext signin` began.
  @Test func theCancelOfAQuestionSendsNothing() async throws {
    let (model, sent) = try await askedModel()

    model.dropSignInQuestion(of: "fixture")
    #expect(question(model) == nil)
    await pause()
    model.apply(itemSources: [source(state: .needsSignIn, signIn: Self.idle)])

    #expect(question(model) == nil)
    #expect(signInRequests(sent) == ["extension-signin"])
    #expect(shownNotice(model)?.buttons.map(\.title) == ["Sign In"])
  }

  @Test func aNewerSignInRemovesTheQuestionAtOnce() async throws {
    let (model, _) = try await askedModel()

    model.signIn(to: "fixture")

    #expect(question(model) == nil)
  }

  /// When a read of the sources began: before the app's request, at it, at the question, or after the question.
  enum ReadTime: String, Sendable, CaseIterable { case beforeTheRequest, atTheRequest, atTheQuestion, afterTheQuestion }

  /// What a read says about the source.
  enum Read: String, Sendable, CaseIterable {
    case notListed, noSignIn, signedOut, signedIn, waiting

    var sources: [SourceDescriptor] {
      switch self {
      case .notListed: []
      case .noSignIn: [source(signIn: nil)]
      case .signedOut: [source(state: .needsSignIn, signIn: .init(signedIn: false, waiting: false))]
      case .signedIn: [source(signIn: .init(signedIn: true, waiting: false))]
      case .waiting: [source(state: .needsSignIn, signIn: .init(signedIn: false, waiting: true))]
      }
    }
  }

  struct ReadRow: Sendable, CustomTestStringConvertible {
    let time: ReadTime
    let read: Read
    var testDescription: String { "\(read.rawValue) \(time.rawValue)" }

    /// Only a read from a later millisecond than the request can say that the source has no sign-in in the browser.
    /// The question came in a later millisecond than the request.
    var endsTheRequest: Bool {
      (time == .atTheQuestion || time == .afterTheQuestion) && (read == .notListed || read == .noSignIn)
    }
    /// sbd ended the sign-in before it asked, so only a newer read can show one that began outside the app.
    var showsAWait: Bool { read == .waiting && time == .afterTheQuestion }

    static let all = ReadTime.allCases.flatMap { time in Read.allCases.map { ReadRow(time: time, read: $0) } }
  }

  @Test(arguments: ReadRow.all) func aReadEndsTheQuestionOnlyForASourceWithoutASignIn(_ row: ReadRow) async throws {
    let (model, _) = try await askedModel()
    let request = try #require(model.work.signIns["fixture"])
    let asked = try #require(request.askedAboutHostsAt)
    let askedAt =
      switch row.time {
      case .beforeTheRequest: request.askedAt - 1
      case .atTheRequest: request.askedAt
      case .atTheQuestion: asked
      case .afterTheQuestion: asked + 1
      }

    model.apply(itemSources: row.read.sources, askedAt: askedAt)

    #expect((question(model) == nil) == row.endsTheRequest)
    #expect((model.work.signIns["fixture"] == nil) == row.endsTheRequest)
    model.dropSignInQuestion(of: "fixture")
    #expect((progress(model)?.waiting == true) == row.showsAWait)
  }

  /// What the app knew of the source when the question came, and the reads after it.
  @Test(
    arguments: [nil, false, true] as [Bool?], [[Read.signedIn], [.signedOut, .signedIn], [.waiting, .signedIn]])
  func noSignInFromOutsideEndsTheQuestion(_ wasSignedIn: Bool?, _ reads: [Read]) async throws {
    let before = wasSignedIn.map { source(signIn: SignInProgress(signedIn: $0, waiting: false)) }
    let (model, _) = try await askedModel(before, listed: wasSignedIn != nil)
    let asked = try #require(model.work.signIns["fixture"]?.askedAboutHostsAt)

    for (place, read) in reads.enumerated() {
      model.apply(itemSources: read.sources, askedAt: asked + Int64(place) + 1)
    }

    #expect(question(model)?.asked == .sample)
  }

  /// The tab offers Sign In Again for a source that is ready and whose list failed.
  @Test(arguments: [false, true]) func theQuestionOfAReadySourceStays(_ signedIn: Bool) async throws {
    let ready = source(signIn: SignInProgress(signedIn: signedIn, waiting: false))
    let (model, _) = try await askedModel(ready)

    for _ in 0..<2 { model.apply(itemSources: [ready]) }

    #expect(question(model)?.hosts == .sample)
  }

  /// What sbd answers to a request after a read of the sources that began later.
  enum LateReply: String, Sendable, CaseIterable { case question, start }

  /// A read that began in the request's millisecond, or in a later one, with the reply that follows it.
  struct LateReplyRow: Sendable, CustomTestStringConvertible {
    let read: Read
    let isLater: Bool
    let reply: LateReply
    var testDescription: String {
      "\(read.rawValue) \(isLater ? "after" : "in the millisecond of") the request, then a \(reply.rawValue)"
    }

    static let all = [Read.notListed, .noSignIn, .signedOut].flatMap { read in
      [false, true].flatMap { isLater in
        LateReply.allCases.map { LateReplyRow(read: read, isLater: isLater, reply: $0) }
      }
    }
  }

  /// A read that ends the request also ends the reply that is still on its way.
  @Test(arguments: LateReplyRow.all) func aReadWithoutASignInEndsTheReplyOnItsWay(_ row: LateReplyRow) async throws {
    let (read, isLater, reply) = (row.read, row.isLater, row.reply)
    let (model, sent) = try signInModel()
    let release = DispatchSemaphore(value: 0)
    let answer = try reply == .question ? JSON(encoding: SignInAnswer.question(.sample)) : startReply()
    model.send = { op, args in
      sent.append(op, args)
      guard op == "extension-signin" else { return .null }
      release.wait()
      return answer
    }
    model.signIn(to: "fixture")
    await sent.wait(for: "extension-signin")
    let request = try #require(model.work.signIns["fixture"])

    model.apply(itemSources: read.sources, askedAt: request.askedAt + (isLater ? 1 : 0))
    release.signal()
    await pause()

    let ends = isLater && read != .signedOut
    #expect((model.work.signIns["fixture"] == nil) == ends)
    #expect((question(model) != nil) == (!ends && reply == .question))
    #expect((progress(model)?.waiting == true) == (read == .signedOut && reply == .start))
    #expect(model.work.signIns["fixture"]?.isSending != true)
  }

  @Test(arguments: [true, false]) func theLateQuestionOfAnEndedSignInShowsNothing(_ cancels: Bool) async throws {
    let (model, sent) = try signInModel()
    let release = DispatchSemaphore(value: 0)
    let calls = Counter()
    let asks = try JSON(encoding: SignInAnswer.question(ApprovedSignIn.sample))
    let start = try startReply()
    model.send = { op, args in
      sent.append(op, args)
      guard op == "extension-signin" else { return .null }
      guard calls.increment() == 1 else { return start }
      release.wait()
      return asks
    }
    model.signIn(to: "fixture")
    await sent.wait(for: "extension-signin")
    if cancels {
      model.cancelSignIn(of: "fixture")
      await sent.wait(for: "extension-signin-cancel")
    } else {
      model.signIn(to: "fixture")
      await settle { model.work.signIns["fixture"]?.isSending == false }
    }
    let shown = shownNotice(model)

    release.signal()
    await pause()

    #expect(question(model) == nil)
    #expect(shownNotice(model) == shown)
  }

  /// The replies hold the keys of a sign-in that began too, so only the damaged question can stop the app from waiting.
  @Test(
    arguments: [
      Named("null", .null), Named("list", []), Named("text", "id.acme.example"),
      Named("no token host", ["issuer": "id.acme.example", "page": "login.umbrella.example"]),
      Named(
        "hosts without a server",
        [
          "issuer": "id.acme.example", "page": "login.umbrella.example", "token": "tokens.initech.example",
        ]),
    ] as [Named<JSON>])
  func aDamagedQuestionIsAnError(_ damaged: Named<JSON>) async throws {
    let (model, _) = try signInModel()
    var fields = try #require(try startReply().object)
    fields["question"] = damaged.value
    let reply = JSON.object(fields)
    model.send = { op, _ in op == "extension-signin" ? reply : .null }

    model.signIn(to: "fixture")
    await settle { progress(model)?.error != nil }

    #expect(question(model) == nil)
    let shown = try #require(progress(model))
    #expect(shown.error?.isEmpty == false)
    #expect(!shown.waiting)
    #expect(shownNotice(model)?.buttons.map(\.title) == ["Sign In"])
  }

  // MARK: The drawn tab

  /// The question takes the place of the sign-in buttons, for a source without a sign-in and for a failed read.
  @Test(arguments: [false, true]) func theTabShowsTheQuestionAndNoSignInButton(_ isFailedRead: Bool) async throws {
    let signedIn = source(signIn: SignInProgress(signedIn: true, waiting: false))
    let (model, _) = try await askedModel(isFailedRead ? signedIn : nil)
    if isFailedRead { model.apply(itemList: list([], error: "no answer", polledAt: nil), for: openPage) }

    let tab = hostedTab(model)

    #expect(tab.currentElements().missingParts(of: .sample, name: "Fixture") == [])
    #expect(tab.currentElements().button("Continue") != nil)
    #expect(tab.currentElements().button("Cancel") != nil)
    for title in ["Sign In", "Sign In Again", "Open Again"] {
      #expect(tab.currentElements().button(title) == nil, "\(title)")
    }
  }

  /// sbd refuses a sign-in to a source that needs something else first.
  @Test(
    arguments: [(.needsApproval, "Review…"), (.needsSettings, "Open Settings…")] as [(SourceDescriptor.State, String)])
  func theTabShowsWhatTheSourceNeedsBeforeTheQuestion(
    _ state: SourceDescriptor.State, _ button: String
  ) async throws {
    let (model, _) = try await askedModel()
    model.apply(itemSources: [source(state: state, signIn: Self.idle)])

    let tab = hostedTab(model)

    #expect(tab.currentElements().button(button) != nil)
    #expect(tab.currentElements().button("Continue") == nil)
  }

  /// Settings offers a sign-in also when the tab says that the source needs settings.
  @Test(arguments: [(.needsSignIn, true), (.needsSettings, false)] as [(SourceDescriptor.State, Bool)])
  func settingsIsSilentOnlyWhileTheTabShowsTheQuestionToo(
    _ state: SourceDescriptor.State, _ tabSpeaks: Bool
  ) async throws {
    let (model, _) = try await askedModel()
    model.apply(itemSources: [source(state: state, signIn: Self.idle)])
    let asked = try #require(question(model))

    #expect(model.tabAnnouncesSignIn(of: "fixture", question: asked) == tabSpeaks)
    #expect(model.tabAnnouncesSignIn(of: "fixture", question: nil))
    model.show(.inbox)
    #expect(!model.tabAnnouncesSignIn(of: "fixture", question: asked))
  }

  @Test func continueInTheTabSendsTheShownHosts() async throws {
    let (model, sent) = try await askedModel()
    let tab = hostedTab(model)
    await settle { tab.currentElements().button("Continue")?.isEnabled == true }

    try #require(tab.currentElements().button("Continue")).press()
    await settle { signInRequests(sent).count == 2 }

    #expect(signInRequests(sent) == ["extension-signin", "extension-signin"])
    let answer = try JSON(encoding: ApprovedSignIn.sample)
    #expect(sent.value.last { $0.op == "extension-signin" }?.args == ["id": "fixture", "answer": answer])
  }

  @Test func cancelInTheTabSendsNothing() async throws {
    let (model, sent) = try await askedModel()
    let tab = hostedTab(model)

    try #require(tab.currentElements().button("Cancel")).press()
    await settle { question(model) == nil }
    await pause()

    #expect(question(model) == nil)
    #expect(signInRequests(sent) == ["extension-signin"])
    #expect(tab.currentElements().button("Sign In") != nil)
  }
}

@Suite struct WorkItemSectionTests {
  private func layout(_ items: [WorkItem]) -> [String] {
    WorkItemSection.sections(items).map { "\($0.title ?? "-"): \($0.items.map(\.id).joined(separator: ","))" }
  }

  @Test func sectionsGoByTheirFirstItemAndTheRestGoLast() {
    let items = [
      item("A"), item("B", section: "Low"), item("C", section: "High"), item("D", section: "Low"),
      item("E", section: ""),
    ]

    #expect(layout(items) == ["Low: B,D", "High: C", "Other: A,E"])
  }

  @Test func itemsWithNoSectionsHaveNoHeading() {
    #expect(layout([item("A"), item("B")]) == ["-: A,B"])
  }

  /// Two headings with one title would give two sections one id.
  @Test func aSourcesOwnOtherSectionTakesTheRest() {
    #expect(layout([item("A", section: "Other"), item("B"), item("C", section: "Low")]) == ["Low: C", "Other: A,B"])
  }

  @Test func aRepeatedIdHasOneRow() {
    #expect(layout([item("A"), item("A", section: "Low")]) == ["-: A"])
  }
}

@MainActor
@Suite struct BoardModelItemsTests {
  /// The arguments of the `items-start` that `action` sends.
  private func startArgs(of model: BoardModel, _ action: (BoardModel) -> Void) async -> [String: JSON]? {
    let sent = SentRequests()
    model.send = { op, args in
      sent.append(op, args)
      return .null
    }
    action(model)
    await sent.wait(for: "items-start")
    return sent.value.first { $0.op == "items-start" }?.args
  }

  @Test func aSourceGetsATabAfterTheBuiltInOnes() {
    let model = offlineModel()
    let builtIn = model.tabs.count
    model.apply(itemSources: [source()])

    #expect(model.tabs.count == builtIn + 1)
    #expect(model.tabs.last?.title == "Fixture")
    #expect(model.tabs.last?.symbol == "shippingbox")
    #expect(model.tabs.last?.shortcut == .showView(builtIn + 1))
  }

  /// Issues has its own tab. The source that sbd lists after it gets the next number key.
  @Test func issuesGetsNoSecondTabAndAnotherBuiltInSourceGetsOne() {
    let model = offlineModel()
    let builtIn = model.tabs
    var issues = source(Issues.sourceId, title: Issues.sourceTitle)
    issues.kind = .builtIn
    var linear = source("linear", title: "Linear")
    linear.kind = .builtIn

    model.apply(itemSources: [issues])
    #expect(model.tabs == builtIn)

    model.apply(itemSources: [issues, linear])
    #expect(model.tabs.map(\.view) == builtIn.map(\.view) + [.source("linear")])
    #expect(model.tabs.last?.shortcut == .showView(builtIn.count + 1))
  }

  @Test func aSourceWithNoTitleOrAnUnknownSymbolStillGetsADrawableTab() {
    let model = offlineModel()
    model.apply(itemSources: [source(title: "", symbol: "no.such.symbol")])

    #expect(model.tabs.last?.title == "fixture")
    #expect(model.tabs.last?.symbol == MainView.source("fixture").symbol)
  }

  @Test func aSourceThatGoesAwayLeavesItsTabForTheInbox() throws {
    let model = itemsModel([item("A")])
    #expect(model.mainView == .source("fixture"))

    model.apply(itemSources: [])

    #expect(model.mainView == .inbox)
  }

  @Test func theTabsCountIsTheSources() {
    let model = offlineModel()
    var counted = source()
    counted.count = 7
    model.apply(itemSources: [counted])

    #expect(model.viewCount(.source("fixture"), now: 0) == 7)
  }

  @Test func movesFollowTheDrawnOrderAcrossSections() throws {
    let model = itemsModel([item("A", section: "One"), item("B", section: "Two"), item("C", section: "One")])
    var seen = [model.currentItem(of: "fixture")?.id]
    for _ in 0..<3 {
      model.moveItem(of: "fixture", by: 1)
      seen.append(model.currentItem(of: "fixture")?.id)
    }

    #expect(seen == ["A", "C", "B", "A"])
  }

  @Test func nextAndPreviousSessionMoveTheItemOnTheTab() {
    let model = itemsModel([item("A"), item("B")])

    model.selectAdjacentSession(by: 1)
    #expect(model.currentItem(of: "fixture")?.id == "B")
    model.selectAdjacentSession(by: -1)
    #expect(model.currentItem(of: "fixture")?.id == "A")
    #expect(model.selection == nil)
  }

  @Test func aFocusedItemThatTheSearchHidesGivesWayToTheFirstRow() throws {
    let model = itemsModel([item("A", "Item-A"), item("B")])
    model.work.focus["fixture"] = "B"
    model.work.queries["fixture"] = "Item-A"

    #expect(model.currentItem(of: "fixture")?.id == "A")
  }

  @Test func aPickedViewThatTheSourceDropsGivesWayToTheFirst() {
    let model = offlineModel()
    model.apply(itemSources: [source()])
    model.showItems("mine", of: "fixture")
    #expect(model.itemView(of: "fixture") == "mine")

    model.apply(itemSources: [source(views: ["all"])])

    #expect(model.itemView(of: "fixture") == "all")
  }

  @Test func startSendsTheItemThePresetAndNoFolder() async {
    let args = await startArgs(of: itemsModel([item("A")])) { model in
      model.startItem(item("A")) {
        Issue.record("an item with a repository asked for a folder")
        return nil
      }
    }

    #expect(args == ["source": "fixture", "id": "A", "preset": "plain"])
  }

  /// sbd has its own default preset, so a failed read of the presets doesn't block a start.
  @Test func startWithoutPresetsLeavesTheChoiceToSbd() async {
    let model = itemsModel([item("A")])
    model.issueList = nil

    #expect(await startArgs(of: model) { $0.startItem(item("A")) } == ["source": "fixture", "id": "A"])
  }

  /// The source's own prompt wins over the remembered preset, and a preset that the user picks wins over both.
  @Test func startOnASourceWithItsOwnPromptSendsOnlyAPickedPreset() async {
    let model = itemsModel([item("A")])
    model.apply(itemSources: [source(ownPrompt: true)])

    #expect(await startArgs(of: model) { $0.startItem(item("A")) } == ["source": "fixture", "id": "A"])

    let picked = itemsModel([item("A")])
    picked.apply(itemSources: [source(ownPrompt: true)])
    let plain = IssuePreset(name: "plain", prompt: "{url}")
    #expect(
      await startArgs(of: picked) { $0.startItem(item("A"), preset: plain) }
        == ["source": "fixture", "id": "A", "preset": "plain"])
  }

  /// A pick of no project is a pick, so the default doesn't come back.
  @Test func startUsesThePickedProjectElseTheOneOfTheRepositorysSessions() {
    let model = itemsModel([item("A"), item("B")], on: appliedModel([orgSession("s1", "acme/ledger", group: "g1")]))
    #expect(model.itemGroup(item("A")) == "g1")

    model.pickItemGroup("g9", for: item("A"))
    #expect(model.itemGroup(item("A")) == "g9")
    model.pickItemGroup(nil, for: item("A"))
    #expect(model.itemGroup(item("A")) == nil)
    #expect(model.itemGroup(item("B")) == "g1")
  }

  @Test func startSendsThePickedProject() async {
    let model = itemsModel([item("A")])
    model.pickItemGroup("g9", for: item("A"))

    let args = await startArgs(of: model) { $0.startItem(item("A")) }

    #expect(args == ["source": "fixture", "id": "A", "preset": "plain", "group": "g9"])
  }

  /// The second click on Clone sends nothing.
  @Test func cloneStartsTheItemInTheClone() async {
    let model = itemsModel([item("A")])
    let sent = SentRequests()
    model.send = { op, args in
      sent.append(op, args)
      return op == "issues-clone" ? ["path": "/dev/acme/ledger"] : .null
    }

    model.cloneAndStartItem(item("A"))
    model.cloneAndStartItem(item("A"))
    await settle { !model.itemState(item("A")).starting }

    #expect(sent.value.filter { $0.op == "issues-clone" }.map(\.args) == [["repo": "acme/ledger"]])
    #expect(sent.value.filter { $0.op == "items-start" }.map { $0.args["path"] } == ["/dev/acme/ledger"])
  }

  /// A retry after a refusal sends the preset that the user picked, and a plain Start forgets the pick.
  @Test(arguments: [true, false]) func cloneSendsThePresetOfTheRefusedStart(_ picked: Bool) async {
    let (recording, sent) = recordingModel(refuse: { op, args in
      op == "items-start" ? "can't find a checkout" : nil
    })
    let model = itemsModel([item("A")], on: recording)
    model.apply(itemSources: [source(ownPrompt: true)])
    let plain = IssuePreset(name: "plain", prompt: "{url}")
    model.startItem(item("A"), preset: plain)
    await settle { !model.itemState(item("A")).starting }
    if !picked {
      model.startItem(item("A"))
      await settle { !model.itemState(item("A")).starting }
    }

    model.cloneAndStartItem(item("A"))
    await settle { !model.itemState(item("A")).starting }

    #expect(sent.ops.contains("issues-clone"))
    #expect(sent.value.last { $0.op == "items-start" }?.args["preset"] == (picked ? "plain" : nil))
  }

  @Test func aFailedCloneSendsNoStartAndShowsTheRefusal() async {
    let (recording, sent) = recordingModel(refuse: { op, _ in op == "issues-clone" ? "clone failed" : nil })
    let model = itemsModel([item("A")], on: recording)

    model.cloneAndStartItem(item("A"))
    await settle { model.itemState(item("A")).startError != nil }

    #expect(model.itemState(item("A")).startError == "clone failed")
    #expect(!model.itemState(item("A")).starting)
    #expect(!sent.ops.contains("items-start"))
  }

  @Test func oneRowIsReadOnceWhileItsReadIsOnTheWay() {
    let (model, _) = recordingModel()
    model.loadItem(item("A"))
    model.loadItem(item("A"))

    #expect(model.itemState(item("A")).reads == 1)
  }

  @Test func anItemWithNoRepositoryStartsInTheChosenFolderOrNotAtAll() async {
    let bare = bareItem()
    let model = itemsModel([bare])

    model.startItem(bare) { nil }
    #expect(!model.itemState(bare).starting)

    #expect(await startArgs(of: model) { $0.startItem(bare) { "/work" } }?["path"] == "/work")
  }

  @Test func aStartedItemOffersItsSessionAndNoSecondStart() async throws {
    let model = itemsModel([item("A")])
    let answer = try JSON(encoding: ItemStart(started: needsItem("s1")))
    model.send = { op, _ in op == "items-start" ? answer : .null }

    model.startItem(item("A")) { nil }
    #expect(model.itemState(item("A")).starting)
    await settle { !model.itemState(item("A")).starting }

    let row = try #require(model.currentItem(of: "fixture"))
    #expect(model.itemSession(row) == "s1")
    #expect(!model.showsItemStart(row))
  }

  @Test func aHeldItemNamesItsHolderAndOffersNoStart() async throws {
    let model = itemsModel([item("A")])
    let answer = try JSON(encoding: ItemStart(heldBy: WorkItemHolder(name: "Ana")))
    model.send = { op, _ in op == "items-start" ? answer : .null }

    model.startItem(item("A")) { nil }
    await settle { model.itemHolder(item("A")) != nil }

    #expect(model.itemHolder(item("A"))?.name == "Ana")
    #expect(!model.showsItemStart(item("A")))
    #expect(!model.itemState(item("A")).starting)
  }

  @Test func aRefusedStartShowsWhyAndOffersStartAgain() async throws {
    let (recording, _) = recordingModel(refuse: { op, _ in op == "items-start" ? "no checkout" : nil })
    let model = itemsModel([item("A")], on: recording)

    model.startItem(item("A")) { nil }
    await settle { model.itemState(item("A")).startError != nil }

    #expect(model.itemState(item("A")).startError == "no checkout")
    #expect(model.showsItemStart(item("A")))
    #expect(!model.itemState(item("A")).starting)
    #expect(model.actionError == nil)
  }

  @Test func aSessionInTheListCountsBeforeTheRowNamesIt() throws {
    var worker = needsItem("s1")
    worker.item = Box(WorkItemRef(source: "fixture", id: "A"))
    let model = appliedModel([worker])

    #expect(model.itemSession(item("A")) == "s1")
    #expect(model.itemSession(item("B")) == nil)
  }

  /// The first read answers after the second one.
  @Test func anOlderAnswerDoesNotReplaceANewerDetail() async throws {
    let model = itemsModel([item("A")])
    let reads = Counter()
    let release = DispatchSemaphore(value: 0)
    let answered = Counter()
    let old = try JSON(encoding: WorkItemDetail(item: item("A"), body: "old"))
    let new = try JSON(encoding: WorkItemDetail(item: item("A"), body: "new"))
    model.send = { op, _ in
      guard op == "item" else { return .null }
      guard reads.increment() == 1 else { return new }
      release.wait()
      answered.increment()
      return old
    }

    model.loadItem(item("A"))
    await settle { reads.value == 1 }
    model.loadItem(item("A", "Renamed"))
    await settle { model.itemState(item("A")).detail?.body == "new" }
    release.signal()
    await settle { answered.value == 1 }
    try await Task.sleep(for: .milliseconds(100))

    #expect(model.itemState(item("A")).detail?.body == "new")
  }

  /// Only the session differs, which sbd sets and the detail pane doesn't draw.
  @Test func aRowThatOnlyGainsASessionDoesNotReadTheDetailAgain() {
    let (model, _) = recordingModel()
    model.work.items[item("A").key] = WorkItemState(detail: WorkItemDetail(item: item("A")))
    var worked = item("A")
    worked.session = "s1"

    model.loadItem(worked)
    #expect(model.itemState(worked).reads == 0)
    model.loadItem(item("A", "Renamed"))
    #expect(model.itemState(worked).reads == 1)
  }

  @Test func aFailedRefreshIsShownInTheTabAndClearedByTheNextOne() async throws {
    let model = offlineModel()
    model.apply(itemSources: [source()])
    let descriptor = try #require(model.itemSource("fixture"))
    model.send = { _, _ in throw Refusal(description: "offline") }

    model.refreshItems("fixture", olderThan: 0)
    #expect(model.isRefreshingItems("fixture"))
    await settle { !model.isRefreshingItems("fixture") }
    #expect(model.itemsContent(of: descriptor) == .failed("offline"))
    #expect(model.actionError == nil)

    let refreshed = try JSON(encoding: list([]))
    model.send = { _, _ in refreshed }
    model.refreshItems("fixture", olderThan: 0)
    await settle { !model.isRefreshingItems("fixture") }

    #expect(model.itemsContent(of: descriptor) == .empty)
    #expect(model.itemsWarning(of: descriptor) == nil)
  }

  @Test func aRefusedRefreshWarnsAboveTheItemsUntilALaterReadArrives() async throws {
    let (recording, _) = recordingModel(refuse: { op, _ in op == "items-refresh" ? "offline" : nil })
    let model = itemsModel([item("A")], on: recording)
    let descriptor = try #require(model.itemSource("fixture"))

    model.refreshItems("fixture", olderThan: 0)
    await settle { !model.isRefreshingItems("fixture") }
    #expect(model.itemsWarning(of: descriptor) == "offline")
    #expect(model.shownItems(of: "fixture").map(\.id) == ["A"])

    // sbd's cached list of a view that the app never showed.
    model.apply(itemList: list([item("A")]), for: .init(source: "fixture", view: "mine"))
    #expect(model.itemsWarning(of: descriptor) == "offline")

    model.apply(itemList: list([item("A")], polledAt: nowMs() + 1000), for: openPage)
    #expect(model.itemsWarning(of: descriptor) == nil)
  }

  /// A model on the fixture's tab whose two items have details that fit their rows. sbd answers a refresh with the
  /// same list.
  private func detailedModel(
    refuse: @escaping @Sendable (String, [String: JSON]) -> String? = { _, _ in nil }
  ) -> (BoardModel, SentRequests) {
    let (recording, sent) = recordingModel(refuse: refuse)
    let model = itemsModel([item("A"), item("B")], on: recording)
    for id in ["A", "B"] { model.work.items[item(id).key] = WorkItemState(detail: WorkItemDetail(item: item(id))) }
    let send = model.send
    let refreshed = try? JSON(encoding: list([item("A"), item("B")]))
    model.send = { op, args in
      let reply = try send(op, args)
      return op == "items-refresh" ? refreshed ?? reply : reply
    }
    return (model, sent)
  }

  /// The rows stay the same, so only the refresh tells the model that the details can be old.
  @Test func aRefreshReadsTheCurrentDetailAgainAndTheOthersWhenTheyShow() async {
    let (model, sent) = detailedModel()
    model.loadItem(item("B"))
    #expect(model.itemState(item("B")).reads == 0)

    model.refreshItems("fixture", olderThan: 0)
    await settle { !model.isRefreshingItems("fixture") }

    #expect(sent.value.first { $0.op == "items-refresh" }?.args == ["source": "fixture", "maxAgeSeconds": 0])
    #expect(model.itemState(item("A")).reads == 1)
    #expect(model.itemState(item("B")).reads == 0)
    model.loadItem(item("B"))
    #expect(model.itemState(item("B")).reads == 1)
  }

  @Test func anAcceptedActionReadsTheItemsDetailAgain() async {
    let (model, sent) = detailedModel()

    model.runItemAction(.init(id: "snooze", title: "Snooze"), on: item("A"))
    await sent.wait(for: "items-refresh")
    await settle { !model.isRefreshingItems("fixture") }

    #expect(model.itemState(item("A")).reads == 1)
  }

  @Test func aFailedRereadKeepsTheDetailAndIsTriedAgain() async {
    let (model, _) = detailedModel(refuse: { op, _ in op == "item" ? "offline" : nil })
    model.refreshItems("fixture", olderThan: 0)
    await settle { model.itemState(item("A")).detailError != nil }
    #expect(model.itemState(item("A")).detailError == "offline")
    #expect(model.itemState(item("A")).detail != nil)

    model.loadItem(item("A"))

    #expect(model.itemState(item("A")).reads == 2)
  }

  @Test func anActionSendsItsIdAndShowsItsRefusal() async throws {
    let (recording, sent) = recordingModel(refuse: { op, _ in op == "items-do" ? "not allowed" : nil })
    let model = itemsModel([item("A")], on: recording)

    model.runItemAction(.init(id: "snooze", title: "Snooze"), on: item("A"))
    await settle { model.itemState(item("A")).actionError != nil }

    #expect(sent.value.first { $0.op == "items-do" }?.args == ["source": "fixture", "id": "A", "action": "snooze"])
    #expect(model.itemState(item("A")).actionError == "not allowed")
    #expect(model.itemState(item("A")).runningAction == nil)
  }
}

/// Which answer tells the app when sbd last read the source.
enum ItemReadReport: Sendable {
  case poll
  /// An `items-refresh` with this `maxAgeSeconds`.
  case refresh(Int)
}

/// What sbd answers to an `items-refresh`.
enum ItemRefreshReply: Sendable {
  case list(WorkItemList)
  case notAList
  case refused
}

private func rows(_ ids: String...) -> WorkItemsContent {
  .sections([WorkItemSection(title: nil, items: ids.map { item($0) })])
}

private let notAList = "sbd's answer to the refresh is not a list of items"

@MainActor
@Suite struct WorkItemFreshnessTests {
  /// A model on the fixture's tab whose list sbd read at 1, with details that fit the rows of A and B. `send` answers
  /// a refresh with a list that sbd read at `polledAt`, and counts the reads of a detail.
  private func model(refreshPolledAt polledAt: Int64?, reads: Counter = Counter()) throws -> BoardModel {
    let model = itemsModel([item("A"), item("B")])
    for id in ["A", "B"] { model.work.items[item(id).key] = WorkItemState(detail: WorkItemDetail(item: item(id))) }
    let refreshed = try JSON(encoding: list([item("A"), item("B")], polledAt: polledAt))
    let detail = try JSON(encoding: WorkItemDetail(item: item("A"), body: "new"))
    model.send = { op, _ in
      if op == "item" { reads.increment() }
      return op == "items-refresh" ? refreshed : op == "item" ? detail : .null
    }
    return model
  }

  /// The rows never change, so only sbd's read time tells the model that the details can be old. `reads` is how many
  /// times the model then reads the current item's detail, and each other detail once it shows. sbd's read at 0 comes
  /// after its read at 1, when its clock went back.
  @Test(arguments: [
    (ItemReadReport.poll, 2 as Int64?, 1), (.poll, 1, 0), (.poll, 0, 1), (.poll, nil, 0),
    (.refresh(60), 2, 1), (.refresh(60), 1, 0), (.refresh(60), 0, 1), (.refresh(60), nil, 0),
    (.refresh(0), 2, 1), (.refresh(0), 1, 1), (.refresh(0), 0, 1), (.refresh(0), nil, 1),
  ])
  func aNewerReadOfTheSourceReadsItsDetailsAgain(_ report: ItemReadReport, _ polledAt: Int64?, _ reads: Int)
    async throws
  {
    let model = try model(refreshPolledAt: polledAt)

    switch report {
    case .poll: model.apply(itemRead: .success(list([item("A"), item("B")], polledAt: polledAt)), for: openPage)
    case .refresh(let seconds):
      model.refreshItems("fixture", olderThan: seconds)
      await settle { !model.isRefreshingItems("fixture") }
    }
    await settle { model.itemState(item("A")).reading == nil }

    #expect(model.itemState(item("A")).reads == reads)
    #expect(model.itemState(item("B")).reads == 0)
    model.loadItem(item("B"))
    #expect(model.itemState(item("B")).reads == reads)
  }

  /// sbd reads the source while a read of the detail is on its way, so that read's answer can be the old detail. The
  /// poll that reports sbd's read starts the new read, and the old answer lands last.
  @Test func aDetailReadThatSbdsReadOvertakesIsReadAgain() async throws {
    let model = itemsModel([item("A")])
    let release = DispatchSemaphore(value: 0)
    let reads = Counter()
    let old = try JSON(encoding: WorkItemDetail(item: item("A"), body: "old"))
    let new = try JSON(encoding: WorkItemDetail(item: item("A"), body: "new"))
    model.send = { op, _ in
      guard op == "item" else { return .null }
      guard reads.increment() == 1 else { return new }
      release.wait()
      return old
    }
    model.loadItem(item("A"))
    await settle { reads.value == 1 }

    model.apply(itemRead: .success(list([item("A")], polledAt: 2)), for: openPage)
    await settle { model.itemState(item("A")).detail?.body == "new" }
    release.signal()
    await settle { model.itemState(item("A")).reading == nil }
    try await Task.sleep(for: .milliseconds(100))

    #expect(reads.value == 2)
    #expect(model.itemState(item("A")).detail?.body == "new")
  }

  /// The list that the app holds of the view open, sbd's answer to the refresh, whether the poll that follows works
  /// (nil for no poll), and what the tab then shows. The poll that works answers sbd's cache, which sbd read at 1.
  @Test(arguments: [
    (
      WorkItemList?.none, ItemRefreshReply.list(list([item("A")], polledAt: 2)), Bool?.some(false), rows("A"),
      String?.some("offline")
    ),
    (nil, .list(list([item("A")], polledAt: 2)), true, rows("A"), nil),
    (nil, .list(list([item("A")], polledAt: 2)), nil, rows("A"), nil),
    (list([item("B")]), .list(list([item("A")], polledAt: 2)), nil, rows("A"), nil),
    (list([item("A")]), .list(list([item("A")], error: "unreadable")), nil, rows("A"), "unreadable"),
    (list([item("A")]), .list(list([], error: "unreadable", polledAt: nil)), nil, rows("A"), "unreadable"),
    (list([item("A")]), .notAList, true, rows("A"), notAList),
    (list([item("A")]), .notAList, false, rows("A"), notAList),
    (nil, .notAList, nil, .failed(notAList), notAList),
    (list([item("A")]), .refused, true, rows("A"), "offline"),
    (nil, .refused, nil, .failed("offline"), "offline"),
  ])
  func aRefreshsReplyIsStoredAsAPollsAnswer(
    _ held: WorkItemList?, _ reply: ItemRefreshReply, _ poll: Bool?, _ content: WorkItemsContent, _ warning: String?
  ) async throws {
    let model = offlineModel()
    model.apply(itemSources: [source()])
    if let held { model.apply(itemList: held, for: openPage) }
    let descriptor = try #require(model.itemSource("fixture"))
    let answer: JSON
    if case .list(let answered) = reply { answer = try JSON(encoding: answered) } else { answer = .null }
    model.send = { op, _ in
      if op == "items-refresh", case .refused = reply { throw Refusal(description: "offline") }
      return op == "items-refresh" ? answer : .null
    }

    model.refreshItems("fixture", olderThan: 60)
    await settle { !model.isRefreshingItems("fixture") }
    if let poll {
      model.apply(
        itemRead: poll ? .success(list([item("A")])) : .failure(Refusal(description: "offline")), for: openPage)
    }

    #expect(model.itemsContent(of: descriptor) == content)
    #expect(model.itemsWarning(of: descriptor) == warning)
  }

  /// sbd answers a refresh with the source's first view, also while the tab shows another one.
  @Test func aRefreshsReplyGoesToThePageOfItsView() async throws {
    let model = offlineModel()
    model.apply(itemSources: [source()])
    let mine = WorkItemsState.Page(source: "fixture", view: "mine")
    model.work.viewPicks["fixture"] = "mine"
    model.apply(itemList: list([item("B")]), for: mine)
    let refreshed = try JSON(encoding: list([item("A")], polledAt: 2))
    model.send = { op, _ in op == "items-refresh" ? refreshed : .null }

    model.refreshItems("fixture", olderThan: 60)
    await settle { !model.isRefreshingItems("fixture") }

    #expect(model.shownItems(of: "fixture").map(\.id) == ["B"])
    #expect(model.work.lists[openPage]?.items.map(\.id) == ["A"])
  }

  /// The error in the list that sbd last answered, whether the last refresh failed, whether the last poll of the page
  /// failed, and the warning above the rows. The app shows its own failed request first.
  @Test(arguments: [
    (String?.none, false, false, String?.none), ("bad file", false, false, "bad file"),
    (nil, false, true, "offline"), ("bad file", false, true, "offline"),
    (nil, true, false, "refused"), ("bad file", true, false, "refused"),
    (nil, true, true, "refused"), ("bad file", true, true, "refused"),
  ])
  func aFailedRequestIsShownBeforeTheListsOwnError(
    _ listError: String?, _ refused: Bool, _ pollFailed: Bool, _ warning: String?
  ) throws {
    let model = offlineModel()
    model.apply(itemSources: [source()])
    model.apply(itemList: list([item("A")], error: listError), for: openPage)
    let descriptor = try #require(model.itemSource("fixture"))

    if refused { model.work.refusals["fixture"] = .init(text: "refused", askedAt: nowMs()) }
    if pollFailed { model.apply(itemRead: .failure(Refusal(description: "offline")), for: openPage) }

    #expect(model.itemsWarning(of: descriptor) == warning)
    #expect(model.itemsContent(of: descriptor) == rows("A"))
  }

  /// The view of the next list after a refused refresh, the errors of the list that the app held for that view (an
  /// empty array when it held none), the next list's error, whether sbd read the source after the refresh, and the
  /// warning. sbd answers from its cache, so a new error alone doesn't show that sbd tried a read since.
  @Test(
    arguments: [
      ("open", [String?.none], String?.none, false, "refused"), ("open", [nil], "bad file", false, "refused"),
      ("open", ["bad file"], "bad file", false, "refused"), ("open", ["bad file"], "no file", false, "refused"),
      ("open", ["bad file"], nil, false, "refused"), ("mine", [], "bad file", false, "refused"),
      ("mine", [nil], "bad file", false, "refused"), ("open", [nil], nil, true, nil),
      ("open", ["bad file"], "no file", true, "no file"), ("mine", [], nil, true, nil),
    ] as [(String, [String?], String?, Bool, String?)])
  func onlyAReadAfterARefusedRefreshClearsTheRefusal(
    _ view: String, _ held: [String?], _ next: String?, _ readSince: Bool, _ warning: String?
  ) throws {
    let model = offlineModel()
    model.apply(itemSources: [source()])
    let page = WorkItemsState.Page(source: "fixture", view: view)
    for error in held { model.apply(itemList: list([item("A")], error: error), for: page) }
    model.work.refusals["fixture"] = .init(text: "refused", askedAt: 10)
    model.work.viewPicks["fixture"] = view

    model.apply(itemList: list([item("A")], error: next, polledAt: readSince ? 11 : 1), for: page)

    #expect(model.itemsWarning(of: try #require(model.itemSource("fixture"))) == warning)
  }

  /// A failed first poll of one view leaves the other views within reach.
  @Test func aFailedFirstPollOfAViewKeepsTheOtherViews() throws {
    let model = offlineModel()
    model.apply(itemSources: [source()])
    model.apply(itemList: list([item("A")]), for: openPage)
    let descriptor = try #require(model.itemSource("fixture"))
    let mine = WorkItemsState.Page(source: "fixture", view: "mine")

    model.showItems("mine", of: "fixture")
    model.apply(itemRead: .failure(Refusal(description: "offline")), for: mine)

    let content = model.itemsContent(of: descriptor)
    #expect(content == .failed("offline"))
    #expect(try #require(WorkItemsNotice(content, source: "Fixture", id: "fixture")).offersViews)
    model.showItems("open", of: "fixture")
    #expect(model.itemsContent(of: descriptor) == rows("A"))
    #expect(model.itemsWarning(of: descriptor) == nil)
  }

  /// Only a failed read is about one view. The other notices are about the whole source.
  @Test(arguments: [
    (WorkItemsContent.failed("why"), true), (.needsSignIn, false), (.needsSettings, false), (.needsApproval, false),
  ])
  func onlyAFailedReadsNoticeOffersTheOtherViews(_ content: WorkItemsContent, _ offers: Bool) throws {
    #expect(try #require(WorkItemsNotice(content, source: "Fixture", id: "fixture")).offersViews == offers)
  }

  /// Whether the session list holds the row's session when Open Session runs, whether the next list holds it, and the
  /// selection after that list. s9 is the session of a Start that no list has held yet.
  @Test(arguments: [(true, true, String?.some("s1")), (true, false, nil), (false, true, "s9"), (false, false, "s9")])
  func openSessionKeepsASessionSelectedOnlyWhileAListCanHoldIt(_ listed: Bool, _ next: Bool, _ selected: String?) throws
  {
    let session = listed ? "s1" : "s9"
    var row = item("A")
    row.session = session
    let model = itemsModel([row], on: appliedModel([needsItem("s1"), needsItem("s2")]))

    model.openItemSession(row)
    #expect(model.selection == session)
    model.apply(.success([needsItem("s2")] + (next ? [needsItem(session)] : [])), followups: nil)

    #expect(model.selection == selected)
    #expect(model.visibleView == (selected == nil ? .source("fixture") : nil))
  }

  /// The row's session, the session list after the refresh, and what the row then names and Open Session selects.
  /// s1 stays listed, the refresh drops s2, and s9 is the session of a Start that no refresh has listed yet.
  @Test(arguments: [
    (String?.none, "open", String?.none), ("s1", "open", "s1"), ("s2", "open", nil), ("s9", "open", "s9"),
    ("s1", "mine", "s1"), ("s2", "mine", nil), ("s9", "mine", "s9"),
  ])
  func aRowNamesNoSessionThatTheSessionListDropped(_ session: String?, _ view: String, _ kept: String?) throws {
    var row = item("A")
    row.session = session
    let model = itemsModel([], on: appliedModel([needsItem("s1"), needsItem("s2")]))
    let page = WorkItemsState.Page(source: "fixture", view: view)
    model.showItems(view, of: "fixture")
    model.apply(itemList: list([row]), for: page)

    model.apply(.success([needsItem("s1")]), followups: nil)

    let shown = try #require(model.work.lists[page]?.items.first)
    #expect(shown.session == kept)
    #expect(model.itemSession(shown) == kept)
    model.openItemSession(shown)
    #expect(model.selection == kept)
    #expect(model.visibleView == (kept == nil ? .source("fixture") : nil))
  }

  /// Whether a read of the page worked before, the polls that follow, and what the tab then shows.
  @Test(arguments: [
    (false, [false], WorkItemsContent.failed("offline"), String?.some("offline")),
    (false, [true], .sections([WorkItemSection(title: nil, items: [item("A")])]), nil),
    (true, [false], .sections([WorkItemSection(title: nil, items: [item("A")])]), "offline"),
    (true, [false, true], .sections([WorkItemSection(title: nil, items: [item("A")])]), nil),
    (false, [false, true], .sections([WorkItemSection(title: nil, items: [item("A")])]), nil),
    (true, [true, false, false], .sections([WorkItemSection(title: nil, items: [item("A")])]), "offline"),
  ])
  func aFailedPollIsShownUntilAPollWorks(
    _ read: Bool, _ polls: [Bool], _ content: WorkItemsContent, _ warning: String?
  ) throws {
    let model = offlineModel()
    model.apply(itemSources: [source()])
    model.show(.source("fixture"))
    if read { model.apply(itemList: list([item("A")]), for: openPage) }
    let descriptor = try #require(model.itemSource("fixture"))

    for works in polls {
      model.apply(
        itemRead: works ? .success(list([item("A")])) : .failure(Refusal(description: "offline")), for: openPage)
    }

    #expect(model.itemsContent(of: descriptor) == content)
    #expect(model.itemsWarning(of: descriptor) == warning)
  }

  /// The model's own poll asks a client that reaches no sbd.
  @Test func theModelsPollShowsItsFailure() async throws {
    let model = itemsModel([item("A")])
    let descriptor = try #require(model.itemSource("fixture"))

    model.refresh(followups: true)
    await settle { model.itemsWarning(of: descriptor) != nil }

    #expect(model.itemsWarning(of: descriptor) != nil)
    #expect(model.shownItems(of: "fixture").map(\.id) == ["A"])
  }

  /// Whether the app listed the source with the views open and mine and holds rows of open, how sbd then lists the
  /// source, and the views, the rows, and the warning that the tab then has. sbd refuses the poll of a view that it
  /// doesn't list.
  @Test(arguments: [
    (true, SourceDescriptor.State.failed("unreadable"), ["all"], ["open", "mine"], ["A"], String?.some("unreadable")),
    (true, .failed("unreadable"), ["open", "mine"], ["open", "mine"], ["A"], "unreadable"),
    (true, .ready, ["all"], ["all"], [], nil),
    (true, .ready, ["open", "mine"], ["open", "mine"], ["A"], "fixture has no view open"),
    (true, .needsSignIn, ["all"], ["all"], [], nil),
    (false, .failed("unreadable"), ["all"], ["all"], [], "unreadable"),
  ])
  func aSourceThatSbdNeverReadKeepsItsViews(
    _ held: Bool, _ state: SourceDescriptor.State, _ listed: [String], _ views: [String], _ rows: [String],
    _ warning: String?
  ) throws {
    let model = held ? itemsModel([item("A")]) : offlineModel()
    model.show(.source("fixture"))

    model.apply(itemSources: [source(views: listed, state: state)])
    model.apply(itemRead: .failure(Refusal(description: "fixture has no view open")), for: openPage)

    let descriptor = try #require(model.itemSource("fixture"))
    #expect(descriptor.views.map(\.id) == views)
    #expect(model.shownItems(of: "fixture").map(\.id) == rows)
    #expect(model.itemsWarning(of: descriptor) == warning)

    model.apply(itemSources: [source(views: ["all"])])
    #expect(model.itemSource("fixture")?.views.map(\.id) == ["all"])
  }

  @Test func aFailedPollOfAnotherViewIsNotShown() throws {
    let model = itemsModel([item("A")])
    let descriptor = try #require(model.itemSource("fixture"))

    model.apply(itemRead: .failure(Refusal(description: "offline")), for: .init(source: "fixture", view: "mine"))

    #expect(model.itemsWarning(of: descriptor) == nil)
  }

  /// The page that the app holds, sbd's answer, and the list that the app then holds. A nil `polledAt` means that this
  /// sbd never read the source, as after a restart.
  @Test(arguments: [
    (
      list([item("A")]) as WorkItemList?, list([], error: "unreadable", polledAt: nil),
      list([item("A")], error: "unreadable")
    ),
    (list([item("A")], error: "old"), list([], polledAt: nil), list([item("A")])),
    (list([item("A")]), list([item("B")], error: "unreadable", polledAt: nil), list([item("A")], error: "unreadable")),
    (list([item("A")]), list([], polledAt: 2), list([], polledAt: 2)),
    (list([item("A")]), list([item("A")], error: "unreadable"), list([item("A")], error: "unreadable")),
    (list([item("A")]), list([item("B")], polledAt: 0), list([item("B")], polledAt: 0)),
    (nil, list([], error: "unreadable", polledAt: nil), list([], error: "unreadable", polledAt: nil)),
    (
      list([], error: "first", polledAt: nil), list([], error: "second", polledAt: nil),
      list([], error: "second", polledAt: nil)
    ),
  ])
  func anSbdThatNeverReadTheSourceKeepsTheAppsItems(_ held: WorkItemList?, _ answer: WorkItemList, _ kept: WorkItemList)
    throws
  {
    let model = offlineModel()
    model.apply(itemSources: [source()])
    model.show(.source("fixture"))
    if let held { model.apply(itemList: held, for: openPage) }

    model.apply(itemList: answer, for: openPage)

    #expect(model.work.lists[openPage] == kept)
    let descriptor = try #require(model.itemSource("fixture"))
    #expect(model.itemsWarning(of: descriptor) == kept.error)
    let failed = kept.polledAt == nil && kept.items.isEmpty
    #expect((model.itemsContent(of: descriptor) == .failed(kept.error ?? "")) == failed)
  }

  /// What the read of the detail that follows Start's answer finds.
  enum Reread: Sendable { case holder, noHolder, failure }

  /// Whether a read of the detail that knows no holder is on its way when Start answers that Ana holds the item, what
  /// the read after that answer finds, and who then holds the item. The read on its way answers last.
  @Test(arguments: [
    (true, Reread.holder, String?.some("Ana")), (true, .failure, "Ana"), (true, .noHolder, nil),
    (false, .holder, "Ana"), (false, .failure, "Ana"), (false, .noHolder, nil),
  ])
  func onlyAReadAfterStartsAnswerReplacesItsHolder(_ inFlight: Bool, _ reread: Reread, _ holder: String?) async throws {
    let model = itemsModel([item("A")])
    let ana = WorkItemHolder(name: "Ana")
    let held = try JSON(encoding: ItemStart(heldBy: ana))
    let free = try JSON(encoding: WorkItemDetail(item: item("A"), body: "free"))
    let taken = try JSON(encoding: WorkItemDetail(item: item("A"), body: "taken", holder: ana))
    let release = DispatchSemaphore(value: 0)
    let reads = Counter()
    let answers = Counter()
    model.send = { op, _ in
      if op == "items-start" { return held }
      guard op == "item" else { return .null }
      defer { answers.increment() }
      if inFlight, reads.increment() == 1 {
        release.wait()
        return free
      }
      switch reread {
      case .holder: return taken
      case .noHolder: return free
      case .failure: throw Refusal(description: "offline")
      }
    }
    if inFlight {
      model.loadItem(item("A"))
      await settle { reads.value == 1 }
    }

    model.startItem(item("A")) { nil }
    await settle { answers.value == 1 }
    await settle { !model.itemState(item("A")).starting && model.itemState(item("A")).reading == nil }
    release.signal()
    await settle { answers.value == (inFlight ? 2 : 1) }
    try await Task.sleep(for: .milliseconds(100))

    #expect(model.itemHolder(item("A"))?.name == holder)
    #expect(model.showsItemStart(item("A")) == (holder == nil))
  }
}

private let ana = WorkItemHolder(name: "Ana", since: "2026-12-01T09:00:00Z")
private let bo = WorkItemHolder(name: "Bo", since: "2026-12-02T09:00:00Z")
private let anasClaim = WorkItemHolder(name: "Ana", since: "2026-12-01T09:00:00Z", claimId: "C-1")
private let missingCheckout = "\(Followup.missingCheckout) acme/ledger. Clone it or choose its folder"

@MainActor
@Suite struct WorkItemTakeoverTests {
  /// What sbd answers to an `items-start`.
  enum StartReply: Sendable {
    case started
    case held(WorkItemHolder)
    case refused(String)
    /// sbd starts the item only with a folder.
    case needsFolder
  }

  /// A model on a tab whose detail of item A names `holder`. A later read of the detail names `reread`.
  private func model(
    holder: WorkItemHolder? = ana, reread: WorkItemHolder? = ana, start: StartReply = .started,
    links: SourceDescriptor.Links? = .init(takesOver: true), item row: WorkItem = item("A"),
    sessions: [SessionSummary] = []
  ) throws -> (BoardModel, SentRequests) {
    let model = itemsModel([row], on: appliedModel(sessions))
    model.apply(itemSources: [source(links: links)])
    model.work.items[row.key] = WorkItemState(detail: WorkItemDetail(item: row, holder: holder))
    let sent = SentRequests()
    let detail = try JSON(encoding: WorkItemDetail(item: row, holder: reread))
    let started = try JSON(encoding: ItemStart(started: needsItem("s1")))
    model.send = { op, args in
      sent.append(op, args)
      switch op {
      case "item": return detail
      case "issues-clone": return ["path": "/dev/acme/ledger"]
      case "items-start":
        switch start {
        case .started: return started
        case .held(let holder): return try JSON(encoding: ItemStart(heldBy: holder))
        case .refused(let why): throw Refusal(description: why)
        case .needsFolder:
          guard args["path"] != nil else { throw Refusal(description: missingCheckout) }
          return started
        }
      default: return .null
      }
    }
    return (model, sent)
  }

  private func starts(_ sent: SentRequests) -> [[String: JSON]] {
    sent.value.filter { $0.op == "items-start" }.map(\.args)
  }

  /// Waits until sbd has answered the start and the read of the detail that follows it.
  private func answered(_ model: BoardModel, _ row: WorkItem = item("A")) async {
    await settle { !model.itemState(row).starting && model.itemState(row).reading == nil }
  }

  // MARK: When Take Over shows

  @Test(
    arguments: [
      (ana, .init(takesOver: true), true), (WorkItemHolder(name: "Ana"), .init(takesOver: true), true),
      (WorkItemHolder(name: "Sam", isYou: true), .init(takesOver: true), false), (nil, .init(takesOver: true), false),
      (anasClaim, .init(takesOver: true), true),
      (WorkItemHolder(name: "Ana", youNeeds: "Your account"), .init(takesOver: true), true),
      (WorkItemHolder(name: "Sam", isYou: true, claimId: "C-1"), .init(takesOver: true), false),
      (ana, .init(takesOver: false), false), (ana, nil, false),
    ] as [(WorkItemHolder?, SourceDescriptor.Links?, Bool)])
  func takeOverShowsForAnotherPersonsItemOfASourceThatTakesOver(
    _ holder: WorkItemHolder?, _ links: SourceDescriptor.Links?, _ shows: Bool
  ) throws {
    let (model, _) = try model(holder: holder, links: links)

    #expect(model.showsTakeOver(for: item("A")) == shows)
  }

  @Test func takeOverShowsForTheHolderThatAStartAnswers() async throws {
    let (model, _) = try model(holder: nil, start: .held(ana))
    #expect(!model.showsTakeOver(for: item("A")))

    model.startItem(item("A"))
    await answered(model)

    #expect(model.showsTakeOver(for: item("A")))
  }

  @Test func takeOverIsHiddenOnceASessionWorksOnTheItem() throws {
    var worker = needsItem("s1")
    worker.item = Box(WorkItemRef(source: "fixture", id: "A"))
    let (model, sent) = try model(sessions: [worker])

    #expect(!model.showsTakeOver(for: item("A")))
    model.startItem(item("A"), takeover: ana)

    #expect(!model.itemState(item("A")).starting)
    #expect(starts(sent).isEmpty)
  }

  @Test func aSecondTakeoverWhileTheFirstIsOnItsWaySendsNothing() async throws {
    let (model, sent) = try model()

    model.startItem(item("A"), takeover: ana)
    #expect(model.itemState(item("A")).starting)
    #expect(!model.showsTakeOver(for: item("A")))
    model.startItem(item("A"), takeover: ana)
    await answered(model)

    #expect(starts(sent).count == 1)
  }

  // MARK: What it sends

  /// sbd compares the name and the time with the item's holder.
  @Test(arguments: [ana, WorkItemHolder(name: "Ana")])
  func aTakeoverSendsTheHolderThatThePaneShows(_ holder: WorkItemHolder) async throws {
    let (model, sent) = try model(holder: holder)

    model.startItem(item("A"), takeover: holder) {
      Issue.record("an item with a repository asked for a folder")
      return nil
    }
    await answered(model)

    let args = try #require(starts(sent).first)
    #expect(args["source"] == "fixture")
    #expect(args["id"] == "A")
    #expect(args["preset"] == "plain")
    #expect(args["takeover"]?["name"] == "Ana")
    #expect(args["takeover"]?["since"]?.string == holder.since)
    #expect(model.itemSession(try #require(model.currentItem(of: "fixture"))) == "s1")
  }

  @Test(arguments: [anasClaim, ana])
  func aTakeoverSendsTheClaimThatThePaneShows(_ holder: WorkItemHolder) async throws {
    let (model, sent) = try model(holder: holder)

    model.startItem(item("A"), takeover: holder)
    await answered(model)

    let takeover = try #require(starts(sent).first?["takeover"])
    #expect(takeover["claimId"]?.string == holder.claimId)
    #expect(takeover["name"] == "Ana")
    #expect(takeover["since"]?.string == holder.since)
  }

  /// The two claims have one name and one time.
  @Test func aTakeoverOfAClaimThatThePaneNoLongerShowsSendsNothing() async throws {
    var newer = anasClaim
    newer.claimId = "C-2"
    let (model, sent) = try model(holder: newer)

    model.startItem(item("A"), takeover: anasClaim)

    #expect(!model.itemState(item("A")).starting)
    #expect(starts(sent).isEmpty)
  }

  @Test func aTakeoverOfYourOwnClaimSendsNothing() async throws {
    var own = anasClaim
    own.isYou = true
    let (model, sent) = try model(holder: own)

    model.startItem(item("A"), takeover: own)

    #expect(!model.itemState(item("A")).starting)
    #expect(starts(sent).isEmpty)
  }

  @Test(arguments: [true, false])
  func aRetryAfterAMissingCheckoutSendsTheClaimAgain(_ clones: Bool) async throws {
    let (model, sent) = try model(holder: anasClaim, reread: anasClaim, start: .needsFolder)
    model.startItem(item("A"), takeover: anasClaim)
    await sent.wait(for: "item")
    await answered(model)

    let takeover = model.failedTakeover(of: item("A"))
    if clones {
      model.cloneAndStartItem(item("A"), takeover: takeover)
    } else {
      model.startItem(item("A"), on: .mac(folder: "/work"), takeover: takeover)
    }
    await answered(model)

    #expect(starts(sent).map { $0["takeover"]?["claimId"] } == ["C-1", "C-1"])
  }

  /// The pane can show another holder while its question is open.
  @Test func aTakeoverFromAHolderThatThePaneDoesNotShowSendsNothing() async throws {
    let (model, sent) = try model(holder: bo)

    model.startItem(item("A"), takeover: ana)

    #expect(!model.itemState(item("A")).starting)
    #expect(starts(sent).isEmpty)
  }

  @Test func aStartOfAnItemThatNoOneHoldsNamesNoTakeover() async throws {
    let (model, sent) = try model(holder: nil)

    model.startItem(item("A"))
    await answered(model)

    #expect(starts(sent).map { $0["takeover"] } == [nil])
  }

  @Test(arguments: ["/work", nil] as [String?])
  func aTakeoverOfAnItemWithNoRepositoryNeedsAFolder(_ chosen: String?) async throws {
    let bare = bareItem()
    let (model, sent) = try model(item: bare)

    model.startItem(bare, takeover: ana) { chosen }
    #expect(model.itemState(bare).starting == (chosen != nil))
    await answered(model, bare)

    #expect(starts(sent).map { $0["path"] } == (chosen.map { [.string($0)] } ?? []))
    #expect(starts(sent).allSatisfy { $0["takeover"]?["name"] == "Ana" })
  }

  // MARK: What sbd answers

  @Test func anAnswerWithAnotherHolderReplacesTheLine() async throws {
    let (model, sent) = try model(reread: bo, start: .held(bo))

    model.startItem(item("A"), takeover: ana)
    await answered(model)

    #expect(model.itemHolder(item("A")) == bo)
    #expect(model.showsTakeOver(for: item("A")))
    #expect(model.itemState(item("A")).startError == nil)
    model.startItem(item("A"), takeover: bo)
    await answered(model)
    #expect(starts(sent).map { $0["takeover"]?["name"] } == ["Ana", "Bo"])
  }

  /// The start can have changed the item before sbd refused it.
  @Test(arguments: [nil, ana] as [WorkItemHolder?])
  func aRefusedStartReadsTheItemAgain(_ takeover: WorkItemHolder?) async throws {
    let (model, sent) = try model(holder: takeover, reread: bo, start: .refused("the tool refuses"))

    model.startItem(item("A"), takeover: takeover)
    await sent.wait(for: "item")
    await answered(model)

    #expect(sent.ops.filter { $0 == "item" }.count == 1)
    #expect(model.itemState(item("A")).startError == "the tool refuses")
    #expect(model.itemHolder(item("A")) == bo)
    #expect(!model.showsItemStart(item("A")))
  }

  // MARK: A takeover without a checkout

  /// A takeover from Ana that sbd refused for a missing checkout. The read after it names `reread`.
  private func withoutACheckout(reread: WorkItemHolder?) async throws -> (BoardModel, SentRequests) {
    let (model, sent) = try model(reread: reread, start: .needsFolder)
    model.startItem(item("A"), takeover: ana)
    await sent.wait(for: "item")
    await answered(model)
    try #require(model.itemState(item("A")).startError == missingCheckout)
    return (model, sent)
  }

  @Test func chooseFolderSendsTheRefusedTakeoverAgain() async throws {
    let (model, sent) = try await withoutACheckout(reread: ana)

    model.startItem(item("A"), on: .mac(folder: "/work"), takeover: model.failedTakeover(of: item("A")))
    await answered(model)

    let retry = try #require(starts(sent).dropFirst().first)
    #expect(retry["path"] == "/work")
    #expect(retry["takeover"]?["name"] == "Ana")
    #expect(retry["takeover"]?["since"]?.string == ana.since)
  }

  @Test func cloneSendsTheRefusedTakeoverAgain() async throws {
    let (model, sent) = try await withoutACheckout(reread: ana)

    model.cloneAndStartItem(item("A"), takeover: model.failedTakeover(of: item("A")))
    await answered(model)

    #expect(sent.value.filter { $0.op == "issues-clone" }.map(\.args) == [["repo": "acme/ledger"]])
    let retry = try #require(starts(sent).dropFirst().first)
    #expect(retry["path"] == "/dev/acme/ledger")
    #expect(retry["takeover"]?["name"] == "Ana")
    #expect(retry["takeover"]?["since"]?.string == ana.since)
  }

  /// Ana still holds the item, so a start that names no takeover sends nothing.
  @Test func aPlainRetryOfARefusedTakeoverSendsNothing() async throws {
    let (model, sent) = try await withoutACheckout(reread: ana)

    model.cloneAndStartItem(item("A"))
    #expect(!model.itemState(item("A")).starting)
    model.startItem(item("A"), on: .mac(folder: "/work"))
    #expect(!model.itemState(item("A")).starting)

    #expect(starts(sent).count == 1)
    #expect(!sent.ops.contains("issues-clone"))
  }

  /// Ana let the item go, so Clone and Choose Folder start it without a takeover.
  @Test func aRefusedTakeoverOfAnItemThatNoOneHoldsBecomesAStart() async throws {
    let (model, sent) = try await withoutACheckout(reread: nil)

    #expect(model.failedTakeover(of: item("A")) == nil)
    #expect(model.showsItemStart(item("A")))
    model.cloneAndStartItem(item("A"), takeover: model.failedTakeover(of: item("A")))
    await answered(model)

    let retry = try #require(starts(sent).dropFirst().first)
    #expect(retry["path"] == "/dev/acme/ledger")
    #expect(retry["takeover"] == nil)
  }

  /// The user agreed to take the item from Ana, and not from Bo.
  @Test func aRetryNeverTakesTheItemFromANewHolder() async throws {
    let (model, sent) = try await withoutACheckout(reread: bo)

    model.cloneAndStartItem(item("A"), takeover: model.failedTakeover(of: item("A")))
    await answered(model)

    #expect(starts(sent).allSatisfy { $0["takeover"]?["name"] == "Ana" })
  }

  /// Clone and Choose Folder can't help with any other refusal.
  @Test func onlyAMissingCheckoutKeepsTheTakeover() async throws {
    let (model, sent) = try model(start: .refused("the tool refuses"))
    #expect(model.failedTakeover(of: item("A")) == nil)

    model.startItem(item("A"), takeover: ana)
    await sent.wait(for: "item")
    await answered(model)

    #expect(model.failedTakeover(of: item("A")) == nil)
    #expect(model.showsTakeOver(for: item("A")))
  }

  // MARK: A start on the devbox

  private nonisolated static let devbox = StartTarget.devbox(host: "devbox")
  private nonisolated static let boxStarting = "devbox-tester is starting"

  /// Makes sbd answer every later start with `reply`, and every read of the item with Ana as its holder.
  private func answer(
    _ model: BoardModel, _ sent: SentRequests, _ row: WorkItem = item("A"),
    starts reply: @escaping @Sendable () throws -> ItemStart
  ) throws {
    let detail = try JSON(encoding: WorkItemDetail(item: row, holder: ana))
    model.send = { op, args in
      sent.append(op, args)
      switch op {
      case "item": return detail
      case "items-start": return try JSON(encoding: reply())
      default: return .null
      }
    }
  }

  /// A model whose devbox start of the item answered Ana as its holder.
  private func heldOnDevbox(_ row: WorkItem = item("A")) async throws -> (BoardModel, SentRequests) {
    let (model, sent) = try model(holder: nil, start: .held(ana), item: row)
    model.startItem(row, on: Self.devbox)
    await answered(model, row)
    try #require(model.showsTakeOver(for: row))
    return (model, sent)
  }

  /// Presses Take Over for Ana's item and returns what it sent. It fails the test when the app asks for a folder.
  private func takeOver(
    _ model: BoardModel, _ sent: SentRequests, _ row: WorkItem = item("A")
  ) async throws -> [String: JSON] {
    let count = starts(sent).count
    model.startItem(row, takeover: ana) {
      Issue.record("the takeover asked for a folder")
      return nil
    }
    await answered(model, row)
    #expect(starts(sent).count == count + 1)
    return try #require(starts(sent).last)
  }

  /// sbd finds the checkout in the devbox's `repos`, so the app sends no folder.
  @Test func aDevboxStartSendsTheHostThePresetAndTheProjectAndNoPath() async throws {
    let (model, sent) = try model(holder: nil)
    model.pickItemGroup("g9", for: item("A"))

    model.startItem(item("A"), on: Self.devbox) {
      Issue.record("a devbox start asked for a folder")
      return "/work"
    }
    await answered(model)

    #expect(starts(sent) == [["source": "fixture", "id": "A", "preset": "plain", "group": "g9", "host": "devbox"]])
    #expect(model.itemSession(try #require(model.currentItem(of: "fixture"))) == "s1")
  }

  @Test func aDevboxStartOfASourceWithItsOwnPromptSendsNoPreset() async throws {
    let (model, sent) = try model(holder: nil)
    model.apply(itemSources: [source(ownPrompt: true)])

    model.startItem(item("A"), on: Self.devbox)
    await answered(model)

    #expect(starts(sent) == [["source": "fixture", "id": "A", "host": "devbox"]])
  }

  /// A click on Start itself stays on this Mac, also after a devbox start.
  @Test func aPlainStartAfterADevboxStartSendsNoHost() async throws {
    let (model, sent) = try model(holder: nil, reread: nil, start: .refused(Self.boxStarting))

    model.startItem(item("A"), on: Self.devbox)
    await answered(model)
    model.startItem(item("A"))
    await answered(model)

    #expect(starts(sent).map { $0["host"] } == ["devbox", nil])
  }

  @Test func aTakeoverAfterADevboxStartGoesToTheSameDevbox() async throws {
    let (model, sent) = try await heldOnDevbox()

    let args = try await takeOver(model, sent)

    #expect(args["host"] == "devbox")
    #expect(args["path"] == nil)
    #expect(args["takeover"]?["name"] == "Ana")
    #expect(args["takeover"]?["since"]?.string == ana.since)
  }

  /// A devbox needs no folder, so a takeover there asks for none.
  @Test func aTakeoverOnTheDevboxOfAnItemWithNoRepositoryAsksForNoFolder() async throws {
    let bare = bareItem()
    let (model, sent) = try await heldOnDevbox(bare)

    let args = try await takeOver(model, sent, bare)

    #expect(args["host"] == "devbox")
    #expect(args["path"] == nil)
  }

  /// A stopped devbox refuses the takeover while it starts, so the same takeover goes there again.
  @Test func aTakeoverRefusedWhileTheDevboxStartsGoesThereAgain() async throws {
    let (model, sent) = try await heldOnDevbox()
    try answer(model, sent) { throw Refusal(description: Self.boxStarting) }
    _ = try await takeOver(model, sent)
    try #require(model.itemState(item("A")).startError == Self.boxStarting)

    let again = try await takeOver(model, sent)

    #expect(again["host"] == "devbox")
    #expect(again["takeover"]?["name"] == "Ana")
  }

  /// The dialog offers This Mac too after a devbox start, so a devbox that keeps refusing doesn't block the takeover.
  @Test func aTakeoverOnThisMacAfterARefusedDevboxTakeoverSendsNoHost() async throws {
    let (model, sent) = try await heldOnDevbox()
    try answer(model, sent) { throw Refusal(description: "the branch exists on devbox") }
    _ = try await takeOver(model, sent)

    model.startItem(item("A"), on: .mac(folder: nil), takeover: ana)
    await answered(model)

    #expect(starts(sent).map { $0["host"] } == ["devbox", "devbox", nil])
    #expect(starts(sent).last?["takeover"]?["name"] == "Ana")
  }

  /// The devbox replaces the folder of the start before it, because sbd refuses a request with both. The start on
  /// this Mac answers a holder, so the app keeps its folder, and the read after it shows the item free again.
  @Test func aTakeoverAfterAFolderAndThenTheDevboxSendsOnlyTheDevbox() async throws {
    let bare = bareItem()
    let (model, sent) = try model(holder: nil, reread: nil, start: .held(ana), item: bare)
    model.startItem(bare) { "/work" }
    await answered(model, bare)
    try #require(model.itemState(bare).startTarget == .mac(folder: "/work"))
    try #require(model.showsItemStart(bare))
    try answer(model, sent, bare) { ItemStart(heldBy: ana) }
    model.startItem(bare, on: Self.devbox)
    await answered(model, bare)

    let args = try await takeOver(model, sent, bare)

    #expect(args["host"] == "devbox")
    #expect(args["path"] == nil)
  }

  @Test func aTakeoverAfterTheDevboxAndThenThisMacStaysOnThisMac() async throws {
    let (model, sent) = try model(holder: nil, reread: nil, start: .refused(Self.boxStarting))
    model.startItem(item("A"), on: Self.devbox)
    await answered(model)
    try answer(model, sent) { ItemStart(heldBy: ana) }
    model.startItem(item("A"))
    await answered(model)

    let args = try await takeOver(model, sent)

    #expect(starts(sent).map { $0["host"] } == ["devbox", nil, nil])
    #expect(args["path"] == nil)
    #expect(args["takeover"]?["name"] == "Ana")
  }

  // MARK: The folder of a start on this Mac

  @Test func aTakeoverReusesTheFolderThatTheUserPickedForTheStart() async throws {
    let bare = bareItem()
    let (model, sent) = try model(holder: nil, start: .held(ana), item: bare)
    model.startItem(bare) { "/work" }
    await answered(model, bare)

    let args = try await takeOver(model, sent, bare)

    #expect(args["path"] == "/work")
    #expect(args["host"] == nil)
  }

  /// sbd may have refused the folder itself, so the takeover asks for one again.
  @Test func aTakeoverAfterARefusedStartOnThisMacAsksForTheFolderAgain() async throws {
    let bare = bareItem()
    let (model, sent) = try model(holder: nil, start: .refused("not a checkout"), item: bare)
    model.startItem(bare) { "/work" }
    await answered(model, bare)
    try #require(model.showsTakeOver(for: bare))

    var asked = 0
    model.startItem(bare, takeover: ana) {
      asked += 1
      return "/elsewhere"
    }
    await answered(model, bare)

    #expect(asked == 1)
    #expect(starts(sent).map { $0["path"] } == ["/work", "/elsewhere"])
  }

  // MARK: Clone and Choose Folder after a devbox refusal

  /// Clone and Choose Folder start on this Mac, so a refusal of a devbox start offers neither, whatever its text says.
  /// The control is the same refusal of a start on this Mac.
  @Test func aDevboxStartRefusedForAMissingCheckoutOffersNoCloneAndNoFolder() async throws {
    let (model, _) = try model(holder: nil, reread: nil, start: .refused(missingCheckout))

    model.startItem(item("A"), on: Self.devbox)
    await answered(model)
    #expect(model.itemState(item("A")).startError == missingCheckout)
    #expect(!model.offersCheckout(for: item("A")))

    model.startItem(item("A"))
    await answered(model)
    #expect(model.itemState(item("A")).startError == missingCheckout)
    #expect(model.offersCheckout(for: item("A")))
  }

  /// The app read acme/other in the detail, and that read is old, or the next one is on its way. The old detail still
  /// helps when the row names no repository.
  @Test(arguments: [true, false], ["acme/ledger", "acme/other", nil] as [String?])
  func aDevboxOfAnItemWhoseDetailCanBeOldFollowsItsRow(_ isStale: Bool, _ repo: String?) throws {
    var row = item("A")
    row.repo = repo
    var old = row
    old.repo = "acme/other"
    let model = itemsModel([row])
    model.hosts = [HostStatus(name: "devbox", kind: "hogli", layout: "shared", repos: ["acme/ledger": "~/ledger"])]
    var state = WorkItemState(detail: WorkItemDetail(item: old))
    state.isStale = isStale
    state.reading = isStale ? nil : row
    model.work.items[row.key] = state

    let devbox = try #require(model.devboxes(for: row).first)

    #expect((devbox.refusal == nil) == (repo == "acme/ledger"))
    #expect(devbox.refusal?.contains("acme/other") != false)
  }

  /// The tab offers the takeover on the devbox again instead.
  @Test func aDevboxTakeoverRefusedForAMissingCheckoutOffersNoCloneAndNoFolder() async throws {
    let (model, sent) = try await heldOnDevbox()
    try answer(model, sent) { throw Refusal(description: missingCheckout) }

    _ = try await takeOver(model, sent)

    #expect(model.itemState(item("A")).startError == missingCheckout)
    #expect(model.failedTakeover(of: item("A")) == nil)
    #expect(!model.offersCheckout(for: item("A")))
    #expect(model.showsTakeOver(for: item("A")))
  }

  // MARK: The devboxes that Start offers

  /// The row's repository, the repository of the detail that the app has read (the outer nil is no detail), and
  /// whether the source gives its sessions its server. sbd starts the item in the detail's repository, which is the
  /// row's when the detail's answer names none.
  @Test(
    arguments: [
      ("acme/ledger", nil, nil, nil), (nil, nil, nil, "The item names no repository."),
      ("acme/other", nil, nil, "devbox has no checkout of acme/other. Add it to its repos in config.json."),
      ("acme/ledger", nil, true, "A session on a devbox can't get Tickets's MCP server."),
      (nil, "acme/ledger", nil, nil), (nil, .some(nil), nil, "The item names no repository."),
      ("acme/ledger", .some(nil), nil, nil), ("acme/other", "acme/ledger", nil, nil),
      ("acme/ledger", "acme/other", nil, "devbox has no checkout of acme/other. Add it to its repos in config.json."),
    ] as [(String?, String??, Bool?, String?)])
  func aDevboxIsOfferedWithTheReasonWhyItCanNotTakeTheItem(
    _ repo: String?, _ detailRepo: String??, _ sessionMcp: Bool?, _ refusal: String?
  ) {
    var row = item("A")
    row.repo = repo
    let model = itemsModel([row])
    model.apply(itemSources: [source(title: "Tickets", sessionMcp: sessionMcp)])
    if let detailRepo {
      var read = row
      read.repo = detailRepo
      model.work.items[row.key] = WorkItemState(detail: WorkItemDetail(item: read))
    }
    #expect(model.devboxes(for: row).isEmpty)

    model.hosts = [HostStatus(name: "devbox", kind: "hogli", layout: "shared", repos: ["acme/ledger": "~/ledger"])]

    #expect(model.devboxes(for: row).map(\.host) == ["devbox"])
    #expect(model.devboxes(for: row).map(\.refusal) == [refusal])
  }
}

// MARK: - Conditions and results

/// Start and the actions of a source whose items need a state for them.
@MainActor
@Suite struct WorkItemConditionTests {
  nonisolated private static let run = SourceDescriptor.Action(
    id: "run", title: "Run", needsDetail: true, hasResult: true)
  nonisolated private static let snooze = SourceDescriptor.Action(id: "snooze", title: "Snooze")
  nonisolated private static let refusal = "the item is snoozed"
  nonisolated private static let task = "https://tickets.example.com/tasks/1"

  nonisolated private static func detail(isRefused: Bool = false, holder: WorkItemHolder? = nil) -> WorkItemDetail {
    WorkItemDetail(
      item: item("A"), holder: holder, startRefusal: isRefused ? refusal : nil,
      actionRefusals: isRefused ? ["run": refusal] : nil)
  }

  /// A model on a tab whose item A has `detail`, or none that loaded. sbd answers the next reads of the item with
  /// `reads`, an error for nil, and repeats the last one. Without `reads`, each answer allows
  /// everything. `gate` holds each of those reads.
  private func model(
    _ detail: WorkItemDetail?, reads: [WorkItemDetail?]? = nil,
    action: Result<JSON, Refusal> = .success(["url": .string(task)]), gate: DispatchSemaphore? = nil,
    startNeedsDetail: Bool? = true
  ) throws -> (BoardModel, SentRequests) {
    let model = itemsModel([item("A")])
    var fixture = source(links: .init(takesOver: true))
    fixture.startNeedsDetail = startNeedsDetail
    fixture.actions = [Self.run, Self.snooze]
    model.apply(itemSources: [fixture])
    if let detail { model.work.items[item("A").key] = WorkItemState(detail: detail) }
    let sent = SentRequests()
    let refreshed = try JSON(encoding: list([item("A")]))
    let answers = try (reads ?? [Self.detail()]).map { try $0.map { try JSON(encoding: $0) } }
    let count = Counter()
    model.send = { op, args in
      sent.append(op, args)
      switch op {
      case "item":
        gate?.wait()
        guard let answer = answers[min(count.increment(), answers.count) - 1] else {
          throw Refusal(description: "offline")
        }
        return answer
      case "items-refresh": return refreshed
      case "items-do": return try action.get()
      default: return .null
      }
    }
    return (model, sent)
  }

  private func state(_ model: BoardModel) -> WorkItemState { model.itemState(item("A")) }

  private func offersRun(_ model: BoardModel) -> Bool { model.offersItemAction(Self.run, on: item("A")) }

  /// Waits until sbd has answered the action and the read of the item after it.
  private func act(
    _ model: BoardModel, _ sent: SentRequests, _ action: SourceDescriptor.Action = WorkItemConditionTests.run
  ) async {
    model.runItemAction(action, on: item("A"))
    await sent.wait(for: "item")
    await settle {
      state(model).runningAction == nil && state(model).reading == nil && !model.isRefreshingItems("fixture")
    }
  }

  // MARK: Before the detail and after it

  struct Row: Sendable, CustomTestStringConvertible {
    let testDescription: String
    let detail: WorkItemDetail?
    let isOffered: Bool
  }

  nonisolated static let rows: [Row] = [
    .init(testDescription: "no detail yet", detail: nil, isOffered: false),
    .init(testDescription: "a state that allows it", detail: detail(), isOffered: true),
    .init(testDescription: "another state", detail: detail(isRefused: true), isOffered: false),
  ]

  @Test(arguments: rows)
  func startAndRunShowOnlyForALoadedDetailThatAllowsThem(_ row: Row) async throws {
    let (model, sent) = try model(row.detail)

    #expect(model.showsItemStart(item("A")) == row.isOffered)
    #expect(offersRun(model) == row.isOffered)

    // A question can stay open while the item changes, so the request itself checks again.
    model.runItemAction(Self.run, on: item("A"))
    await settle { state(model).runningAction == nil }
    #expect(sent.ops.contains("items-do") == row.isOffered)
    let (other, _) = try self.model(row.detail)
    other.startItem(item("A"))
    #expect(state(other).starting == row.isOffered)
  }

  // MARK: A start beside a run

  @Test func aStartAndARunOfOneItemExcludeEachOther() throws {
    let (running, sentByRun) = try model(Self.detail())
    running.runItemAction(Self.run, on: item("A"))
    #expect(running.isItemBusy(item("A")))
    running.startItem(item("A"))
    #expect(!state(running).starting)
    #expect(!sentByRun.ops.contains("items-start"))

    let (starting, sentByStart) = try model(Self.detail())
    starting.startItem(item("A"))
    starting.runItemAction(Self.run, on: item("A"))
    #expect(state(starting).runningAction == nil)
    #expect(!sentByStart.ops.contains("items-do"))
  }

  /// sbd runs an action without a condition beside a start.
  @Test func anActionWithoutAConditionLeavesStartUsable() throws {
    let (model, _) = try model(Self.detail())

    model.runItemAction(Self.snooze, on: item("A"))
    #expect(state(model).runningAction == "snooze")
    model.startItem(item("A"))

    #expect(state(model).starting)
  }

  /// After a start, the app still has the detail from before it. After a release, the item is free and the session stays.
  @Test func aSessionOnAFreeItemHidesTheRun() throws {
    var worked = item("A")
    worked.session = "s1"
    let (model, sent) = try model(Self.detail())

    #expect(!model.offersItemAction(Self.run, on: worked))
    model.runItemAction(Self.run, on: worked)
    #expect(state(model).runningAction == nil)
    #expect(!sent.ops.contains("items-do"))
    #expect(model.offersItemAction(Self.snooze, on: worked))
  }

  /// Such an action, a Close for example, is for the items that someone works on.
  @Test func aSessionLeavesAnActionThatNeedsAnotherStateThanAStart() throws {
    var worked = item("A")
    worked.session = "s1"
    let (model, _) = try model(WorkItemDetail(item: item("A"), startRefusal: Self.refusal))

    #expect(model.offersItemAction(Self.run, on: worked))
  }

  /// The tracker can take a while to show the run, and a session would then do the same work.
  @Test(arguments: [true, false])
  func aRunHidesStartUntilTheTrackerShowsIt(_ showsRun: Bool) async throws {
    let after = WorkItemDetail(item: item("A"), actionRefusals: showsRun ? ["run": Self.refusal] : nil)
    let (model, sent) = try model(Self.detail(), reads: [after])

    await act(model, sent)

    #expect(model.showsItemStart(item("A")) == showsRun)
  }

  @Test(arguments: rows)
  func anActionWithoutAConditionAlwaysShows(_ row: Row) throws {
    let (model, _) = try model(row.detail)

    #expect(model.offersItemAction(Self.snooze, on: item("A")))
  }

  @Test func withoutAConditionStartShowsBeforeTheDetail() throws {
    let (model, _) = try model(nil, startNeedsDetail: nil)

    #expect(model.showsItemStart(item("A")))
  }

  @Test func aFailedFirstReadOffersNeither() async throws {
    let (model, _) = try model(nil, reads: [nil])

    model.loadItem(item("A"))
    await settle { state(model).detailError != nil }

    #expect(state(model).detailError != nil)
    #expect(!model.showsItemStart(item("A")))
    #expect(!offersRun(model))
  }

  /// A held item never meets the condition.
  @Test func aRefusedStateStillOffersATakeover() async throws {
    let (model, sent) = try model(Self.detail(isRefused: true, holder: ana))
    #expect(model.showsTakeOver(for: item("A")))
    #expect(!model.showsItemStart(item("A")))

    model.startItem(item("A"), takeover: ana)
    await sent.wait(for: "items-start")

    #expect(sent.ops.contains("items-start"))
  }

  // MARK: The result

  /// A run moves the item out of its state, so the read after it refuses another run.
  @Test(arguments: [nil, "No agent is free"] as [String?], [true, false])
  func aRunShowsItsURLInPlaceOfTheAction(_ problem: String?, _ isRefused: Bool) async throws {
    var reply: [String: JSON] = ["url": .string(Self.task)]
    reply["problem"] = problem.map(JSON.string)
    let (model, sent) = try model(
      Self.detail(), reads: [Self.detail(isRefused: isRefused)], action: .success(.object(reply)))

    await act(model, sent)

    #expect(state(model).actionResults["run"] == WorkItemActionResult(url: Self.task, problem: problem))
    #expect(!offersRun(model))
    #expect(state(model).actionError == nil)
    model.runItemAction(Self.run, on: item("A"))
    #expect(state(model).runningAction == nil)
    #expect(sent.ops.count { $0 == "items-do" } == 1)
  }

  /// The tracker chose this answer, and the manifest names no URL in it.
  @Test func anActionWithoutAResultShowsNoURL() async throws {
    let (model, sent) = try model(Self.detail())

    await act(model, sent, Self.snooze)

    #expect(state(model).actionResults.isEmpty)
    #expect(model.offersItemAction(Self.snooze, on: item("A")))
  }

  /// The run may have made a task that the app can't open.
  @Test(arguments: [.null, [:], ["url": 7]] as [JSON])
  func anAnswerWithoutAURLIsAnError(_ reply: JSON) async throws {
    let (model, sent) = try model(Self.detail(), action: .success(reply))

    await act(model, sent)

    #expect(state(model).actionError != nil)
    #expect(state(model).actionResults.isEmpty)
  }

  // MARK: An item that the list drops

  /// The list holds only items that no one works on, so a run drops its item.
  @Test(arguments: [true, false])
  func theItemOfARunStaysInThePaneWhileItHasTheFocus(_ fails: Bool) async throws {
    let (model, sent) = try model(
      Self.detail(), reads: [Self.detail(isRefused: true)],
      action: fails ? .failure(Refusal(description: "timed out")) : .success(["url": .string(Self.task)]))
    await act(model, sent)
    model.apply(itemList: list([item("B")]), for: openPage)

    #expect(model.currentItem(of: "fixture")?.id == "A")
    #expect((state(model).actionResults["run"] != nil) == !fails)

    model.work.queries["fixture"] = "B"
    #expect(model.currentItem(of: "fixture")?.id == "B", "a search shows only what it matches")
    model.work.queries["fixture"] = nil
    #expect(model.currentItem(of: "fixture")?.id == "A")

    model.showItems("mine", of: "fixture")
    model.apply(itemList: list([item("B")]), for: .init(source: "fixture", view: "mine"))
    #expect(model.currentItem(of: "fixture")?.id == "B", "another view starts at its first item")
  }

  /// The list drops an item that left the state, and the pane still says why sbd refused the start.
  @Test(arguments: [true, false])
  func aRefusedStartStaysInThePaneOnlyWithACondition(_ needsDetail: Bool) async throws {
    let (model, _) = try model(Self.detail(), startNeedsDetail: needsDetail ? true : nil)
    model.startItem(item("A"))
    await settle { !state(model).starting }
    try #require(state(model).startError != nil)

    model.apply(itemList: list([item("B")]), for: openPage)

    #expect(model.currentItem(of: "fixture")?.id == (needsDetail ? "A" : "B"))
  }

  /// The pane then shows only the kept copy of the item.
  @Test func aStartedItemThatLeftTheListKeepsItsSessionWhileItLasts() async throws {
    let (model, _) = try model(Self.detail())
    let answer = try JSON(encoding: ItemStart(started: needsItem("s1")))
    model.send = { op, _ in op == "items-start" ? answer : .null }
    model.startItem(item("A"))
    await settle { !state(model).starting }
    try #require(state(model).startError == nil)
    model.apply(itemList: list([item("B")]), for: openPage)

    let shown = try #require(model.currentItem(of: "fixture"))
    #expect(shown.id == "A")
    #expect(model.itemSession(shown) == "s1")
    #expect(!model.showsItemStart(shown))

    model.apply(.success([needsItem("s1")]), followups: nil)
    model.apply(.success([]), followups: nil)

    let left = try #require(model.currentItem(of: "fixture"))
    #expect(left.id == "A")
    #expect(model.itemSession(left) == nil)
  }

  @Test func theFocusCanLeaveADroppedItem() async throws {
    let (model, sent) = try model(Self.detail(), reads: [Self.detail(isRefused: true)])
    await act(model, sent)
    model.apply(itemList: list([item("B")]), for: openPage)

    model.moveItem(of: "fixture", by: 1)

    #expect(model.currentItem(of: "fixture")?.id == "B")
  }

  @Test func aSignOutForgetsTheKeptItem() async throws {
    let (model, sent) = try model(Self.detail())
    await act(model, sent)

    model.apply(itemSources: [source(state: .needsSignIn)])

    #expect(model.currentItem(of: "fixture") == nil)
  }

  @Test func anActionWithoutAConditionOrAResultKeepsNothing() async throws {
    let (model, sent) = try model(Self.detail())
    await act(model, sent, Self.snooze)

    model.apply(itemList: list([item("B")]), for: openPage)

    #expect(model.currentItem(of: "fixture")?.id == "B")
  }

  // MARK: After a failure

  /// An action without a condition stays as it is after a failure, so nothing reads the item.
  @Test func aFailedActionWithoutAConditionIsOfferedAtOnce() async throws {
    let (model, sent) = try model(Self.detail(), action: .failure(Refusal(description: "timed out")))

    model.runItemAction(Self.snooze, on: item("A"))
    await settle { state(model).actionError != nil && state(model).runningAction == nil }

    #expect(model.offersItemAction(Self.snooze, on: item("A")))
    #expect(offersRun(model))
    #expect(!sent.ops.contains("item"))
  }

  @Test(arguments: [false, true])
  func aFailedRunIsOfferedAgainOnlyAfterARead(_ isRefused: Bool) async throws {
    let gate = DispatchSemaphore(value: 0)
    let (model, sent) = try model(
      Self.detail(), reads: [Self.detail(isRefused: isRefused)], action: .failure(Refusal(description: "timed out")),
      gate: gate)

    model.runItemAction(Self.run, on: item("A"))
    await settle { state(model).actionError != nil && state(model).runningAction == nil }

    #expect(state(model).actionError == "timed out")
    #expect(!offersRun(model), "the read is on its way")
    model.runItemAction(Self.run, on: item("A"))
    #expect(state(model).runningAction == nil)
    #expect(sent.ops.count { $0 == "items-do" } == 1)

    gate.signal()
    await settle { state(model).reading == nil }
    #expect(sent.ops.count { $0 == "item" } == 1)
    #expect(offersRun(model) == !isRefused)
    #expect(state(model).actionError == "timed out")
  }

  /// The old detail stays on screen and still allows the run, but it is from before the failure.
  @Test func aFailedReadAfterAFailedRunOffersNoRun() async throws {
    let (model, sent) = try model(
      Self.detail(), reads: [nil, Self.detail()], action: .failure(Refusal(description: "timed out")))

    await act(model, sent)
    #expect(state(model).detail != nil && state(model).detailError != nil)
    #expect(!offersRun(model))

    model.loadItem(item("A"))
    await settle { state(model).detailError == nil }
    #expect(offersRun(model))
  }
}

@MainActor
@Suite struct WorkItemsWaitingTests {
  private func waiting(_ count: Int, state: SourceDescriptor.State = .ready) -> SourceDescriptor {
    source(title: "Tickets", state: state, links: .init(takesOver: true, waiting: count))
  }

  @Test(
    arguments: [
      (0, nil), (1, "1 item waits to be updated in Tickets"), (3, "3 items wait to be updated in Tickets"),
    ] as [(Int, String?)])
  func theBannerCountsTheItemsThatWait(_ count: Int, _ text: String?) {
    #expect(WorkItemsView.waitingLine(waiting(count)) == text)
  }

  @Test func aSourceWithoutLinksHasNoBanner() {
    #expect(WorkItemsView.waitingLine(source()) == nil)
  }

  /// What the tab draws for the source, without a window.
  private func drawn(_ descriptor: SourceDescriptor) throws -> Data {
    let model = offlineModel()
    model.send = { _, _ in .null }
    model.apply(itemSources: [descriptor])
    model.show(.source("fixture"))
    let host = NSHostingView(rootView: WorkItemsView(sourceID: "fixture").environmentObject(model))
    host.frame = NSRect(x: 0, y: 0, width: 900, height: 600)
    return try host.picture()
  }

  /// These states are what the links wait for, so the notice must not hide the banner. Two pictures without a banner
  /// are equal, so a difference is the banner.
  @Test(arguments: [.needsApproval, .needsSettings, .failed("unreadable")] as [SourceDescriptor.State])
  func theBannerShowsBesideANotice(_ state: SourceDescriptor.State) throws {
    let without = try drawn(waiting(0, state: state))
    try #require(try drawn(waiting(0, state: state)) == without)

    #expect(try drawn(waiting(1, state: state)) != without)
  }
}

@MainActor
@Suite struct WorkItemDetailPaneTests {
  private nonisolated static let created = "2026-12-22T10:00:00Z"
  private static let now = Transcript.milliseconds(created)! + 7_200_000

  @Test(
    arguments: [
      ("ACME-12", created, "ACME-12 · Infra · 2h"), ("ACME-12", nil, "ACME-12 · Infra"),
      ("0a1b2c3d-0000-4000-8000-000000000001", created, "Infra · 2h"), ("0a1b2c3d", "yesterday", "0a1b2c3d · Infra"),
    ] as [(String, String?, String)])
  func aRowShowsTheAgeAndNoUUID(_ id: String, _ createdAt: String?, _ caption: String) {
    let item = WorkItem(source: "fixture", id: id, title: "Rotate the key", caption: ["Infra"], createdAt: createdAt)

    #expect(WorkItemRows.caption(item, now: Self.now) == caption)
  }

  @Test func theFactsNameTheAgeAndNoTextTwice() {
    let item = WorkItem(
      source: "fixture", id: "T-1", title: "Rotate the key", caption: ["acme/ledger", "Infra"], status: "OPEN",
      repo: "acme/ledger", createdAt: Self.created)

    #expect(
      WorkItemDetailPane.facts(item, now: Self.now) == ["OPEN", "acme/ledger", "opened 2h ago", "Infra"])
  }

  @Test func aHolderWithoutATimeHoldsTheItem() {
    let since = "2026-12-22T10:00:00Z"
    let now = Transcript.milliseconds(since)! + 3_600_000
    let line = { WorkItemDetailPane.holderLine($0, now: now) }

    #expect(line(WorkItemHolder(name: "Ana")) == "Ana holds this item")
    #expect(line(WorkItemHolder(name: "Sam", isYou: true)) == "You (Sam) hold this item")
    #expect(line(WorkItemHolder(name: "Ana", since: since)) == "Ana has worked on this item since 1h ago")
  }

  @Test func theTakeOverQuestionNamesTheHolderAndTheSource() {
    let question = WorkItemDetailPane.takeOverQuestion(WorkItemHolder(name: "Ana"), source: "Tickets", now: 0)

    #expect(
      question
        == "Ana holds this item. Switchboard starts a session on it in manual mode and tells Tickets that you work on it now."
    )
  }
}

#if DEBUG
  /// A source picks its tab's title, so it can repeat another menu command's title.
  @Suite struct SourceTitleMenuTests {
    private func tabs(_ title: String) -> [TabDescriptor] {
      TabDescriptor.withShortcuts(
        MainView.allCases.map { TabDescriptor($0) } + [TabDescriptor(.source("x"), title: title, symbol: "bolt")])
    }

    /// The menu item of each shortcut that the app offers for `tabs`.
    @MainActor private func items(_ tabs: [TabDescriptor]) -> [ShellSelfTest.MenuKey] {
      AppShortcut.available(in: tabs).filter { $0.kind == .menu || $0.kind == .menuAlternate }.compactMap { entry in
        entry.menuTitles(in: tabs).first.map { .init(title: $0, press: .init(entry.keys[0])) }
      }
    }

    @MainActor @Test(arguments: ["Recent Places", "Inbox", "Linear"])
    func aRepeatedTitleIsNoMismatch(_ title: String) {
      let tabs = tabs(title)
      let items = items(tabs)

      #expect(ShellSelfTest.menuShortcutMismatches(items, in: tabs) == [])
      #expect(ShellSelfTest.menuShortcutMismatches(items.reversed(), in: tabs) == [])
    }

    @MainActor @Test func aCommandThatIsMissingBesideATabOfItsTitleIsStillReported() {
      let tabs = tabs("Recent Places")
      let press = AppShortcut.Press(AppShortcut.showRecentPlaces.keys[0])
      let items = items(tabs).filter { $0.press != press }

      #expect(ShellSelfTest.menuShortcutMismatches(items, in: tabs) == ["missing showRecentPlaces"])
    }

    /// macOS adds the item, so its key is right even though a tab has its title.
    @MainActor @Test func aSystemItemWithATabsTitleIsNoMismatch() throws {
      let press = try #require(AppShortcut.systemPresses.first)
      let tabs = tabs("Tab Bar")
      let system = ShellSelfTest.MenuKey(title: "Show Tab Bar", press: press)

      #expect(ShellSelfTest.menuShortcutMismatches([system] + items(tabs), in: tabs) == [])
      let missing = ShellSelfTest.menuShortcutMismatches(
        [system] + items(tabs).filter { $0.title != "Show Tab Bar" }, in: tabs)
      #expect(missing == ["missing showView(6)"])
    }
  }
#endif

// MARK: - A sign-out

/// The next sign-in of a source can be another person's, whose tracker can have an item with the same id.
@MainActor
@Suite struct WorkItemSignOutTests {
  nonisolated private static let run = SourceDescriptor.Action(id: "run", title: "Run", hasResult: true)
  nonisolated private static let task = "https://tickets.example.com/tasks/1"
  nonisolated private static let idle = SignInProgress(signedIn: false, waiting: false)
  nonisolated private static let ana = WorkItemHolder(name: "Ana Reed", claimId: "C-ANA")

  nonisolated private static func detail(_ body: String) -> WorkItemDetail {
    WorkItemDetail(item: item("A"), body: body)
  }

  /// What sbd answered about an item before the sign-out.
  enum Held: String, CaseIterable, Sendable {
    case actionResult, actionError, detail, detailError, holder, startError

    var state: WorkItemState {
      var state = WorkItemState()
      switch self {
      case .actionResult:
        state.actionResults = ["run": WorkItemActionResult(url: WorkItemSignOutTests.task, problem: "No agent is free")]
      case .actionError: state.actionError = "the ticket is closed"
      case .detail: state.detail = WorkItemSignOutTests.detail("theirs")
      case .detailError: state.detailError = "no ticket A"
      case .holder: state.heldBy = WorkItemSignOutTests.ana
      case .startError: state.startError = "Ana Reed holds the ticket"
      }
      return state
    }
  }

  /// A source that needs settings keeps the result of an action, which stops a second run of it.
  @Test(
    arguments: Held.allCases,
    [.needsSignIn, .needsSettings, .ready, .needsApproval, .failed("no answer")] as [SourceDescriptor.State])
  func onlyASourceThatNeedsASignInForgetsWhatSbdSaidAboutItsItems(
    _ held: Held, _ state: SourceDescriptor.State
  ) {
    let model = itemsModel([item("A")])
    let other = WorkItemKey(source: "other", id: "A")
    model.work.items[item("A").key] = held.state
    model.work.items[other] = held.state
    model.work.kept["fixture"] = item("A")

    model.apply(itemSources: [source(state: state, signIn: Self.idle), source("other")])

    let forgets = state == .needsSignIn
    #expect((model.work.items[item("A").key] == nil) == forgets)
    #expect((model.work.kept["fixture"] == nil) == forgets)
    #expect((model.work.lists[openPage] == nil) == forgets)
    #expect(model.work.items[other] != nil)
    if forgets {
      var fixture = source()
      fixture.actions = [Self.run]
      model.apply(itemSources: [fixture, source("other")])
      #expect(model.offersItemAction(Self.run, on: item("A")))
      #expect(model.itemHolder(item("A")) == nil)
    }
  }

  /// Why a read of a list failed under the sign-in that ended.
  enum Failed: String, CaseIterable, Sendable {
    case firstRead, poll, refresh
  }

  /// How the sign-in ends.
  enum Ending: String, CaseIterable, Sendable {
    /// A poll says that the source needs a sign-in.
    case poll
    /// sbd says yes to the app's Sign Out of a source in this state. No poll says that it needs a sign-in.
    case ready, needsSettings, needsApproval, failed

    var state: SourceDescriptor.State {
      switch self {
      case .poll: .needsSignIn
      case .ready: .ready
      case .failed: .failed(WorkItemSignOutTests.theirs)
      case .needsSettings: .needsSettings
      case .needsApproval: .needsApproval
      }
    }

    /// Ends the sign-in of the fixture, whose `shown` descriptor the app has.
    @MainActor func end(on model: BoardModel, _ shown: SourceDescriptor) async {
      guard self != .poll else {
        return model.apply(itemSources: [source(state: .needsSignIn, signIn: WorkItemSignOutTests.idle)])
      }
      var shown = shown
      shown.state = state
      model.apply(itemSources: [shown])
      let forgotten = model.work.forgotten["fixture"]
      model.signOutExtension("fixture")
      await settle { model.work.forgotten["fixture"] != forgotten }
      // A poll from the millisecond of sbd's yes counts as from before it.
      try? await Task.sleep(for: .milliseconds(2))
    }
  }

  /// The other view of the fixture, which the tab doesn't show when the sign-in ends.
  nonisolated private static let minePage = WorkItemsState.Page(source: "fixture", view: "mine")

  /// The tab shows why a list failed until the list's next read, so the next person would read the first one's error
  /// for a view that they open.
  @Test(arguments: Failed.allCases, Ending.allCases)
  func aSignOutForgetsWhyAListFailed(_ failed: Failed, _ ending: Ending) async throws {
    let model = itemsModel([item("A")])
    model.send = { _, _ in .null }
    model.apply(itemSources: [source(signIn: Self.idle)])
    let theirs = Self.theirs
    switch failed {
    case .firstRead: model.apply(itemList: list([], error: theirs, polledAt: nil), for: Self.minePage)
    case .poll: model.apply(itemRead: .failure(Refusal(description: theirs)), for: Self.minePage)
    case .refresh: model.work.refusals["fixture"] = .init(text: theirs, askedAt: 1)
    }

    await ending.end(on: model, source(signIn: Self.idle))
    model.apply(itemSources: [source(signIn: Self.idle)])
    model.showItems("mine", of: "fixture")

    // The model's own poll has no sbd, and its error can show instead.
    let shown = try #require(model.itemSource("fixture"))
    #expect(model.itemsContent(of: shown) != .failed(theirs))
    #expect(model.itemsWarning(of: shown) != theirs)
    #expect(!model.work.readErrors.values.contains(theirs))
    #expect(model.work.refusals["fixture"]?.text != theirs)
    #expect(!model.work.lists.values.contains { $0.error == theirs })
  }

  /// sbd lists a source that needs an approval or a setting as that, also after a sign-out. The app then learns of its
  /// own sign-out only from sbd's answer to it.
  nonisolated static let ownSignOuts: [(Ending, Bool)] = [Ending.ready, .needsSettings, .needsApproval].flatMap {
    ending in [true, false].map { (ending, $0) }
  }

  @Test(arguments: Held.allCases, ownSignOuts)
  func theAppsOwnSignOutForgetsWhatSbdSaidOnlyAfterSbdsYes(_ held: Held, _ row: (Ending, Bool)) async {
    let (ending, agrees) = row
    let model = itemsModel([item("A")])
    let other = WorkItemKey(source: "other", id: "A")
    model.work.items[item("A").key] = held.state
    model.work.items[other] = held.state
    model.work.kept["fixture"] = item("A")
    model.apply(itemSources: [source(state: ending.state, signIn: Self.idle), source("other")])
    let answered = Counter()
    model.send = { op, _ in
      guard op == "extension-signout" else { return .null }
      defer { answered.increment() }
      if !agrees { throw Refusal(description: "the Keychain is locked") }
      return .null
    }

    model.signOutExtension("fixture")
    await settle { answered.value == 1 }
    try? await Task.sleep(for: .milliseconds(200))

    #expect((model.work.items[item("A").key] == nil) == agrees)
    #expect((model.work.kept["fixture"] == nil) == agrees)
    #expect((model.work.lists[openPage] == nil) == agrees)
    #expect(model.work.items[other] != nil)
  }

  /// The request that is on its way to sbd when the source needs a sign-in.
  enum InFlight: String, CaseIterable, Sendable {
    case action = "items-do"
    case read = "item"
    case start = "items-start"
    case clone = "issues-clone"
    case refresh = "items-refresh"
  }

  nonisolated static let lateAnswers: [(InFlight, Bool, Ending)] = InFlight.allCases.flatMap { request in
    [false, true].flatMap { fails in [Ending.poll, .needsSettings].map { (request, fails, $0) } }
  }

  /// sbd answers the first `request` only after the next person signed in and opened the item with the same id.
  @Test(arguments: lateAnswers)
  func anAnswerFromBeforeASignOutChangesNothing(_ request: InFlight, _ fails: Bool, _ ending: Ending) async throws {
    let model = itemsModel([item("A")])
    var fixture = source(links: .init(takesOver: true))
    fixture.actions = [Self.run]
    model.apply(itemSources: [fixture])
    let gate = DispatchSemaphore(value: 0)
    let (sent, firsts, answered) = (SentRequests(), Counter(), Counter())
    let theirs = try JSON(encoding: Self.detail("theirs"))
    let ours = try JSON(encoding: Self.detail("ours"))
    let held = try JSON(encoding: ItemStart(heldBy: Self.ana))
    let theirList = try JSON(encoding: list([item("B")]))
    let refreshed = try JSON(encoding: list([item("A")]))
    model.send = { op, args in
      sent.append(op, args)
      let isFirst = op == request.rawValue && firsts.increment() == 1
      if isFirst { gate.wait() }
      defer { if isFirst { answered.increment() } }
      if isFirst, fails { throw Refusal(description: "the ticket is closed") }
      switch op {
      case "item": return isFirst ? theirs : ours
      case "items-do": return ["url": .string(Self.task), "problem": "No agent is free"]
      case "items-start": return held
      case "issues-clone": return ["path": "/tmp/ledger"]
      case "items-refresh": return isFirst ? theirList : refreshed
      default: return .null
      }
    }
    switch request {
    case .action: model.runItemAction(Self.run, on: item("A"))
    case .read: model.loadItem(item("A"))
    case .start: model.startItem(item("A"))
    case .clone: model.cloneAndStartItem(item("A"))
    case .refresh: model.refreshItems("fixture", olderThan: 0)
    }
    await sent.wait(for: request.rawValue)
    try #require(sent.ops.contains(request.rawValue))

    await ending.end(on: model, fixture)
    model.apply(itemSources: [fixture])
    model.loadItem(item("A"))
    await settle { model.itemState(item("A")).detail?.body == "ours" }
    let later = { sent.ops.filter { ["item", "items-start"].contains($0) } }
    let before = later()
    gate.signal()
    await settle { answered.value == 1 }
    try await Task.sleep(for: .milliseconds(200))

    #expect(later() == before)

    let state = model.itemState(item("A"))
    #expect(state.detail?.body == "ours")
    #expect(state.actionResults.isEmpty)
    #expect(state.heldBy == nil)
    #expect(state.actionError == nil && state.startError == nil && state.detailError == nil)
    #expect(model.offersItemAction(Self.run, on: item("A")))
    #expect(!model.work.lists.values.contains { $0.items.contains { $0.id == "B" } })
    #expect(model.work.refusals["fixture"] == nil)
  }

  /// The app has nothing stored for the source yet, so only the change of the source's state tells it to drop the
  /// answer.
  @Test(arguments: [false, true])
  func aFirstRefreshFromBeforeASignOutStoresNothing(_ fails: Bool) async throws {
    let model = offlineModel()
    model.apply(itemSources: [source()])
    let gate = DispatchSemaphore(value: 0)
    let (sent, answered) = (SentRequests(), Counter())
    let theirList = try JSON(encoding: list([item("B")]))
    model.send = { op, args in
      sent.append(op, args)
      guard op == "items-refresh" else { return .null }
      gate.wait()
      defer { answered.increment() }
      if fails { throw Refusal(description: "the tracker is down") }
      return theirList
    }
    model.refreshItems("fixture", olderThan: 0)
    await sent.wait(for: "items-refresh")
    try #require(model.work.items.isEmpty && model.work.lists.isEmpty && model.work.kept.isEmpty)

    model.apply(itemSources: [source(state: .needsSignIn, signIn: Self.idle)])
    model.apply(itemSources: [source()])
    gate.signal()
    await settle { answered.value == 1 }
    try await Task.sleep(for: .milliseconds(200))

    #expect(model.work.lists.isEmpty)
    #expect(model.work.refusals["fixture"] == nil)
    #expect(!model.isRefreshingItems("fixture"))
  }

  /// What names the first person in each answer of these tests.
  nonisolated static let theirs = "no project Zephyr for ana"
  nonisolated private static let signedIn = SignInProgress(signedIn: true, waiting: false)

  /// How the app learns that the sign-in ended while a poll is on its way. After sbd's refusal, it didn't end.
  enum Learned: String, Sendable { case poll, yes, refusal }

  /// What the poll's `items` answers. An sbd that hasn't read the source since it started answers no items.
  enum PollRead: String, CaseIterable, Sendable {
    case rows, unread, failure

    var answer: Result<WorkItemList, Error> {
      switch self {
      case .rows: .success(list([item("B", "Zephyr ticket")], polledAt: 5))
      case .unread: .success(list([], error: WorkItemSignOutTests.theirs, polledAt: nil))
      case .failure: .failure(Refusal(description: WorkItemSignOutTests.theirs))
      }
    }
  }

  /// A poll says that a source needs a sign-in only for one that was ready, and the app's own Sign Out also reaches a
  /// source in another state.
  nonisolated static let latePolls: [(Learned, Ending, PollRead)] =
    PollRead.allCases.map { (Learned.poll, Ending.ready, $0) }
    + [Learned.yes, .refusal].flatMap { learned in
      [Ending.ready, .failed, .needsSettings, .needsApproval].flatMap { before in
        PollRead.allCases.map { (learned, before, $0) }
      }
    }

  /// The poll asks sbd for the sources and for the shown list before the sign-in ends, and sbd answers both for the
  /// first person. The app takes the answers after it forgot the source. The other source's answers still count.
  @Test(arguments: latePolls)
  func aPollFromBeforeTheAppForgotASourceChangesNothing(_ row: (Learned, Ending, PollRead)) async throws {
    let (learned, before, read) = row
    let model = itemsModel([item("A")])
    let other = WorkItemKey(source: "other", id: "A")
    model.work.items[other] = Held.detail.state
    var polled = source(state: before.state, signIn: Self.signedIn)
    polled.count = 7
    var others = source("other")
    model.apply(itemSources: [polled, others])
    others.count = 3
    let answered = Counter()
    model.send = { op, _ in
      guard op == "extension-signout" else { return .null }
      defer { answered.increment() }
      if learned == .refusal { throw Refusal(description: "the Keychain is locked") }
      return .null
    }

    let askedAt = nowMs()
    let page = try #require(model.shownItems)
    try await Task.sleep(for: .milliseconds(2))
    // sbd keeps the count of its cached list after the sign-in ended.
    var needsSignIn = source(state: .needsSignIn, signIn: Self.idle)
    needsSignIn.count = 7
    if learned == .poll {
      model.apply(itemSources: [needsSignIn, others])
    } else {
      model.signOutExtension("fixture")
      await settle { answered.value == 1 && !model.extensions.working.contains("fixture") }
    }
    let forgotten = try #require(model.itemSource("fixture"))
    model.apply(itemSources: [learned == .poll ? needsSignIn : polled, others], askedAt: askedAt)
    model.apply(itemRead: read.answer, for: page)

    let shown = try #require(model.itemSource("fixture"))
    #expect(model.itemSource("other")?.count == 3)
    #expect(model.work.items[other] != nil)
    guard learned != .refusal else {
      #expect(shown == polled)
      #expect("\(model.work)".contains("Zephyr"))
      return
    }
    #expect(shown == forgotten)
    #expect(shown.count == nil)
    #expect(shown.signIn == Self.idle)
    let state: SourceDescriptor.State = [.ready, .failed].contains(before) ? .needsSignIn : before.state
    #expect(shown.state == state)
    #expect(!"\(model.work)".contains("Zephyr"), "\(model.work)")
    #expect(model.shownItems(of: "fixture").isEmpty)
    #expect(model.work.lists[openPage] == nil)
  }

  /// The model's own poll asks a client that reaches no sbd, so its read of the shown list fails.
  @Test func theModelsPollDropsItsAnswerOnceTheAppForgotTheSource() async throws {
    let model = itemsModel([item("A")])

    model.refresh(followups: true)
    model.forgetItems(of: "fixture")
    // The polls run one after the other, so the answer of the second one comes after the first one's.
    model.showItems("mine", of: "fixture")
    await settle { model.work.readErrors[Self.minePage] != nil }

    #expect(model.work.readErrors[Self.minePage] != nil)
    #expect(model.work.readErrors[openPage] == nil)
  }

  /// A sign-in request that sbd never answered leaves an error that sbd doesn't list. A poll ends it only when the
  /// source's descriptor changes, and the app's own sign-out has already changed the shown one.
  @Test func theAppsOwnSignOutDropsTheErrorOfItsLastSignInRequest() async throws {
    let model = itemsModel([item("A")])
    let polled = source(state: .failed(Self.theirs), signIn: Self.signedIn)
    model.apply(itemSources: [polled])
    model.send = { op, _ in
      if op == "extension-signin" { throw Refusal(description: "no answer from sbd") }
      return .null
    }
    model.signIn(to: "fixture")
    await settle { model.work.signIns["fixture"]?.problem != nil }
    try #require(model.work.signIns["fixture"]?.problem != nil)

    await Ending.failed.end(on: model, polled)
    model.apply(itemSources: [source(state: .needsSignIn, signIn: Self.idle)])

    #expect(model.work.signIns["fixture"]?.problem == nil)
    let shown = try #require(model.itemSource("fixture"))
    #expect(model.signInProgress(of: shown)?.error == nil)
  }

  /// sbd puts the error of a first read that failed in the source's state, and the tab shows it before the list.
  @Test(arguments: [Ending.ready, .failed, .needsSettings, .needsApproval])
  func theAppsOwnSignOutResetsWhatTheDescriptorSaidAboutThePerson(_ before: Ending) async throws {
    let model = itemsModel([item("A")])
    model.send = { _, _ in .null }
    var polled = source(state: before.state, signIn: Self.signedIn)
    polled.count = 7
    var others = source("other", state: .failed(Self.theirs), signIn: Self.signedIn)
    others.count = 3

    model.apply(itemSources: [polled, others])
    let forgotten = model.work.forgotten["fixture"]
    model.signOutExtension("fixture")
    await settle { model.work.forgotten["fixture"] != forgotten }

    let shown = try #require(model.itemSource("fixture"))
    #expect(shown.count == nil)
    #expect(shown.signIn == Self.idle)
    let state: SourceDescriptor.State = [.ready, .failed].contains(before) ? .needsSignIn : before.state
    #expect(shown.state == state)
    #expect(model.itemsContent(of: shown) != .failed(Self.theirs))
    #expect(model.itemSource("other") == others)
  }
}

@Suite struct SessionHeaderItemTests {
  private func link(_ url: String?) -> SessionInfo.Fact? {
    var s = needsItem("s1")
    s.item = Box(WorkItemRef(source: "fixture", id: "SEC-12", title: "Rotate the key", url: url))
    return SessionInfo(session: s).facts.first { $0.kind == .item }
  }

  @Test func theHeaderNamesTheItemAndLinksItsHttpsUrl() {
    let badge = link("https://example.com/SEC-12")

    #expect(badge?.text == "SEC-12")
    #expect(badge?.help == "Work item SEC-12: Rotate the key")
    #expect(badge?.url?.absoluteString == "https://example.com/SEC-12")
  }

  @Test(arguments: [nil, "javascript:alert(1)", "file:///etc/passwd", "http://example.com"])
  func anItemWithoutAnHttpsUrlHasNoLink(_ url: String?) {
    #expect(link(url)?.text == "SEC-12")
    #expect(link(url)?.url == nil)
  }

  @Test func aSessionWithNoItemHasNoBadge() {
    #expect(!SessionInfo(session: needsItem("s1")).facts.contains { $0.kind == .item })
  }
}
