import AppKit
import SwiftUI
import SwitchboardCore
import Testing

@testable import SwitchboardApp

/// Where the user reads, copies, and discards an edited reply that no shown Inbox item offers.
@MainActor
@Suite struct KeptDraftsViewTests {
  private nonisolated static let edited = "Edited after lunch."
  private static let key = MessageDrafts.replyKey(session: "a", ref: "summary:1", number: 1)
  private static let working = prompted(needsItem("a"))

  /// A model that lists `s`, which has the id `a`, and keeps the user's edit of a draft that `s` had before.
  private static func model(
    _ s: SessionSummary, text: String = edited, url: String? = replyTarget.url, post: DraftPost = .ready(replyTarget)
  ) throws -> BoardModel {
    let before = withDrafts("a", [post])
    let model = appliedModel([before])
    model.replyDraft(session: "a", ref: "summary:1", number: 1, initial: "Draft 1", label: "Reply to ann", url: url)
      .text = text
    if post != .ready(replyTarget) { model.apply(.success([before]), followups: nil) }
    model.apply(.success([s]), followups: nil)
    try #require(model.keptDrafts.map(\.key) == [key])
    return model
  }

  static func detail(_ s: SessionSummary, _ model: BoardModel) -> HostedView {
    HostedView(TriageDetail(session: s).environmentObject(model).frame(width: 700, height: 1200))
  }

  /// The view below a text, because `HostedView` records an issue for a view that draws nothing.
  private static func hosted(_ view: some View, _ model: BoardModel) -> HostedView {
    HostedView(
      VStack {
        Text("Top")
        view
      }
      .environmentObject(model).frame(width: 700))
  }

  private static func section(_ model: BoardModel) -> HostedView {
    hosted(KeptDraftsSection(session: working), model)
  }

  private static func strips(_ s: SessionSummary, _ model: BoardModel) -> HostedView {
    hosted(SessionStrips(session: s), model)
  }

  /// Reads the view itself, because an element answers for its value only while its window lives.
  private static func shows(_ text: String, in hosted: HostedView) -> Bool {
    hosted.currentElements().contains { element in
      if element.label.contains(text) { return true }
      guard element.object.responds(to: NSSelectorFromString("accessibilityValue")) else { return false }
      return (element.object.value(forKey: "accessibilityValue") as? String)?.contains(text) == true
    }
  }

  private static func buttons(_ prefix: String, in elements: [HostedElement]) -> [HostedElement] {
    elements.filter { $0.role == "AXButton" && $0.label.hasPrefix(prefix) }
  }

  private static func discards(in elements: [HostedElement]) -> [HostedElement] {
    buttons("Discard", in: elements).filter { $0.label.contains("Reply to ann") }
  }

  // MARK: Where the reply shows

  @Test(arguments: [
    Named("failed removal", HiddenItem.failedRemoval.session()),
    Named("due pause", HiddenItem.duePause.session()),
    Named("another item", needsItem("a")),
    Named("no item", prompted(needsItem("a"))),
  ])
  func theInboxShowsTheReplyOnceUnderEachKindOfDetail(_ detail: Named<SessionSummary>) throws {
    let hosted = Self.detail(detail.value, try Self.model(detail.value))

    #expect(Self.shows(Self.edited, in: hosted))
    #expect(Self.discards(in: hosted.elements).count == 1)
    #expect(Self.buttons("Post", in: hosted.elements).isEmpty)
  }

  /// The reply's own field has a Post button, and a kept reply has a Discard button.
  @Test(arguments: HiddenItem.allCases)
  func theInboxShowsTheReplyOnlyInItsFieldOnceTheItemIsBack(_ hidden: HiddenItem) throws {
    let model = try Self.model(hidden.session())
    let back = withDrafts("a", [.ready(replyTarget)])
    model.apply(.success([back]), followups: nil)

    let hosted = Self.detail(back, model)

    #expect(Self.shows(Self.edited, in: hosted))
    #expect(Self.buttons("Post", in: hosted.elements).count == 1)
    #expect(Self.discards(in: hosted.elements).isEmpty)
  }

  /// sbd removed this session's worktree, so the terminal pane shows text and starts no process.
  @Test func theInboxsTerminalPaneShowsTheReplyOnce() async throws {
    let s = doneSession(.removed, id: "a")
    let model = try Self.model(s)
    model.showingTerminal = true
    try #require(!s.hasTerminals)
    try #require(TriageDetail.pane(for: s, showingTerminal: true) == .terminal)
    let hosted = Self.detail(s, model)
    let show = Self.buttons("Show edited", in: hosted.elements)
    #expect(show.count == 1)
    #expect(Self.discards(in: hosted.elements).isEmpty)

    try #require(show.first).press()
    await settle { !Self.discards(in: hosted.currentElements()).isEmpty }

    #expect(Self.discards(in: hosted.currentElements()).count == 1)
  }

  /// The terminals below keep their height until the user asks for the text.
  @Test func theStripsShowOneLineUntilTheUserOpensIt() async throws {
    let hosted = Self.strips(Self.working, try Self.model(Self.working))
    #expect(Self.shows("1 edited reply", in: hosted))
    #expect(!Self.shows(Self.edited, in: hosted))

    try #require(Self.buttons("Show", in: hosted.elements).first).press()
    await settle { Self.shows(Self.edited, in: hosted) }

    #expect(Self.shows(Self.edited, in: hosted))
    #expect(Self.discards(in: hosted.currentElements()).count == 1)
  }

  /// The strip goes with its last reply. The next one must not take the terminals' height without a click.
  @Test func anOpenedStripStartsClosedForTheNextReply() async throws {
    let model = try Self.model(Self.working)
    let hosted = Self.strips(Self.working, model)
    try #require(Self.buttons("Show", in: hosted.elements).first).press()
    await settle { Self.shows(Self.edited, in: hosted) }
    try #require(Self.shows(Self.edited, in: hosted))

    model.apply(.success([withDrafts("a", [.ready(replyTarget)])]), followups: nil)
    await settle { !Self.shows("1 edited reply", in: hosted) }
    try #require(!Self.shows("1 edited reply", in: hosted))
    model.apply(.success([Self.working]), followups: nil)
    await settle { Self.shows("1 edited reply", in: hosted) }

    #expect(Self.shows("1 edited reply", in: hosted))
    #expect(!Self.shows(Self.edited, in: hosted))
  }

  @Test func theStripsOfASessionWithoutAKeptReplyDrawNothing() throws {
    let other = prompted(needsItem("b"))
    let model = try Self.model(Self.working)
    model.apply(.success([Self.working, other]), followups: nil)
    try #require(model.keptDrafts.map(\.key) == [Self.key])

    let drawn = Self.strips(other, model).elements

    #expect(drawn.map(\.role) == Self.hosted(EmptyView(), model).elements.map(\.role))
  }

  @Test func theInboxDetailOfASessionWithoutAKeptReplyShowsNone() throws {
    let other = prompted(needsItem("b"))
    let model = try Self.model(Self.working)
    model.apply(.success([Self.working, other]), followups: nil)
    try #require(model.keptDrafts.map(\.key) == [Self.key])

    let hosted = Self.detail(other, model)

    #expect(!Self.shows(Self.edited, in: hosted))
    #expect(Self.discards(in: hosted.elements).isEmpty)
  }

  // MARK: What the reply says

  /// The user could post a reply twice if the app said that GitHub doesn't have it.
  @Test(
    arguments: [
      (.ready(replyTarget), "not posted", "can't tell"),
      (.unknown(replyTarget, error: "HTTP 502"), "can't tell", "not posted"),
    ] as [(DraftPost, String, String)])
  func theCaptionSaysWhetherGitHubMayHaveTheReply(_ post: DraftPost, _ shown: String, _ absent: String) throws {
    let hosted = Self.section(try Self.model(Self.working, post: post))

    #expect(Self.shows(shown, in: hosted))
    #expect(!Self.shows(absent, in: hosted))
  }

  @Test func theReplyShowsTheErrorOfItsPost() throws {
    let model = try Self.model(Self.working)
    model.draftErrors[Self.key] = "HTTP 502 from GitHub"

    let hosted = Self.section(model)

    #expect(Self.shows("HTTP 502 from GitHub", in: hosted))
  }

  /// No test presses the link, which would open the browser.
  @Test(
    arguments: [
      (replyTarget.url, 1), ("http://github.com/PostHog/charts/pull/18303#discussion_r1001", 0), (nil, 0),
    ] as [(String?, Int)])
  func onlyAnHTTPSCommentGetsALink(_ url: String?, _ links: Int) throws {
    let hosted = Self.section(try Self.model(Self.working, url: url))

    try #require(Self.shows(Self.edited, in: hosted))
    #expect(hosted.elements.filter { $0.role == "AXLink" }.count == links)
  }

  // MARK: What the user can do

  /// sbd refuses a ref that is no longer the item's.
  @Test func theReplyHasNoPostButton() throws {
    let hosted = Self.section(try Self.model(Self.working))

    try #require(Self.discards(in: hosted.elements).count == 1)
    #expect(Self.buttons("Post", in: hosted.elements).isEmpty)
  }

  /// A discard while sbd posts would drop text that a failed post still needs.
  @Test func aReplyThatIsPostingHasNoDiscard() throws {
    let model = try Self.model(Self.working)
    model.postingDrafts = [Self.key]

    let hosted = Self.section(model)

    #expect(Self.shows("Posting…", in: hosted))
    #expect(Self.discards(in: hosted.elements).isEmpty)
  }

  /// The item lists a post that `sb draft post` or an earlier run of the app started, which `postingDrafts` lacks.
  @Test(
    arguments: HiddenItem.allCases,
    [
      (.ready(replyTarget), 1), (.posting(replyTarget), 0), (.unknown(replyTarget, error: "HTTP 502"), 1),
      (.failed(replyTarget, error: "HTTP 422"), 1),
    ] as [(DraftPost, Int)])
  func aHiddenItemsReplyHasDiscardUnlessTheItemListsItAsPosting(_ hidden: HiddenItem, _ row: (DraftPost, Int)) throws {
    let (post, discards) = row
    let hosted = Self.section(try Self.model(hidden.session(post), post: post))

    #expect(Self.discards(in: hosted.elements).count == discards)
    #expect(Self.shows("Posting…", in: hosted) == (discards == 0))
  }

  @Test func copyWritesTheReplysMarkdownAsPlainText() throws {
    let board = NSPasteboard(name: NSPasteboard.Name("kept-reply-test-\(UUID().uuidString)"))
    defer { board.releaseGlobally() }
    let markdown = "Use `x`, not **y**.\n\n- done"
    let model = try Self.model(Self.working, text: markdown)
    let hosted = HostedView(
      KeptDraftsSection(session: Self.working).environmentObject(model).environment(\.copyPasteboard, board.name))
    let button = try #require(Self.buttons("Copy edited reply: Reply to ann", in: hosted.elements).first)

    #expect(button.press())

    #expect(board.string(forType: .string) == markdown)
    #expect(board.string(forType: .html) == nil)
  }

  @Test func discardRemovesTheReplyFromTheModelAndTheView() async throws {
    let model = try Self.model(Self.working)
    let hosted = Self.section(model)

    #expect(try #require(Self.discards(in: hosted.elements).first).press())
    await settle { !Self.shows(Self.edited, in: hosted) }

    #expect(model.keptDrafts.isEmpty)
    #expect(!Self.shows(Self.edited, in: hosted))
  }
}
