import AppKit
import SwiftUI
import SwitchboardCore
import Testing

@testable import SwitchboardApp

private let goal = "Expired coupons stop applying at checkout."
private let sessionGoal = "Find out why old coupons still work."
private let changed = "The PR changed since the brief."
private let diffNotRead = "The brief did not read the diff."
private let noBrief = "There is no brief of this PR yet."
private let noPR = "The risk is not assessed because there is no PR yet."

/// A brief as sbd sends it, with every field filled and `fields` merged over it. A nil value leaves the key out, as
/// sbd does for a nil field.
private func brief(_ fields: [String: JSON?] = [:]) throws -> Box<PRBriefSummary> {
  var object: [String: JSON] = [
    "goal": .string(goal), "touches": "The checkout total and the coupon table.",
    "breaks": [
      ["what": "A coupon that ends today stops at midnight UTC.", "source": "Sources/Shop/Coupon.swift"],
      ["what": "Saved carts lose their discount.", "source": "description"],
    ],
    "undo": "Revert the PR. No data changes.",
    "unchecked": ["Carts in other currencies.", "The email receipt."],
    "diffRead": true, "outOfDate": false,
  ]
  for (key, value) in fields { object[key] = value }
  return Box(try JSONCoding.convert(JSON.object(object), to: PRBriefSummary.self))
}

/// A brief with no field filled but those in `fields`.
private func partialBrief(_ fields: [String: JSON?]) throws -> Box<PRBriefSummary> {
  let empty: [String: JSON?] = ["goal": nil, "touches": nil, "breaks": [], "undo": nil, "unchecked": []]
  return try brief(empty.merging(fields) { $1 })
}

private func pull(_ state: PRState = .open, url: String = "https://github.com/acme/shop/pull/42") -> PRSummary {
  PRSummary(PullRequest(id: "PR_42", number: 42, url: url, repo: "acme/shop", state: state))
}

private func session(_ pr: PRSummary?, _ brief: Box<PRBriefSummary>? = nil, goal: String? = nil) -> SessionSummary {
  var s = needsItem("s1", state: .working)
  s.pr = pr
  s.prBrief = brief
  s.goal = goal
  return s
}

private func rows(_ s: SessionSummary) -> [PRBriefSection.Row] { SidePanel(s).brief.rows }
private func notes(_ s: SessionSummary) -> [String] { SidePanel(s).brief.notes }

private let goalRow = PRBriefSection.Row(heading: "Goal", items: [.init(text: goal)])

/// Each field of a brief alone, and the one row that the section shows for it.
struct PRBriefField: Sendable, CustomTestStringConvertible {
  var key: String
  var value: JSON
  var row: PRBriefSection.Row
  var testDescription: String { key }

  static let all = [
    PRBriefField(key: "goal", value: .string(goal), row: goalRow),
    PRBriefField(key: "touches", value: "The cart.", row: .init(heading: "Touches", items: [.init(text: "The cart.")])),
    PRBriefField(
      key: "breaks", value: [["what": "Carts empty.", "source": "description"]],
      row: .init(heading: "Could break", items: [.init(text: "Carts empty.", source: "description")])),
    PRBriefField(key: "undo", value: "Revert it.", row: .init(heading: "Undo", items: [.init(text: "Revert it.")])),
    PRBriefField(
      key: "unchecked", value: ["Refunds."], row: .init(heading: "Not checked", items: [.init(text: "Refunds.")])),
  ]
}

@Suite struct PRBriefSectionTests {
  // MARK: A current brief

  /// The rows are compared whole, so a risk rating or any other extra row fails the test.
  @Test func aCurrentBriefShowsItsFieldsInOrderWithTheSourceOfEachRisk() throws {
    let shown = rows(session(pull(), try brief()))

    #expect(
      shown == [
        goalRow,
        .init(heading: "Touches", items: [.init(text: "The checkout total and the coupon table.")]),
        .init(
          heading: "Could break",
          items: [
            .init(text: "A coupon that ends today stops at midnight UTC.", source: "Sources/Shop/Coupon.swift"),
            .init(text: "Saved carts lose their discount.", source: "description"),
          ]),
        .init(heading: "Undo", items: [.init(text: "Revert the PR. No data changes.")]),
        .init(
          heading: "Not checked", items: [.init(text: "Carts in other currencies."), .init(text: "The email receipt.")]),
      ])
  }

  @Test func aCurrentBriefThatReadTheDiffShowsNoNote() throws {
    #expect(notes(session(pull(), try brief())).isEmpty)
  }

  // MARK: Notes about the brief

  @Test func anOutOfDateBriefKeepsItsTextAndSaysThatThePRChanged() throws {
    let current = session(pull(), try brief())
    let old = session(pull(), try brief(["outOfDate": true]))

    #expect(rows(old) == rows(current))
    #expect(notes(old) == [changed])
  }

  @Test func aBriefThatDidNotReadTheDiffKeepsItsTextAndSaysSo() throws {
    let current = session(pull(), try brief())
    let withoutDiff = session(pull(), try brief(["diffRead": false]))

    #expect(rows(withoutDiff) == rows(current))
    #expect(notes(withoutDiff) == [diffNotRead])
  }

  /// An older sbd didn't record whether the model read the diff.
  @Test func aBriefThatDoesNotSayWhetherItReadTheDiffShowsNoNote() throws {
    #expect(notes(session(pull(), try brief(["diffRead": nil]))).isEmpty)
  }

  @Test func anOutOfDateBriefWithoutTheDiffSaysBoth() throws {
    let shown = notes(session(pull(), try brief(["outOfDate": true, "diffRead": false])))

    #expect(Set(shown) == [changed, diffNotRead])
    #expect(shown.count == 2)
  }

  // MARK: A brief with empty fields

  @Test(arguments: PRBriefField.all)
  func aBriefWithOneFieldShowsOnlyThatHeading(_ field: PRBriefField) throws {
    #expect(rows(session(pull(), try partialBrief([field.key: field.value]))) == [field.row])
  }

  @Test(arguments: PRBriefField.all)
  func aFullBriefWithoutOneFieldLeavesOutOnlyThatHeading(_ field: PRBriefField) throws {
    let isList = field.value.array != nil
    let without = rows(session(pull(), try brief([field.key: isList ? [] : nil])))
    let all = rows(session(pull(), try brief()))

    #expect(without == all.filter { $0.heading != field.row.heading })
    #expect(without.count == all.count - 1)
  }

  // MARK: The session's goal and the brief's goal

  @Test func theBriefsGoalShowsOnceInPlaceOfTheSessionsGoal() throws {
    let shown = rows(session(pull(), try brief(), goal: sessionGoal))

    #expect(shown.filter { $0.heading == "Goal" } == [goalRow])
    #expect(!shown.flatMap(\.items).contains { $0.text == sessionGoal })
  }

  /// `sb get` also shows the session's goal when the brief has none.
  @Test func theSessionsGoalShowsWhenTheBriefHasNone() throws {
    let shown = rows(session(pull(), try partialBrief(["undo": "Revert it."]), goal: sessionGoal))

    #expect(
      shown == [
        .init(heading: "Goal", items: [.init(text: sessionGoal)]),
        .init(heading: "Undo", items: [.init(text: "Revert it.")]),
      ])
  }

  // MARK: No PR

  @Test func aSessionWithoutAPRShowsItsGoalAndThatTheRiskIsNotAssessed() {
    let s = session(nil, goal: sessionGoal)

    #expect(rows(s) == [.init(heading: "Goal", items: [.init(text: sessionGoal)])])
    #expect(notes(s) == [noPR])
  }

  @Test(arguments: [nil, ""] as [String?])
  func aSessionWithoutAPRAndWithoutAGoalShowsOnlyTheLineAboutTheRisk(_ goal: String?) {
    let s = session(nil, goal: goal)

    #expect(rows(s).isEmpty)
    #expect(notes(s) == [noPR])
  }

  // MARK: Finished PRs and PRs without a brief

  @Test(arguments: [PRState.merged, .closed])
  func aFinishedPRKeepsItsLastBrief(_ state: PRState) throws {
    let finished = session(pull(state), try brief())

    #expect(rows(finished) == rows(session(pull(), try brief())))
    #expect(notes(finished).isEmpty)
  }

  /// sbd writes no brief of a finished PR, so only an open one says that its brief is missing.
  @Test(arguments: [(PRState.open, [noBrief]), (.merged, []), (.closed, [])])
  func aPRWithoutABriefShowsTheSessionsGoalAndSaysSoWhileItIsOpen(_ state: PRState, _ expected: [String]) {
    let s = session(pull(state), goal: sessionGoal)

    #expect(rows(s) == [.init(heading: "Goal", items: [.init(text: sessionGoal)])])
    #expect(notes(s) == expected)
  }

  /// sbd briefs no merge request, so nothing says that a brief is missing.
  @Test func aGitLabMergeRequestWithoutAGoalShowsNoSection() throws {
    let request = pull(url: "https://gitlab.com/acme/shop/-/merge_requests/42")
    try #require(request.gitlabHost == "gitlab.com")

    #expect(SidePanel(session(request)).brief.isEmpty)
  }

  @Test func aGitLabMergeRequestWithAGoalShowsOnlyTheGoal() throws {
    let s = session(pull(url: "https://gitlab.com/acme/shop/-/merge_requests/42"), goal: sessionGoal)
    try #require(s.pr?.gitlabHost == "gitlab.com")

    #expect(rows(s) == [.init(heading: "Goal", items: [.init(text: sessionGoal)])])
    #expect(notes(s).isEmpty)
  }

  // MARK: Sessions that aren't work

  @Test(arguments: SessionKind.allCases.filter { $0 != .work })
  func aSessionThatIsNotWorkShowsNoSection(_ kind: SessionKind) throws {
    var withPR = session(pull(), try brief(), goal: sessionGoal)
    withPR.kind = kind
    var without = session(nil, goal: sessionGoal)
    without.kind = kind

    #expect(SidePanel(withPR).brief.isEmpty)
    #expect(SidePanel(without).brief.isEmpty)
    #expect(PRBriefPopover(withPR) == nil)
  }

  // MARK: VoiceOver

  @Test func voiceOverReadsTheGoalThenTheNotesThenEachFieldWithItsSource() throws {
    let s = session(
      pull(),
      try partialBrief([
        "goal": .string(goal), "breaks": [["what": "Carts empty.", "source": "description"]], "undo": "Revert it.",
        "outOfDate": true,
      ]))

    #expect(
      SidePanel(s).brief.spoken == """
        Goal: \(goal)
        \(changed)
        Could break: Carts empty. Source: PR description.
        Undo: Revert it.
        """)
  }
}

/// A session with a PR link in each state that changes the section.
enum PRBriefLinkedState: CaseIterable {
  case current, outOfDate, withoutDiff, onlyUndo, bothGoals, merged, closed, noBrief

  func summary() throws -> SessionSummary {
    switch self {
    case .current: session(pull(), try brief())
    case .outOfDate: session(pull(), try brief(["outOfDate": true]))
    case .withoutDiff: session(pull(), try brief(["diffRead": false]))
    case .onlyUndo: session(pull(), try partialBrief(["undo": "Revert it."]))
    case .bothGoals: session(pull(), try brief(), goal: sessionGoal)
    case .merged: session(pull(.merged), try brief())
    case .closed: session(pull(.closed), try brief())
    case .noBrief: session(pull())
    }
  }
}

/// A way that a session's side panel stops showing.
enum SidePanelHide: CaseIterable {
  case turnedOff, tooNarrow
}

@MainActor
@Suite struct PRBriefPopoverTests {
  @Test(arguments: PRBriefLinkedState.allCases)
  func thePopoverShowsWhatTheSidePanelShows(_ state: PRBriefLinkedState) throws {
    let s = try state.summary()
    let popover = try #require(PRBriefPopover(s))

    #expect(popover.brief == SidePanel(s).brief)
  }

  /// A docket row's PR link opens the PR that docket reviews, and the session's brief is about another PR.
  @Test func aDocketRowsLinkHasNoPopover() throws {
    var s = docketSession("d")
    s.pr = pull()
    s.prBrief = try brief()

    #expect(PRBriefPopover(s) == nil)
  }

  @Test func aLinkWithNothingToShowHasNoPopover() {
    let request = pull(url: "https://gitlab.com/acme/shop/-/merge_requests/42")

    #expect(PRBriefPopover(session(request)) == nil)
    #expect(PRBriefPopover(session(pull(.merged))) == nil)
  }

  /// The room below the link on a laptop's screen.
  private static let laptopRoom: CGFloat = 700

  @Test func aBriefAtThePromptsLimitsShowsWhole() throws {
    let s = session(pull(), try briefAtThePromptsLimits())
    let popover = try #require(PRBriefPopover(s))

    let card = height(popover, room: Self.laptopRoom)

    #expect(card == (try wholeHeight(s)))
    #expect(card <= Self.laptopRoom)
  }

  @Test func aBriefThatAlmostFitsKeepsItsGoalAndRisksWhole() throws {
    let full = try briefAtThePromptsLimits()
    var short = full.value
    short.touches = "Totals."
    short.undo = "Revert."
    short.unchecked = ["Taxes.", "Refunds.", "Tips."]
    let popover = try #require(PRBriefPopover(session(pull(), full)))
    let expected = try wholeHeight(session(pull(), Box(short)))
    try #require(expected < 600)

    #expect(height(popover, room: 600) == expected)
  }

  /// sbd keeps up to 600 characters of each text.
  @Test(arguments: [700, 600, 500] as [CGFloat])
  func aBriefThatIsTallerThanItsRoomIsCutToFit(_ room: CGFloat) throws {
    let popover = try #require(PRBriefPopover(session(pull(), try briefOfLongTexts())))

    let card = height(popover, room: room)

    #expect(height(popover, room: 10_000) > Self.laptopRoom)
    #expect(card <= room)
    #expect(card > room / 2)
  }

  @Test func aBriefOfLongTextsShowsWholeWhereItFits() throws {
    let s = session(pull(), try briefOfLongTexts())
    let popover = try #require(PRBriefPopover(s))
    let whole = height(popover, room: 10_000)

    #expect(whole == (try wholeHeight(s)))
    #expect(height(popover, room: whole) == whole)
    #expect(height(popover, room: whole - 1) < whole)
  }

  /// The open card follows its link, and its room changes with the link's place on the screen.
  @Test(.enabled(if: NSScreen.main != nil, "The card needs a screen"))
  func theOpenCardUsesTheRoomBesideItsLink() throws {
    _ = NSApplication.shared
    let popover = try #require(PRBriefPopover(session(pull(), try briefOfLongTexts())))
    let screen = try #require(NSScreen.main).visibleFrame
    let window = NSWindow(contentRect: screen, styleMask: [], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.alphaValue = 0
    let content = NSView(frame: NSRect(origin: .zero, size: screen.size))
    window.contentView = content
    let link = NSView(frame: NSRect(x: 20, y: screen.height - 40, width: 100, height: 16))
    content.addSubview(link)
    let anchor = HoverAnchor(view: link)
    let presenter = HoverCardPanel<String>(clickable: false) { _ in AnyView(popover) }
    defer { presenter.hide() }

    for y in [screen.height - 40, screen.height / 2] {
      link.setFrameOrigin(NSPoint(x: 20, y: y))
      presenter.show("s1", below: anchor)
      let (tile, visible) = ChildPanel.frames(of: anchor, in: window)
      let (below, above) = ChildPanel.room(anchor: tile, screen: visible)
      let room = max(below, above)
      let card = try #require(presenter.panel?.frame)

      #expect(card.height == min(height(popover, room: room), room))
      #expect(!card.intersects(tile))
      #expect(visible.contains(card))
    }
    withExtendedLifetime(window) {}
  }

  private func height(_ view: some View, room: CGFloat) -> CGFloat {
    NSHostingView(rootView: HoverCardRoom(height: room) { view }).fittingSize.height
  }

  /// The height of the session's card with no text cut. A brief of one-word texts, which no line limit cuts, gives the
  /// height that the card adds around its section.
  private func wholeHeight(_ s: SessionSummary) throws -> CGFloat {
    let short = session(pull(), try brief(["goal": "Rounding.", "touches": "Totals.", "breaks": [], "unchecked": []]))
    func section(_ s: SessionSummary) -> CGFloat {
      // The card's text is as wide as the card without its padding.
      height(PRBriefSectionView(brief: SidePanel(s).brief).frame(width: PRBriefPopover.width - 24), room: 10_000)
    }
    return section(s) + height(try #require(PRBriefPopover(short)), room: 10_000) - section(short)
  }

  /// Every field at the word limit of `prompts/merge-brief.md`, with both notes. The prompt limits only the number of
  /// risks and unchecked items, so each has 15 words here. The risks' sources are long paths without a space.
  private func briefAtThePromptsLimits() throws -> Box<PRBriefSummary> {
    let words = """
      Shoppers who pay in another currency see a checkout total that differs from the invoice by a cent, \
      because each service rounds the amount. The change rounds once, when the amount is displayed, and stores \
      the exact amount everywhere else.
      """.split(separator: " ")
    try #require(words.count == 40)
    func text(_ count: Int) -> JSON { .string(words.prefix(count).joined(separator: " ")) }
    let risk: JSON = [
      "what": text(15),
      "source": "Sources/Payments/Checkout/Currency/Rounding/DisplayCurrencyRoundingPolicyConfiguration.swift",
    ]
    return try brief([
      "goal": text(40), "touches": text(25), "breaks": [risk, risk, risk], "undo": text(20),
      "unchecked": [text(15), text(15), text(15)], "diffRead": false, "outOfDate": true,
    ])
  }

  private func briefOfLongTexts() throws -> Box<PRBriefSummary> {
    let text = String(String(repeating: "coupon totals ", count: 50).prefix(600))
    let risk: JSON = ["what": .string(text), "source": "Sources/Shop/Checkout/Coupons/CouponExpiryCalculator.swift"]
    return try brief([
      "goal": .string(text), "touches": .string(text), "breaks": [risk, risk, risk], "undo": .string(text),
      "unchecked": [.string(text), .string(text), .string(text)], "diffRead": false, "outOfDate": true,
    ])
  }

  /// The Inbox keeps the header while its item changes, so the popover can outlive the session that it is about.
  @Test(arguments: [true, false])
  func theOpenPopoverClosesWhenTheHeaderShowsAnotherSession(_ nextHasPopover: Bool) async throws {
    let a = session(pull(), try brief())
    var b = session(nextHasPopover ? pull() : nil, nextHasPopover ? try brief() : nil)
    b.id = "s2"
    let model = appliedModel([a, b])
    let host = NSHostingView(rootView: header(a, model))
    let window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 900, height: 200), styleMask: [.titled], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.alphaValue = 0
    window.contentView = host
    host.layoutSubtreeIfNeeded()
    let card = try #require(model.briefCard)
    card.pin("s1", below: HoverAnchor(view: host))
    try #require(card.shown == "s1")

    host.rootView = header(b, model)
    host.layoutSubtreeIfNeeded()
    await settle { card.shown == nil }

    #expect(card.shown == nil)
    withExtendedLifetime(window) {}
  }

  private func header(_ s: SessionSummary, _ model: BoardModel) -> AnyView {
    AnyView(SessionHeader(session: s, conversationsMenu: nil).environmentObject(model).inlineLinks(model))
  }

  @Test(arguments: SidePanelHide.allCases)
  func theLinkHasACardOnlyWhileTheSidePanelIsHidden(_ hide: SidePanelHide) async throws {
    try await withSidePanelSetting(true) { defaults in
      let s = try sessionWithoutTerminals()
      let hosted = HostedLink(SessionView(session: s), appliedModel([s]), defaults)
      await hosted.settle { $0 == nil }
      try #require(try hosted.link().card == nil)

      switch hide {
      case .turnedOff: defaults.set(false, forKey: Self.sidePanelKey)
      case .tooNarrow: hosted.resize(width: SidePanel.width - 1)
      }
      await hosted.settle { $0 != nil }

      #expect(try hosted.link().card === hosted.model.briefCard)
    }
  }

  @Test func theOpenCardClosesWhenTheSidePanelAppears() async throws {
    try await withSidePanelSetting(false) { defaults in
      let s = try sessionWithoutTerminals()
      let hosted = HostedLink(SessionView(session: s), appliedModel([s]), defaults)
      await hosted.settle { $0 != nil }
      let link = try hosted.link()
      let card = try #require(link.card)
      card.pin(s.id, below: HoverAnchor(view: link))
      try #require(card.shown == s.id)

      defaults.set(true, forKey: Self.sidePanelKey)
      await hosted.settle { _ in card.shown == nil }

      #expect(card.shown == nil)
    }
  }

  @Test func theInboxLinkHasACardOnlyWithoutTheTerminalPanesSidePanel() async throws {
    try await withSidePanelSetting(true) { defaults in
      let s = try sessionWithoutTerminals()
      let model = appliedModel([s])
      model.showingTerminal = true
      try #require(TriageDetail.pane(for: s, showingTerminal: true) == .terminal)
      let hosted = HostedLink(TriageDetail(session: s), model, defaults)
      await hosted.settle { $0 == nil }
      #expect(try hosted.link().card == nil)

      model.showingTerminal = false
      await hosted.settle { $0 != nil }

      #expect(try hosted.link().card === model.briefCard)
    }
  }

  private static let sidePanelKey = "sessionSidePanel"

  /// Runs `body` with a private defaults suite that holds the side panel's setting, and removes the suite afterward.
  private func withSidePanelSetting(_ shows: Bool, _ body: @MainActor (UserDefaults) async throws -> Void) async throws
  {
    let name = "PRBriefPopoverTests.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: name))
    defer { defaults.removePersistentDomain(forName: name) }
    defaults.set(shows, forKey: Self.sidePanelKey)
    try await body(defaults)
  }

  /// The views show text in place of this session's terminals, so hosting them starts no process.
  private func sessionWithoutTerminals() throws -> SessionSummary {
    var s = session(pull(), try brief())
    s.cleanup = CleanupStatus(state: .removed)
    try #require(!s.hasTerminals)
    return s
  }
}

/// A view that draws a session's header, in an invisible window.
@MainActor
private final class HostedLink {
  let model: BoardModel
  private let content: (CGFloat) -> AnyView
  private let host: NSHostingView<AnyView>
  private let window: NSWindow

  init(_ view: some View, _ model: BoardModel, _ defaults: UserDefaults) {
    self.model = model
    let content = { (width: CGFloat) in
      AnyView(
        view.environmentObject(model).inlineLinks(model).defaultAppStorage(defaults).frame(width: width, height: 600))
    }
    self.content = content
    host = NSHostingView(rootView: content(900))
    window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 900, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.alphaValue = 0
    window.contentView = host
    host.layoutSubtreeIfNeeded()
  }

  func resize(width: CGFloat) {
    host.rootView = content(width)
    host.layoutSubtreeIfNeeded()
  }

  /// The view that opens the brief card from the PR link.
  func link() throws -> HoverCardAnchorView {
    try #require(host.firstDescendant(HoverCardAnchorView.self))
  }

  /// Waits until `done` is true of the link's card.
  func settle(_ done: (HoverCard<String>?) -> Bool) async {
    await SwitchboardAppTests.settle {
      host.layoutSubtreeIfNeeded()
      return (try? link()).map { done($0.card) } ?? false
    }
  }
}
