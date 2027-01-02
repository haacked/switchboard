import AppKit
import SwiftUI
import Testing

@testable import SwitchboardApp
@testable import SwitchboardCore

// `Stage`, `withStage`, `FocusProbe`, `escape(isRepeat:in:)`, and `sessionWithNote` are in SidePanelOverTests.swift.
// The element helpers, such as `reading`, and `InboxCard` are in ApprovalCardTests.swift.

// MARK: - Names on the card

@MainActor
private enum ReplyNames {
  static let replyLink = "Read the full reply"
  static let stepsLink = "See Claude's latest steps"
  static let links = [replyLink, stepsLink]
  static let replyHeading = "Reply"
  static let close = "Close"
  static let nothing = "No reply or steps to show."
  static let identifier = "session-reply-panel"
  static let askButton = "Ask about this"
  static let askField = "Ask the session a question"
  static let messageField = "Message Claude…"

  static func open(_ session: String, in model: BoardModel) { model.openReply(session) }
  static func openSession(in model: BoardModel) -> String? { model.replyPanel }
}

@MainActor
extension Stage {
  fileprivate var openReply: String? { ReplyNames.openSession(in: model) }

  /// The card never shows the whole reply of `replySession`, so the text shows only in the panel.
  fileprivate func showsReply(_ text: String = replyText) -> Bool { !elements.reading(text).isEmpty }

  fileprivate func waitFor(reply: Bool) async {
    await settle { showsReply() == reply }
    #expect(showsReply() == reply)
  }

  /// Opens the reply with the card's link, as a click does.
  fileprivate func openReplyFromTheCard() async throws {
    await settle { !elements.buttons(ReplyNames.replyLink).isEmpty }
    #expect(try #require(elements.buttons(ReplyNames.replyLink).first).press())
    await waitFor(reply: true)
  }

  fileprivate func press(_ label: String) async throws {
    await settle { elements.buttons(label).first?.isEnabled == true }
    #expect(try #require(elements.buttons(label).first, "no button \(label)").press())
  }

  fileprivate func field(_ placeholder: String) throws -> NSTextField {
    window.contentView?.layoutSubtreeIfNeeded()
    return try #require(
      window.contentView?.firstDescendant(
        NSTextField.self, where: { $0.isEditable && $0.placeholderString == placeholder }), "no field \(placeholder)")
  }

  fileprivate var storedSetting: Bool? { defaults.object(forKey: "inboxSidePanel") as? Bool }

  /// Lists `session` as the next refresh does, and redraws the pane with it.
  fileprivate func refresh(_ session: SessionSummary) {
    model.apply(.success([session, sessionWithNote("s2")]), followups: nil)
    show(session)
  }
}

// MARK: - Fixtures

private let replyText = "The full reply names the coupon table."
private let stepText = "I read the coupon migration."

/// Session `s1` with a note, a last reply, and an item from `source`. The session wrote the item by default, so its
/// reply is behind the link.
private func replySession(
  _ source: TriageSource = .session, reply: String? = replyText, ref: String = "session:1",
  decisions: [PendingDecision] = []
) -> SessionSummary {
  var s = sessionWithNote()
  s.state = .needsYou
  s.lastReply = reply
  s.triage = TriageItem(
    title: "Pick a limit", kind: .decision, summary: "It counts retries.", decisions: decisions, source: source,
    ref: ref)
  return s
}

private let readSteps = [
  TranscriptStep(kind: .text, text: stepText), TranscriptStep(kind: .tool, tool: "Bash", summary: "ls db", id: "c1"),
]

private func context(
  _ ref: String, anchor: ItemContext.Anchor = .reply, more: Bool = false, steps: [TranscriptStep] = readSteps
) -> ItemContext {
  ItemContext(session: "s1", ref: ref, anchor: anchor, anchored: anchor != .unanchored, more: more, steps: steps)
}

/// A pane over whose card the reply shows, or beside it, with each stored value of the brief's setting.
struct ReplyPanelPlace: Sendable, CustomTestStringConvertible {
  let wide: Bool
  let stored: Bool?

  static let all = [false, true].flatMap { wide in
    [nil, false, true].map { ReplyPanelPlace(wide: wide, stored: $0) }
  }
  var settings: [String: Bool] { stored.map { ["inboxSidePanel": $0] } ?? [:] }
  /// Whether the brief shows while the reply doesn't.
  var showsBrief: Bool { wide && stored == true }
  var testDescription: String { "\(wide ? "beside" : "over"), setting \(stored.map(String.init) ?? "none")" }
}

@MainActor
private func withReply(
  _ place: ReplyPanelPlace, session: SessionSummary = replySession(), _ body: (Stage) async throws -> Void
) async throws {
  try await withStage(.inboxCard, wide: place.wide, session: session, stored: place.settings, body)
}

/// How the user closes the reply.
enum ReplyClosing: CaseIterable, Sendable {
  case closeButton, escape, sidePanelButton
}

// MARK: - The link

@MainActor
@Suite struct ReplyPanelLink {
  /// The link says whether it leads to a reply that the card offers.
  @Test(
    arguments: [
      (.session, replyText, true), (.session, nil, false), (.session, " \n", false),
      // A short reply shows in the summary's place.
      (.summary, replyText, false), (.fallback, replyText, false),
      (.summary, longReply, true),
      (.rule, replyText, false), (.report, replyText, false), (.card, replyText, false),
    ] as [(TriageSource, String?, Bool)])
  func oneLinkNamesWhatItOpens(_ source: TriageSource, _ reply: String?, _ opensReply: Bool) {
    let card = InboxCard(replySession(source, reply: reply))
    let links = ReplyNames.links.filter { !card.elements.buttons($0).isEmpty }

    #expect(links == [opensReply ? ReplyNames.replyLink : ReplyNames.stepsLink])
    for old in ["Read full reply", "Details", "More from the reply"] { #expect(!card.shows(old), "\(old)") }
  }

  /// A session that has no reply and ran no claude. Only the panel shows a PR's late read and the recent events.
  private func quiet(_ kind: String, lateRead: Bool = false) -> SessionSummary {
    var s = replySession(reply: nil)
    if kind == "docket row" { s.cwd = "" } else { s.followup = Followup(prompt: "p") }
    s.pr?.lateRead = lateRead ? 1 : nil
    return s
  }

  /// The setting is in the stage's own store, so the test process's defaults don't decide the link.
  @Test(arguments: ["docket row", "unstarted follow-up"], [false, true])
  func aSessionWithNothingForThePanelHasNoLink(_ kind: String, recentEvents: Bool) async throws {
    let settings = [CardDetails.recentEventsKey: recentEvents]
    try await withStage(.inboxCard, session: quiet(kind), stored: settings) { stage in
      await stage.rest()

      #expect(stage.elements.contains { $0.shows("It counts retries.") })
      let links = ReplyNames.links.filter { !stage.elements.buttons($0).isEmpty }
      #expect(links == (recentEvents ? [ReplyNames.stepsLink] : []))
    }
  }

  @Test(
    arguments: ["docket row", "unstarted follow-up"],
    [(false, false), (true, false), (false, true), (true, true)])
  func theLinkShowsWheneverThePanelCanHoldAPart(_ kind: String, _ holds: (lateRead: Bool, events: Bool)) throws {
    let s = quiet(kind, lateRead: holds.lateRead)
    try #require((s.pr?.lateRead != nil) == holds.lateRead)
    let shows = { DecisionCard.hasReplyPanel($0, session: $1, showsRecentEvents: holds.events) }

    #expect(shows(.none, s) == (holds.lateRead || holds.events))
    #expect(shows(.collapsed, s))
    #expect(shows(.none, replySession(reply: nil)))
  }

  /// The link of a session that ran no claude opens what only the panel shows.
  @Test(arguments: ["docket row", "unstarted follow-up"], [ReplyPart.pullRequest, .recentEvents])
  func aSessionWithoutClaudeOpensThePanelsOwnParts(_ kind: String, _ part: ReplyPart) async throws {
    let s = quiet(kind, lateRead: part == .pullRequest)
    let settings = part == .recentEvents ? ["showsRecentEvents": true] : [:]
    try await withStage(.inboxCard, session: s, stored: settings) { stage in
      stage.model.recentEvents["s1"] = [Event(session: "s1", t: 1, kind: "coupon_event")]
      try await stage.press(ReplyNames.stepsLink)
      let shows = part == .pullRequest ? try #require(s.pr?.lateReadText()) : "coupon_event"
      await settle { stage.elements.contains { $0.shows(shows) } }

      #expect(stage.openReply == "s1")
      #expect(stage.elements.contains { $0.shows(shows) })
    }
  }

  @Test(arguments: [false, true])
  func theLinkOpensTheReplyAndLeavesTheCardInView(wide: Bool) async throws {
    try await withReply(ReplyPanelPlace(wide: wide, stored: nil)) { stage in
      await stage.rest()
      #expect(!stage.showsReply())

      try await stage.openReplyFromTheCard()

      #expect(stage.openReply == "s1")
      #expect(!stage.elements.reading(ReplyNames.replyHeading).isEmpty)
      #expect(!stage.elements.reading("It counts retries.").isEmpty)
    }
  }

  /// The reply takes the place of the brief, the waits, and the notes.
  @Test(arguments: ReplyPanelPlace.all)
  func thePanelShowsTheReplyAlone(_ place: ReplyPanelPlace) async throws {
    try await withReply(place) { stage in
      try await stage.openReplyFromTheCard()

      #expect(!stage.showsPanel)
    }
  }

  @Test func anotherSessionsReplyDoesNotShowHere() async throws {
    try await withReply(ReplyPanelPlace(wide: false, stored: nil)) { stage in
      ReplyNames.open("s2", in: stage.model)
      await stage.rest()

      #expect(!stage.showsReply())
    }
  }
}

// MARK: - Risk 4: the stored setting, and how the reply closes

@MainActor
@Suite struct ReplyPanelClosing {
  @Test(arguments: ReplyPanelPlace.all, ReplyClosing.allCases)
  func opensAndClosesWithoutChangingTheSetting(_ place: ReplyPanelPlace, _ closing: ReplyClosing) async throws {
    try await withReply(place) { stage in
      try await stage.openReplyFromTheCard()
      #expect(stage.storedSetting == place.stored)

      switch closing {
      case .closeButton: try await stage.press(ReplyNames.close)
      case .escape: try stage.sendEscape()
      case .sidePanelButton: #expect(try #require(stage.button).press())
      }
      await stage.waitFor(reply: false)

      #expect(stage.openReply == nil)
      #expect(stage.model.openSidePanel == nil)
      #expect(stage.storedSetting == place.stored)
      await settle { stage.showsPanel == place.showsBrief }
      #expect(stage.showsPanel == place.showsBrief)
    }
  }

  /// The app's window gets wider and narrower than 1400 pt while the reply is open.
  @Test(arguments: ReplyPanelPlace.all)
  func staysOpenWhenTheWindowCrosses1400Points(_ place: ReplyPanelPlace) async throws {
    try await withReply(place) { stage in
      try await stage.openReplyFromTheCard()

      for wide in [!place.wide, place.wide] {
        stage.setWide(wide)
        await stage.rest()

        #expect(stage.showsReply())
        #expect(stage.openReply == "s1")
        #expect(stage.model.openSidePanel == nil)
        #expect(stage.storedSetting == place.stored)
      }
    }
  }

  /// j, k, and a click on another row select another item.
  @Test(arguments: [false, true], ["s2", nil] as [String?])
  func closesWhenTheSelectionChanges(wide: Bool, _ next: String?) async throws {
    try await withReply(ReplyPanelPlace(wide: wide, stored: nil)) { stage in
      try await stage.openReplyFromTheCard()

      stage.show(next.map { sessionWithNote($0) })
      await settle { stage.openReply == nil }
      #expect(stage.openReply == nil)

      stage.show(replySession())
      await stage.rest()
      #expect(!stage.showsReply())
    }
  }

  @Test(arguments: [false, true])
  func closesWhenTheCardGivesWayToTheTerminals(wide: Bool) async throws {
    try await withReply(ReplyPanelPlace(wide: wide, stored: nil)) { stage in
      try await stage.openReplyFromTheCard()

      stage.model.showingTerminal = true
      await settle { stage.openReply == nil }
      #expect(stage.openReply == nil)

      stage.model.showingTerminal = false
      await stage.rest()
      #expect(!stage.showsReply())
    }
  }

  @Test(arguments: [false, true])
  func closesWhenTheItemGoesAway(wide: Bool) async throws {
    try await withReply(ReplyPanelPlace(wide: wide, stored: nil)) { stage in
      try await stage.openReplyFromTheCard()

      var s = replySession()
      s.state = .working
      s.triage = nil
      stage.refresh(s)
      await settle { stage.openReply == nil }

      #expect(stage.openReply == nil)
    }
  }

  @Test(arguments: [false, true])
  func showsTheNextItemsReplyAndStepsOfTheSameSession(wide: Bool) async throws {
    try await withReply(ReplyPanelPlace(wide: wide, stored: nil)) { stage in
      stage.model.itemContexts["s1"] = context("session:1")
      try await stage.openReplyFromTheCard()
      #expect(stage.elements.contains { $0.shows(stepText) })

      stage.refresh(replySession(reply: "The second reply.", ref: "session:2"))
      await settle { stage.showsReply("The second reply.") }

      #expect(stage.openReply == "s1")
      #expect(stage.showsReply("The second reply."))
      #expect(!stage.showsReply())
      // The steps that are loaded belong to the item before.
      #expect(!stage.elements.contains { $0.shows(stepText) })

      stage.model.itemContexts["s1"] = context(
        "session:2", steps: [TranscriptStep(kind: .text, text: "I added a limit.")])
      await settle { stage.elements.contains { $0.shows("I added a limit.") } }
      #expect(stage.elements.contains { $0.shows("I added a limit.") })
    }
  }
}

// MARK: - Risk 4: Escape and the keyboard focus

/// What has the keyboard focus when the user presses Escape.
enum ReplyEscapeFrom: CaseIterable, Sendable {
  case messageField, askField, list, panel
}

@MainActor
@Suite struct ReplyPanelEscape {
  private func list() -> [PendingDecision] { [1, 2, 3].map(yesNoDecision) }

  /// The first press closes only the reply, and the field keeps its text. The key monitor leaves the next press to
  /// AppKit. A hidden window gives no key to a field, so the `card` check of `bin/test-gui` presses Escape twice with
  /// the question field open and checks that the second press closes the field.
  @Test(arguments: [false, true], ReplyEscapeFrom.allCases)
  func onePressClosesOnlyTheReply(wide: Bool, _ from: ReplyEscapeFrom) async throws {
    try await withReply(ReplyPanelPlace(wide: wide, stored: nil), session: replySession(decisions: list())) { stage in
      var typed: NSTextField?
      if from == .askField { try await stage.press(ReplyNames.askButton) }
      try await stage.openReplyFromTheCard()
      switch from {
      case .messageField: typed = try stage.field(ReplyNames.messageField)
      case .askField: typed = try stage.field(ReplyNames.askField)
      case .list: try #require(stage.window.makeFirstResponder(stage.probe))
      case .panel: try stage.focusInsidePanel()
      }
      if let typed {
        try #require(stage.window.makeFirstResponder(typed))
        try #require(typed.currentEditor()).insertText("why")
      }

      // No `await` is between the presses, because every window shares the record of the last press.
      #expect(SidePanelKeys.closesPanel(try escape(in: stage.window)))
      #expect(stage.openReply == nil)
      #expect(!SidePanelKeys.closesPanel(try escape(in: stage.window)))

      await stage.waitFor(reply: false)
      if let typed { #expect(typed.stringValue == "why") }
    }
  }

  @Test(arguments: [false, true])
  func theRepeatsOfThePressThatClosedTheReplyStayFromTheContent(wide: Bool) async throws {
    try await withReply(ReplyPanelPlace(wide: wide, stored: nil)) { stage in
      try await stage.openReplyFromTheCard()
      try #require(stage.window.makeFirstResponder(stage.probe))

      #expect(SidePanelKeys.closesPanel(try escape(in: stage.window)))
      #expect(SidePanelKeys.closesPanel(try escape(isRepeat: true, in: stage.window)))
      #expect(!SidePanelKeys.closesPanel(try escape(in: stage.window)))
    }
  }

  @Test(arguments: [false, true])
  func isLeftToAnInputMethodThatComposes(wide: Bool) async throws {
    try await withReply(ReplyPanelPlace(wide: wide, stored: nil)) { stage in
      try await stage.openReplyFromTheCard()
      let field = NSTextView(frame: NSRect(x: 500, y: 500, width: 100, height: 60))
      stage.window.contentView?.addSubview(field)
      try #require(stage.window.makeFirstResponder(field))
      field.setMarkedText(
        "に", selectedRange: NSRange(location: 1, length: 0),
        replacementRange: NSRange(location: NSNotFound, length: 0))
      try #require(field.hasMarkedText())

      #expect(!SidePanelKeys.closesPanel(try escape(in: stage.window)))
      #expect(stage.openReply == "s1")
    }
  }

  /// The brief beside the content leaves Escape alone once the reply is closed.
  @Test func theBriefThatComesBackBesideTheContentLeavesEscapeAlone() async throws {
    try await withReply(ReplyPanelPlace(wide: true, stored: true)) { stage in
      try await stage.openReplyFromTheCard()
      stage.model.closeSidePanel()
      await stage.waitFor(panel: true)
      try #require(stage.window.makeFirstResponder(stage.probe))

      #expect(!SidePanelKeys.closesPanel(try escape(in: stage.window)))
      #expect(stage.showsPanel)
    }
  }

  @Test(arguments: [false, true], [ReplyClosing.closeButton, .escape])
  func theListGetsTheFocusOnlyWhenThePanelHadIt(wide: Bool, _ closing: ReplyClosing) async throws {
    for inside in [true, false] {
      try await withReply(ReplyPanelPlace(wide: wide, stored: nil)) { stage in
        try await stage.openReplyFromTheCard()
        let requests = stage.model.listFocusRequests
        if inside {
          try stage.focusInsidePanel()
        } else {
          try #require(stage.window.makeFirstResponder(stage.probe))
        }

        if closing == .closeButton {
          try await stage.press(ReplyNames.close)
        } else {
          NSApp.sendEvent(try escape(in: stage.window))
        }
        await stage.waitFor(reply: false)
        await stage.rest()

        #expect(stage.model.listFocusRequests == requests + (inside ? 1 : 0))
        if !inside { #expect(stage.window.firstResponder === stage.probe) }
      }
    }
  }
}

// MARK: - The panel's width and placement

@MainActor
private final class SeenPlacement {
  var value = SidePanel.Placement.over
}

@MainActor
@Suite struct ReplyPanelWidth {
  @Test func overTheCardItIsAtTheTrailingEdgeAndAtMost480PointsWide() async throws {
    try await withReply(ReplyPanelPlace(wide: false, stored: nil)) { stage in
      try await stage.openReplyFromTheCard()
      let (reply, pane) = (try stage.panelFrame(ReplyNames.identifier), try stage.paneFrame())

      #expect(reply.width <= 480)
      // The brief is at most 320 pt wide.
      #expect(reply.width > SidePanel.widthOver)
      #expect(abs(reply.maxX - pane.maxX) <= 1)
    }
  }

  /// The content needs 340 pt. The reply never moves the panel, so each width keeps the placement of the brief.
  @Test(
    arguments: [(579, nil), (580, 240), (600, 260), (700, 360), (900, 360)] as [(width: CGFloat, panel: CGFloat?)],
    [false, true])
  func besideTheCardItTakesUpTo360PointsThatTheContentDoesNotNeed(
    _ row: (width: CGFloat, panel: CGFloat?), stored: Bool
  ) throws {
    func content(replyOpen: Bool) throws -> (width: CGFloat, placement: SidePanel.Placement) {
      let model = appliedModel([replySession()])
      if replyOpen { ReplyNames.open("s1", in: model) }
      let placement = SeenPlacement()
      let hosted = HostedView(
        SidePanelSplit(
          session: replySession(), showsBeside: stored,
          placement: Binding(get: { placement.value }, set: { placement.value = $0 }), contentMinWidth: { _ in 340 },
          focusContent: {},
          reply: ReplyPanel(ref: "session:1", .init(presentation: .collapsed, text: replyText))
        ) { _, _ in
          Color.clear.frame(maxWidth: .infinity, maxHeight: .infinity).accessibilityElement()
            .accessibilityLabel("content")
        }
        .frame(width: row.width, height: 600)
        .environment(\.isWideWindow, true)
        .environmentObject(model))
      return (try #require(hosted.elements.reading("content").first?.frame).width, placement.value)
    }

    let (closed, open) = (try content(replyOpen: false), try content(replyOpen: true))

    #expect(open.width == row.width - (row.panel ?? 0))
    #expect(open.placement == closed.placement)
  }
}

// MARK: - What the panel holds

/// What the reply panel holds.
enum ReplyPart: CaseIterable, Sendable {
  case transcript, latestSteps, lastReply, pullRequest, recentEvents
}

private let everySource: [TriageSource] = [.card, .session, .rule, .summary, .fallback, .report]

/// A reply that is too long to take the place of an item's summary on the card.
private let longReply = String(repeating: "a", count: Triage.wholeReplyCharacters + 1)

@MainActor
@Suite struct ReplyPanelContent {
  private func fill(_ s: inout SessionSummary) {
    s.pr?.lateRead = 1
    s.waits = [waitFixture("w1", note: "Ask the coupon team")]
  }

  @Test(arguments: everySource, ReplyPart.allCases)
  func everyPartHasItsPlaceForEverySource(_ source: TriageSource, _ part: ReplyPart) async throws {
    var s = replySession(source, reply: longReply)
    fill(&s)
    let settings = part == .recentEvents ? ["showsRecentEvents": true] : [:]
    try await withStage(.inboxCard, session: s, stored: settings) { stage in
      switch part {
      case .transcript: stage.model.itemContexts["s1"] = context("session:1")
      case .latestSteps: stage.model.itemContexts["s1"] = context("session:1", anchor: .unanchored)
      case .recentEvents: stage.model.recentEvents["s1"] = [Event(session: "s1", t: 1, kind: "coupon_event")]
      case .lastReply, .pullRequest: break
      }
      ReplyNames.open("s1", in: stage.model)
      await stage.rest()
      let shown = stage.elements

      switch part {
      case .transcript:
        #expect(shown.contains { $0.shows(stepText) })
        #expect(!shown.buttons("Open in transcript").isEmpty)
      case .latestSteps:
        #expect(shown.contains { $0.shows("Latest steps in the conversation") })
        // The group starts open when the panel has no reply to start with.
        let leadsWithReply = [TriageSource.session, .summary, .fallback].contains(source)
        #expect(shown.contains { $0.shows(stepText) } == !leadsWithReply)
      case .lastReply: #expect(!shown.reading(longReply).isEmpty)
      case .pullRequest:
        let late = try #require(s.pr?.lateReadText())
        #expect(shown.contains { $0.shows(late) })
      case .recentEvents: #expect(shown.contains { $0.shows("coupon_event") })
      }
    }
  }

  /// The waits don't move to the reply panel, because the side panel's own section has more of them.
  @Test(arguments: everySource)
  func theWaitsStayInTheSidePanel(_ source: TriageSource) async throws {
    var s = replySession(source)
    fill(&s)
    #expect(SidePanel(s).sections.contains(.waits))

    try await withReply(ReplyPanelPlace(wide: false, stored: nil), session: s) { stage in
      ReplyNames.open("s1", in: stage.model)
      await stage.rest()

      #expect(!stage.elements.contains { $0.shows("Ask the coupon team") })
    }
  }

  @Test(arguments: [TriageSource.session, .summary, .fallback])
  func theReplyComesBeforeItsSteps(_ source: TriageSource) async throws {
    let session = replySession(source, reply: longReply)
    try await withReply(ReplyPanelPlace(wide: false, stored: nil), session: session) { stage in
      stage.model.itemContexts["s1"] = context("session:1")
      ReplyNames.open("s1", in: stage.model)
      await stage.rest()
      let reply = try #require(stage.elements.reading(longReply).first?.frame)
      let step = try #require(stage.elements.first { $0.shows(stepText) }?.frame)

      #expect(reply.minY >= step.maxY)
    }
  }

  /// A held card's last reply belongs to the turn before. It shows only when the steps don't.
  @Test func aHeldCardStartsWithItsSteps() async throws {
    let session = replySession(.card, reply: longReply)
    try await withReply(ReplyPanelPlace(wide: false, stored: nil), session: session) { stage in
      stage.model.itemContexts["s1"] = context("session:1")
      ReplyNames.open("s1", in: stage.model)
      await stage.rest()

      #expect(stage.elements.contains { $0.shows(stepText) })
      #expect(stage.elements.reading(longReply).isEmpty)
    }
  }

  @Test func theStepsLeaveOutTheReplyAboveThem() async throws {
    try await withReply(ReplyPanelPlace(wide: false, stored: nil)) { stage in
      stage.model.itemContexts["s1"] = context(
        "session:1", steps: readSteps + [TranscriptStep(kind: .text, text: replyText)])
      try await stage.openReplyFromTheCard()

      #expect(stage.elements.contains { $0.shows(stepText) })
      // The step's own element would be a second one.
      #expect(stage.elements.reading(replyText).count == 1)
    }
  }

  @Test(arguments: [nil, "", " \n"] as [String?])
  func aSessionWithoutAReplyOrStepsSaysSo(_ reply: String?) async throws {
    try await withReply(ReplyPanelPlace(wide: false, stored: nil), session: replySession(reply: reply)) { stage in
      ReplyNames.open("s1", in: stage.model)
      await settle { !stage.elements.reading(ReplyNames.nothing).isEmpty }

      #expect(!stage.elements.reading(ReplyNames.nothing).isEmpty)
    }
  }

  @Test func theStepsLoadOnOpenForEachNewItemAndOnShowMore() async throws {
    try await withReply(ReplyPanelPlace(wide: false, stored: nil)) { stage in
      let sent = SentRequests()
      stage.model.send = { op, args in
        sent.append(op, args)
        throw Refusal(description: "offline")
      }
      func loads() -> [JSON?] { sent.value.filter { $0.op == "item-context" }.map { $0.args["steps"] } }
      await stage.rest()
      #expect(loads().isEmpty)

      try await stage.openReplyFromTheCard()
      await settle { loads().count == 1 }
      #expect(loads() == [5])

      stage.refresh(replySession(ref: "session:2"))
      await settle { loads().count == 2 }
      #expect(loads() == [5, 5])

      stage.model.itemContexts["s1"] = context("session:2", more: true)
      try await stage.press("Show more")
      await settle { loads().count == 3 }
      #expect(loads() == [5, 5, 15])
    }
  }
}
