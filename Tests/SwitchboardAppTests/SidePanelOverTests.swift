import AppKit
import SwiftUI
import SwitchboardCore
import Testing

@testable import SwitchboardApp

// MARK: - Fixtures

/// A work session whose panel has no section. Its merged PR has no brief, so nothing says that a brief is missing.
/// Its worktree is gone, because a hosted `SessionView` of a session with terminals asks the user's running sbd to
/// open it.
private func emptySession(_ id: String = "s1") -> SessionSummary {
  var s = notedSession([], id: id)
  s.pr = PRSummary(
    PullRequest(id: "PR_42", number: 42, url: "https://github.com/acme/shop/pull/42", repo: "acme/shop", state: .merged)
  )
  s.cleanup = CleanupStatus(state: .removed)
  return s
}

private func sessionWithNote(_ id: String = "s1") -> SessionSummary {
  var s = emptySession(id)
  s.notes = [noteFixture("n1", "Ask about the coupon table")]
  return s
}

extension SidePanel.Section {
  /// What the section's header says for the content that `fill` adds.
  var header: String { ListSectionHeader.spoken(title: rawValue, count: self == .brief ? 0 : 1) }

  func fill(_ s: inout SessionSummary) {
    switch self {
    case .brief: s.goal = "Stop expired coupons."
    case .waits: s.waits = [waitFixture("w1")]
    case .schedules: s.schedules = [scheduleFixture("r1")]
    case .notes: s.notes = [noteFixture("n1", "Ask about the coupon table")]
    case .artifacts: s.artifacts = [artifactFixture("a")]
    case .links: s.links = [ExternalLink(id: "l1", title: "RFC", url: "https://example.com/rfc", by: .you, t: 1)]
    }
  }

  static func shown(in elements: [HostedElement]) -> [String] {
    elements.map(\.label).filter { label in
      allCases.contains { label == $0.rawValue || label.hasPrefix($0.rawValue + ", ") }
    }
  }
}

// MARK: - Placement

@Suite struct SidePanelPlacement {
  @Test func theWideWindowStartsAt1400Points() {
    #expect(SidePanel.besideWindowWidth == 1400)
  }

  /// `spare` is the room that is left after the content's minimum and the panel's 240 pt.
  @Test(
    arguments: [
      (true, 0, .beside), (true, 500, .beside), (true, -1, .over),
      (false, 0, .over), (false, 500, .over), (false, -1, .over),
    ] as [(wide: Bool, spare: CGFloat, placement: SidePanel.Placement)],
    [0, 320, 520] as [CGFloat])
  func isBesideOnlyInAWideWindowWithRoomForBoth(
    _ row: (wide: Bool, spare: CGFloat, placement: SidePanel.Placement), _ content: CGFloat
  ) {
    #expect(
      SidePanel.placement(wideWindow: row.wide, width: content + 240 + row.spare, beside: content) == row.placement)
  }
}

// MARK: - Sections

@MainActor
@Suite struct SidePanelSections {
  private func hosted(_ session: SessionSummary) -> HostedView {
    HostedView(
      SidePanelView(session: session).environmentObject(offlineModel()).frame(height: 600)
        .accessibilityElement(children: .contain).accessibilityLabel("panel"))
  }

  private func elements(_ session: SessionSummary) -> [HostedElement] { hosted(session).elements }

  @Test(arguments: SidePanel.Section.allCases)
  func aSectionWithContentShowsAlone(_ section: SidePanel.Section) {
    var session = emptySession()
    section.fill(&session)

    #expect(SidePanel(session).sections == [section])
    #expect(SidePanel.Section.shown(in: elements(session)) == [section.header])
  }

  @Test func everySectionShowsWhenEachHasContent() {
    var session = emptySession()
    for section in SidePanel.Section.allCases { section.fill(&session) }

    #expect(
      SidePanel.Section.shown(in: elements(session)) == [
        "Brief", "Waits, 1", "Schedules, 1", "Notes, 1", "Artifacts, 1", "Links, 1",
      ])
  }

  /// A removed artifact still shows as a row.
  @Test func aRemovedArtifactKeepsItsSection() {
    var session = emptySession()
    session.artifacts = [artifactFixture("a", removed: 5)]

    #expect(SidePanel(session).sections == [.artifacts])
    #expect(SidePanel.Section.shown(in: elements(session)) == ["Artifacts"])
  }

  /// The caption comes after the last of the two sections that it speaks of.
  @Test(arguments: [(true, false), (false, true), (true, true)])
  func aSessionMarkedDoneShowsTheCaptionOnce(_ waits: Bool, _ schedules: Bool) {
    var session = waitingSession([], markedDone: true)
    if waits { SidePanel.Section.waits.fill(&session) }
    if schedules { SidePanel.Section.schedules.fill(&session) }

    #expect(hosted(session).staticTexts(SidePanelDoneCaption.text).count == 1)
  }

  @Test func aPanelWithoutASectionShowsOneLine() {
    let shown = elements(emptySession())

    #expect(SidePanel(emptySession()).sections.isEmpty)
    #expect(SidePanel.Section.shown(in: shown).isEmpty)
    #expect(shown.filter { $0.role == "AXStaticText" }.count == 1)
  }
}

// MARK: - The brief

@MainActor
@Suite struct SidePanelBriefOrder {
  private let goal = "Stop old coupons."
  private let note = "The PR changed since the brief."
  private let texts = ["Totals change.", "Revert the PR.", "The checkout.", "Refunds."]

  private func section() throws -> PRBriefSection {
    let brief: JSON = [
      "goal": .string(goal), "touches": "The checkout.",
      "breaks": [["what": "Totals change.", "source": "description"]],
      "undo": "Revert the PR.", "unchecked": ["Refunds."], "diffRead": true, "outOfDate": true,
    ]
    var session = emptySession()
    session.prBrief = Box(try JSONCoding.convert(brief, to: PRBriefSummary.self))
    return SidePanel(session).brief
  }

  /// The frame of each text of the brief as the panel draws it. Every text fits on one line.
  private func frames() throws -> (goal: CGRect, note: CGRect, rest: [CGRect]) {
    let hosted = HostedView(PRBriefSectionView(brief: try section()).frame(width: 320))
    func frame(_ text: String) throws -> CGRect {
      try #require(hosted.staticTexts(text).first?.frame, "\(text) does not show")
    }
    return (try frame(goal), try frame(note), try texts.map(frame))
  }

  @Test func theRisksComeRightAfterTheGoal() throws {
    #expect(try section().rows.map(\.heading) == ["Goal", "Could break", "Undo", "Touches", "Not checked"])
  }

  @Test func theNotesShowBetweenTheGoalAndTheRisks() throws {
    let shown = try frames()
    // The accessibility frames are in screen coordinates, where a lower line has a smaller y.
    let topDown = ([shown.goal, shown.note] + shown.rest).map(\.midY)

    #expect(topDown == topDown.sorted(by: >))
  }

  @Test func theGoalIsTheLargestText() throws {
    let shown = try frames()

    #expect(abs(shown.goal.width - idealWidth(Text(verbatim: goal).font(TypeScale.goal.font))) < 1)
    for other in [shown.note] + shown.rest { #expect(shown.goal.height > other.height) }
  }
}

// MARK: - The panel in a session's view and in the Inbox

/// Each view that has the Side Panel button.
enum SidePanelPlace: CaseIterable, Sendable {
  case session, inboxCard, inboxTerminal

  var key: String { self == .session ? "sessionSidePanel" : "inboxSidePanel" }
  var otherKey: String { self == .session ? "inboxSidePanel" : "sessionSidePanel" }
  /// The views whose content is the terminals, or the text that stands in for them.
  static let terminals: [SidePanelPlace] = [.session, .inboxTerminal]
}

/// What the window shows: a session's view, or another place when `session` is nil.
@MainActor
private final class Shown: ObservableObject {
  @Published var session: SessionSummary?
  @Published var wide: Bool

  init(_ session: SessionSummary, wide: Bool) {
    self.session = session
    self.wide = wide
  }
}

private struct StageView: View {
  @ObservedObject var shown: Shown
  let place: SidePanelPlace

  var body: some View {
    Group {
      if let session = shown.session {
        // The app gives both views this identity.
        if place == .session {
          SessionView(session: session).id(session.id)
        } else {
          TriageDetail(session: session).id(session.id)
        }
      } else {
        Text("Another view")
      }
    }
    .environment(\.isWideWindow, shown.wide)
    .frame(width: Stage.size.width, height: Stage.size.height)
    .accessibilityElement(children: .contain)
    .accessibilityLabel("pane")
  }
}

/// A view that takes the keyboard focus and is not a terminal.
private final class FocusProbe: NSView {
  override var acceptsFirstResponder: Bool { true }
}

/// A view with the panel in a window that is never shown, beside a focus probe and a terminal that runs nothing.
@MainActor
private final class Stage {
  static let size = CGSize(width: 800, height: 500)

  let model: BoardModel
  let defaults: UserDefaults
  let window: NSWindow
  let probe = FocusProbe(frame: NSRect(x: 0, y: 500, width: 100, height: 60))
  let terminal = PaddedTerminalView(frame: NSRect(x: 100, y: 500, width: 400, height: 60))
  private let place: SidePanelPlace
  private let shown: Shown
  private let host: NSView
  private let suite: String

  init(_ place: SidePanelPlace, wide: Bool, session: SessionSummary, stored: [String: Bool]) throws {
    HostedView.accessibilityOn
    self.place = place
    suite = "SidePanelOverTests.\(UUID().uuidString)"
    defaults = try #require(UserDefaults(suiteName: suite))
    for (key, value) in stored { defaults.set(value, forKey: key) }
    model = appliedModel([session, sessionWithNote("s2")])
    model.showingTerminal = place == .inboxTerminal
    shown = Shown(session, wide: wide)
    let hosting = NSHostingView(
      rootView: StageView(shown: shown, place: place).environmentObject(model).inlineLinks(model)
        .defaultAppStorage(defaults))
    // The session view's button is a toolbar item.
    hosting.sceneBridgingOptions = .toolbars
    hosting.frame = NSRect(origin: .zero, size: Self.size)
    host = hosting
    window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 800, height: 560), styleMask: [.titled], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    let content = NSView(frame: NSRect(x: 0, y: 0, width: 800, height: 560))
    for view in [host, probe, terminal] { content.addSubview(view) }
    window.contentView = content
    show(session)
    host.layoutSubtreeIfNeeded()
  }

  func close() {
    window.contentView = nil
    window.close()
    defaults.removePersistentDomain(forName: suite)
  }

  func show(_ session: SessionSummary?) {
    if place == .session { model.selection = session?.id } else { model.inboxFocus = session?.id }
    shown.session = session
  }

  func setWide(_ wide: Bool) { shown.wide = wide }

  // MARK: What shows

  var elements: [HostedElement] {
    host.layoutSubtreeIfNeeded()
    return HostedView.elements(under: host)
  }

  /// The fixtures give the session one note, whose header shows only in the panel.
  var showsPanel: Bool { elements.contains { $0.label == SidePanel.Section.notes.header } }

  func panelFrame() throws -> CGRect {
    let frames = elements.filter {
      $0.object.responds(to: NSSelectorFromString("accessibilityIdentifier"))
        && $0.object.value(forKey: "accessibilityIdentifier") as? String == "session-side-panel"
    }.compactMap(\.frame)
    return try #require(frames.dropFirst().reduce(frames.first) { $0?.union($1) })
  }

  func paneFrame() throws -> CGRect { try #require(elements.first { $0.label == "pane" }?.frame) }

  /// The text that stands in for the terminals is in the middle of their area, so it moves when that area's width
  /// changes.
  func contentFrame(_ session: SessionSummary) throws -> CGRect {
    let message = GoneWorktreeView.message(session)
    return try #require(
      elements.first {
        $0.role == "AXStaticText" && ($0.object.value(forKey: "accessibilityValue") as? String) == message
      }?.frame)
  }

  /// The Side Panel button, in the view or in the window's toolbar.
  var button: HostedElement? {
    let items = (window.toolbar?.items ?? []).flatMap { ($0 as? NSToolbarItemGroup)?.subitems ?? [$0] }
    let inToolbar = items.compactMap(\.view).flatMap { HostedView.elements(under: $0) }
    return (elements + inToolbar).first {
      $0.label.contains("Side Panel") || $0.label.hasSuffix("Brief, Waits, and Notes")
    }
  }

  // MARK: Actions

  func waitFor(panel: Bool) async {
    await settle { showsPanel == panel }
    #expect(showsPanel == panel)
  }

  /// Gives a wrong change time to show.
  func rest() async {
    for _ in 0..<5 {
      host.layoutSubtreeIfNeeded()
      try? await Task.sleep(for: .milliseconds(20))
    }
  }

  func openOver() async throws {
    model.openSidePanel = "s1"
    await waitFor(panel: true)
    try #require(window.contentView?.firstDescendant(SidePanelKeys.self) != nil)
  }

  /// The "Add a note" field of the panel that shows, beside the content or over it.
  func noteField() throws -> NSTextField {
    host.layoutSubtreeIfNeeded()
    return try #require(
      host.firstDescendant(NSTextField.self, where: { $0.isEditable && $0.placeholderString == "Add a note" }))
  }

  func todoCheckbox() throws -> HostedElement {
    try #require(elements.first { $0.role == "AXCheckBox" && $0.label == "To-do" })
  }

  func todoIsChecked() throws -> Bool {
    (try todoCheckbox().object.value(forKey: "accessibilityValue") as? NSNumber)?.boolValue == true
  }

  /// Waits longer than the panel's slide takes, so a view that closed is gone.
  func restAfterClose() async {
    try? await Task.sleep(for: .milliseconds(400))
    host.layoutSubtreeIfNeeded()
  }

  /// Gives the keyboard focus to a view inside the panel that is over the content. SwiftUI's text fields share one
  /// field editor, so the note field would lose the focus at an `await` to a test that focuses a field in its own
  /// window.
  func focusInsidePanel() throws {
    let panel = try #require(window.contentView?.firstDescendant(SidePanelKeys.self)?.enclosingScrollView)
    let inside = FocusProbe(frame: NSRect(x: 0, y: 0, width: 10, height: 10))
    panel.addSubview(inside)
    try #require(window.makeFirstResponder(inside))
  }

  /// Types `text` into the note field, as the keyboard does.
  func type(_ text: String) throws {
    let field = try noteField()
    try #require(window.makeFirstResponder(field))
    try #require(field.currentEditor()).insertText(text)
  }

  /// Sends Escape through the app, which runs the installed key monitors. It delivers no key to a window that never
  /// shows.
  func sendEscape(from view: NSView? = nil) throws {
    try #require(window.makeFirstResponder(view ?? probe))
    NSApp.sendEvent(try escape(in: window))
  }
}

@MainActor
private func escape(isRepeat: Bool = false, in window: NSWindow) throws -> NSEvent {
  try #require(NSEvent.key(.keyDown, "\u{1B}", code: TerminalWake.escapeCode, isRepeat: isRepeat, in: window))
}

@MainActor
private func withStage(
  _ place: SidePanelPlace, wide: Bool = false, session: SessionSummary = sessionWithNote(),
  stored: [String: Bool] = [:],
  _ body: (Stage) async throws -> Void
) async throws {
  let stage = try Stage(place, wide: wide, session: session, stored: stored)
  defer { stage.close() }
  try await body(stage)
}

@MainActor
@Suite struct SidePanelBeside {
  /// The other view's setting has the opposite value, so a view that reads the wrong key fails.
  @Test(
    arguments: [
      (.session, nil, true), (.session, true, true), (.session, false, false),
      (.inboxCard, nil, false), (.inboxCard, true, true), (.inboxCard, false, false),
      (.inboxTerminal, nil, false), (.inboxTerminal, true, true), (.inboxTerminal, false, false),
    ] as [(SidePanelPlace, Bool?, Bool)])
  func aWideWindowFollowsTheViewsOwnSetting(_ place: SidePanelPlace, _ stored: Bool?, _ shows: Bool) async throws {
    var settings = [place.otherKey: !shows]
    settings[place.key] = stored

    try await withStage(place, wide: true, stored: settings) { stage in
      await stage.rest()

      #expect(stage.showsPanel == shows)
      #expect(stage.model.openSidePanel == nil)
    }
  }
}

@MainActor
@Suite struct SidePanelOver {
  @Test(arguments: SidePanelPlace.allCases)
  func startsClosedAndStoresNothingWhenItOpens(_ place: SidePanelPlace) async throws {
    try await withStage(place, stored: [place.key: true]) { stage in
      await stage.rest()
      #expect(!stage.showsPanel)

      try await stage.openOver()

      #expect(stage.defaults.object(forKey: place.key) as? Bool == true)
      #expect(stage.defaults.object(forKey: place.otherKey) == nil)
    }
  }

  @Test func anotherSessionsOpenPanelDoesNotShowHere() async throws {
    try await withStage(.session) { stage in
      stage.model.openSidePanel = "s2"
      await stage.rest()

      #expect(!stage.showsPanel)
    }
  }

  @Test(arguments: SidePanelPlace.allCases)
  func liesAtTheTrailingEdgeAndIsAtMost320PointsWide(_ place: SidePanelPlace) async throws {
    try await withStage(place) { stage in
      try await stage.openOver()

      let panel = try stage.panelFrame()
      let pane = try stage.paneFrame()
      #expect(panel.width <= 320)
      #expect(abs(panel.maxX - pane.maxX) <= 1)
    }
  }

  @Test(arguments: SidePanelPlace.terminals)
  func openingAndClosingItLeavesTheTerminalsWidth(_ place: SidePanelPlace) async throws {
    let session = sessionWithNote()
    try await withStage(place, session: session) { stage in
      let before = try stage.contentFrame(session)

      try await stage.openOver()
      #expect(try stage.contentFrame(session) == before)

      stage.model.closeSidePanel()
      await stage.waitFor(panel: false)
      #expect(try stage.contentFrame(session) == before)
    }
  }

  /// The Inbox's detail can be narrower than the terminals with an open shell.
  @Test func thePanelShowsWholeOverContentThatIsCutOff() throws {
    let model = offlineModel()
    let session = sessionWithNote()
    model.openSidePanel = session.id
    let hosted = HostedView(
      SidePanelSplit(
        session: session, showsBeside: false, placement: .constant(.over), contentMinWidth: { _ in 520 },
        focusContent: {}, layoutMinWidth: 520
      ) { width, _ in
        Text("content").frame(width: width, alignment: .leading)
      }
      .frame(width: 400, height: 600)
      .overlay { Color.clear.accessibilityElement().accessibilityLabel("pane") }
      .environmentObject(model))
    let pane = try #require(hosted.elements.first { $0.label == "pane" }?.frame)
    let header = try #require(hosted.elements.first { $0.label == SidePanel.Section.notes.header }?.frame)
    let content = try #require(hosted.staticTexts("content").first?.frame)

    #expect(pane.width == 400)
    #expect(header.maxX <= pane.maxX)
    #expect(header.minX >= pane.maxX - SidePanel.widthOver)
    #expect(abs(content.minX - pane.minX) <= 1)
  }

  /// This shows that `contentFrame` sees a change of the terminals' width, which the test above depends on.
  @Test(arguments: SidePanelPlace.terminals)
  func thePanelBesideTheTerminalsTakesTheirWidth(_ place: SidePanelPlace) async throws {
    let session = sessionWithNote()
    try await withStage(place, session: session, stored: [place.key: true]) { stage in
      let narrow = try stage.contentFrame(session)

      stage.setWide(true)
      await stage.waitFor(panel: true)

      #expect(try stage.contentFrame(session).midX < narrow.midX - 50)
    }
  }

  @Test(arguments: SidePanelPlace.allCases, ["s2", nil] as [String?])
  func closesWhenTheUserLeavesTheSession(_ place: SidePanelPlace, _ next: String?) async throws {
    let session = sessionWithNote()
    try await withStage(place, session: session) { stage in
      try await stage.openOver()

      stage.show(next.map { sessionWithNote($0) })
      await settle { stage.elements.isEmpty == false && stage.model.openSidePanel == nil }
      #expect(stage.model.openSidePanel == nil)

      stage.show(session)
      await stage.rest()
      #expect(!stage.showsPanel)
    }
  }

  /// The setting hides the panel beside the content, so only the panel over the content could show after the window
  /// gets narrow again.
  @Test(arguments: SidePanelPlace.allCases)
  func closesWhenItGetsRoomBesideTheContent(_ place: SidePanelPlace) async throws {
    try await withStage(place, stored: [place.key: false]) { stage in
      try await stage.openOver()

      stage.setWide(true)
      await stage.waitFor(panel: false)
      #expect(stage.model.openSidePanel == nil)

      stage.setWide(false)
      await stage.rest()
      #expect(!stage.showsPanel)
    }
  }
}

@MainActor
@Suite struct SidePanelButton {
  @Test(arguments: SidePanelPlace.allCases, [false, true])
  func isNeverDisabled(_ place: SidePanelPlace, _ wide: Bool) async throws {
    try await withStage(place, wide: wide, session: emptySession()) { stage in
      await settle { stage.button != nil }

      let button = try #require(stage.button)
      #expect(button.isEnabled)
    }
  }

  @Test(arguments: SidePanelPlace.allCases)
  func opensAndClosesThePanelOverTheContentWithoutStoringIt(_ place: SidePanelPlace) async throws {
    try await withStage(place) { stage in
      await settle { stage.button != nil }

      for opens in [true, false] {
        try #require(stage.button).press()
        await stage.waitFor(panel: opens)
        #expect(stage.model.openSidePanel == (opens ? "s1" : nil))
      }

      #expect(stage.defaults.object(forKey: "sessionSidePanel") == nil)
      #expect(stage.defaults.object(forKey: "inboxSidePanel") == nil)
    }
  }

  @Test(arguments: SidePanelPlace.allCases)
  func storesOnlyTheViewsOwnSettingInAWideWindow(_ place: SidePanelPlace) async throws {
    try await withStage(place, wide: true) { stage in
      await settle { stage.button != nil }
      let before = stage.showsPanel

      try #require(stage.button).press()
      await stage.waitFor(panel: !before)

      #expect(stage.defaults.object(forKey: place.key) as? Bool == !before)
      #expect(stage.defaults.object(forKey: place.otherKey) == nil)
      #expect(stage.model.openSidePanel == nil)
    }
  }
}

// MARK: - Escape

@MainActor
@Suite struct SidePanelEscape {
  @Test(arguments: SidePanelPlace.allCases)
  func closesThePanelAndLeavesTheNextEscapeToTheContent(_ place: SidePanelPlace) async throws {
    try await withStage(place) { stage in
      try await stage.openOver()

      try stage.sendEscape()
      await stage.waitFor(panel: false)
      #expect(stage.model.openSidePanel == nil)
      #expect(!SidePanelKeys.closesPanel(try escape(in: stage.window)))
    }
  }

  @Test(arguments: SidePanelPlace.allCases)
  func reachesTheContentWhileThePanelIsBesideIt(_ place: SidePanelPlace) async throws {
    try await withStage(place, wide: true, stored: [place.key: true]) { stage in
      await stage.waitFor(panel: true)

      try stage.sendEscape()
      await stage.rest()

      #expect(!SidePanelKeys.closesPanel(try escape(in: stage.window)))
      #expect(stage.showsPanel)
    }
  }

  @Test func reachesAnotherWindowAndLeavesThePanelOpen() async throws {
    try await withStage(.session) { stage in
      try await stage.openOver()
      let other = NSWindow(
        contentRect: NSRect(x: 0, y: 0, width: 100, height: 100), styleMask: [.titled], backing: .buffered, defer: false
      )
      other.isReleasedWhenClosed = false
      defer { other.close() }
      let probe = FocusProbe(frame: NSRect(x: 0, y: 0, width: 100, height: 100))
      other.contentView = probe
      try #require(other.makeFirstResponder(probe))

      NSApp.sendEvent(try escape(in: other))
      await stage.rest()

      #expect(!SidePanelKeys.closesPanel(try escape(in: other)))
      #expect(stage.showsPanel)
    }
  }

  /// `closesPanel` is asked in the open panel's window, so only the key decides its answer.
  @Test(
    arguments: [
      (.keyDown, TerminalWake.escapeCode, [], true), (.keyDown, TerminalWake.escapeCode, .capsLock, true),
      // Fn changes no key that the terminal sends, so Fn+Escape would reach Claude as Escape.
      (.keyDown, TerminalWake.escapeCode, .function, true),
      (.keyDown, TerminalWake.escapeCode, .command, false), (.keyDown, TerminalWake.escapeCode, .option, false),
      (.keyDown, TerminalWake.escapeCode, .control, false), (.keyDown, TerminalWake.escapeCode, .shift, false),
      (.keyUp, TerminalWake.escapeCode, [], false), (.keyDown, 38, [], false),
    ] as [(NSEvent.EventType, UInt16, NSEvent.ModifierFlags, Bool)])
  func onlyAPressOfEscapeWithoutAModifierClosesThePanel(
    _ type: NSEvent.EventType, _ code: UInt16, _ flags: NSEvent.ModifierFlags, _ closes: Bool
  ) async throws {
    try await withStage(.session) { stage in
      try await stage.openOver()
      try #require(stage.window.makeFirstResponder(stage.probe))
      let characters = code == TerminalWake.escapeCode ? "\u{1B}" : "j"
      let event = try #require(NSEvent.key(type, characters, code: code, flags: flags, in: stage.window))

      #expect(SidePanelKeys.closesPanel(event) == closes)
    }
  }

  /// A terminal is not an `NSTextView`, so a check that knows only text views would miss it.
  @Test(arguments: [false, true])
  func isLeftToAnInputMethodThatComposes(inTheTerminal: Bool) async throws {
    try await withStage(.session) { stage in
      try await stage.openOver()
      let field = NSTextView(frame: NSRect(x: 500, y: 500, width: 100, height: 60))
      stage.window.contentView?.addSubview(field)
      let view: NSView & NSTextInputClient = inTheTerminal ? stage.terminal.terminal : field
      try #require(stage.window.makeFirstResponder(view))
      let event = try escape(in: stage.window)

      view.setMarkedText(
        "に", selectedRange: NSRange(location: 1, length: 0),
        replacementRange: NSRange(location: NSNotFound, length: 0))
      try #require(view.hasMarkedText())
      #expect(!SidePanelKeys.closesPanel(event))
      #expect(stage.showsPanel)

      view.unmarkText()
      try #require(!view.hasMarkedText())
      #expect(SidePanelKeys.closesPanel(event))
    }
  }

  /// The repeats come after the panel closed, when the terminal can have the focus again.
  @Test func theRepeatsOfThePressThatClosedThePanelStayFromTheContent() async throws {
    try await withStage(.session) { stage in
      try await stage.openOver()
      // Every window shares the record of the last press, so no `await` lets another test press Escape in between.
      #expect(SidePanelKeys.closesPanel(try escape(in: stage.window)))
      #expect(stage.model.openSidePanel == nil)
      #expect(SidePanelKeys.closesPanel(try escape(isRepeat: true, in: stage.window)))

      #expect(!SidePanelKeys.closesPanel(try escape(in: stage.window)))
      #expect(!SidePanelKeys.closesPanel(try escape(isRepeat: true, in: stage.window)))
    }
  }
}

@MainActor
@Suite struct SidePanelEscapeRepeat {
  /// The key can repeat after the user moves to another window.
  @Test(arguments: [(true, true), (false, false)])
  func aRepeatStaysFromTheContentOnlyInTheWindowWhosePanelClosed(sameWindow: Bool, consumed: Bool) async throws {
    try await withStage(.session) { stage in
      try await stage.openOver()
      let other = NSWindow(
        contentRect: NSRect(x: 0, y: 0, width: 100, height: 100), styleMask: [.titled], backing: .buffered, defer: false
      )
      other.isReleasedWhenClosed = false
      defer { other.close() }
      // Every window shares the record of the last press, so no `await` lets another test press Escape in between.
      try #require(SidePanelKeys.closesPanel(try escape(in: stage.window)))

      let window = sameWindow ? stage.window : other
      #expect(SidePanelKeys.closesPanel(try escape(isRepeat: true, in: window)) == consumed)
    }
  }
}

@MainActor
@Suite struct SidePanelFocus {
  private func noteField(_ stage: Stage) throws -> NSTextField { try stage.noteField() }

  /// The setting decides whether the panel then shows beside the content.
  @Test(arguments: [false, true])
  func theTerminalGetsTheFocusBackWhenThePanelGetsRoomBeside(stored: Bool) async throws {
    try await withStage(.session, stored: ["sessionSidePanel": stored]) { stage in
      let terminal = stage.terminal.terminal
      try #require(stage.window.makeFirstResponder(terminal))
      try await stage.openOver()
      try stage.focusInsidePanel()

      stage.setWide(true)
      await settle { stage.model.openSidePanel == nil && stage.window.firstResponder === terminal }

      #expect(stage.model.openSidePanel == nil)
      #expect(stage.window.firstResponder === terminal)
    }
  }

  @Test func theInboxListGetsTheFocusWhenThePanelGetsRoomBeside() async throws {
    try await withStage(.inboxCard) { stage in
      try await stage.openOver()
      let requests = stage.model.listFocusRequests
      try stage.focusInsidePanel()

      stage.setWide(true)
      await settle { stage.model.openSidePanel == nil }
      await stage.rest()

      #expect(stage.model.listFocusRequests == requests + 1)
    }
  }

  @Test func aViewOutsideThePanelKeepsTheFocusWhenThePanelGetsRoomBeside() async throws {
    try await withStage(.session) { stage in
      try #require(stage.window.makeFirstResponder(stage.terminal.terminal))
      try await stage.openOver()
      try #require(stage.window.makeFirstResponder(stage.probe))

      stage.setWide(true)
      await settle { stage.model.openSidePanel == nil }
      await stage.rest()

      #expect(stage.window.firstResponder === stage.probe)
    }
  }

  /// A long note makes the field's editor wider than the panel, past the edge that the cursor is not at.
  @Test(arguments: ["", String(repeating: "Ask Alex about it. ", count: 6)], [true, false])
  func theTerminalThatHadTheFocusGetsItBackFromTheNoteField(_ note: String, cursorAtEnd: Bool) async throws {
    try await withStage(.session) { stage in
      let terminal = stage.terminal.terminal
      try #require(stage.window.makeFirstResponder(terminal))
      try await stage.openOver()
      let field = try noteField(stage)
      try #require(stage.window.makeFirstResponder(field))
      let editor = try #require(field.currentEditor())
      editor.insertText(note)
      editor.selectedRange = NSRange(location: cursorAtEnd ? (note as NSString).length : 0, length: 0)
      editor.scrollRangeToVisible(editor.selectedRange)

      NSApp.sendEvent(try escape(in: stage.window))
      await stage.waitFor(panel: false)
      await settle { stage.window.firstResponder === terminal }

      #expect(stage.window.firstResponder === terminal)
    }
  }

  @Test func theInboxListGetsTheFocusWhenNoTerminalHadIt() async throws {
    try await withStage(.inboxCard) { stage in
      try await stage.openOver()
      let requests = stage.model.listFocusRequests

      try stage.sendEscape(from: try noteField(stage))
      await stage.waitFor(panel: false)

      #expect(stage.model.listFocusRequests == requests + 1)
    }
  }

  /// At an x of 600 the probe is between the panel's edges, as the Ask field of a decision card is.
  @Test(arguments: [0, 600] as [CGFloat])
  func aViewOutsideThePanelKeepsTheFocus(atX x: CGFloat) async throws {
    try await withStage(.inboxCard) { stage in
      stage.probe.setFrameOrigin(NSPoint(x: x, y: 500))
      try #require(stage.window.makeFirstResponder(stage.terminal.terminal))
      try await stage.openOver()
      let requests = stage.model.listFocusRequests

      try stage.sendEscape()
      await stage.waitFor(panel: false)
      await stage.rest()

      #expect(stage.window.firstResponder === stage.probe)
      #expect(stage.model.listFocusRequests == requests)
    }
  }
}

// MARK: - The note field

/// How the view that shows the note field goes away before the field shows again.
enum NoteFieldChange: CaseIterable, Sendable {
  case widen, narrow, escape, button, otherSession
}

/// The field when sbd replies that it added "tell Alex", and what the field holds after the reply.
struct NoteReply: Sendable, CustomTestStringConvertible {
  let typed: String
  let checked: Bool
  let addedAsToDo: Bool
  let text: String
  let todo: Bool

  var testDescription: String { "\(typed), checked \(checked), added as a to-do \(addedAsToDo)" }
}

@MainActor
@Suite struct SidePanelNoteDraft {
  private static let text = "Save the refund example"

  /// The next note starts as a plain one. Text that was typed while sbd added the note stays, with its checkbox. A
  /// checkbox that changed in that time stays as well.
  @Test(arguments: [
    NoteReply(typed: " tell Alex ", checked: true, addedAsToDo: true, text: "", todo: false),
    NoteReply(typed: "tell Alex", checked: false, addedAsToDo: false, text: "", todo: false),
    NoteReply(typed: "tell Alex", checked: true, addedAsToDo: false, text: "", todo: true),
    NoteReply(typed: "tell Alex", checked: false, addedAsToDo: true, text: "", todo: false),
    NoteReply(typed: "the flag is on", checked: true, addedAsToDo: true, text: "the flag is on", todo: true),
    NoteReply(typed: "the flag is on", checked: true, addedAsToDo: false, text: "the flag is on", todo: true),
    NoteReply(typed: "the flag is on", checked: false, addedAsToDo: true, text: "the flag is on", todo: false),
  ])
  func anAddedNoteEndsItsDraft(_ reply: NoteReply) {
    let draft = NoteDraft()
    draft.text = reply.typed
    draft.todo = reply.checked

    draft.added("tell Alex", todo: reply.addedAsToDo)

    #expect(draft.text == reply.text)
    #expect(draft.todo == reply.todo)
  }

  /// Shows the field, runs `typing`, replaces the field's view as `change` says, and shows the field again.
  private func afterChange(
    _ change: NoteFieldChange, in place: SidePanelPlace, typing: (Stage) throws -> Void,
    _ check: (Stage) throws -> Void
  ) async throws {
    try await withStage(place, wide: change == .narrow, stored: [place.key: true]) { stage in
      if change == .narrow { await stage.waitFor(panel: true) } else { try await stage.openOver() }
      try typing(stage)

      switch change {
      case .widen:
        stage.setWide(true)
        await settle { stage.model.openSidePanel == nil }
        await stage.waitFor(panel: true)
      case .narrow:
        stage.setWide(false)
        await stage.waitFor(panel: false)
        try await stage.openOver()
      case .escape:
        try stage.sendEscape(from: try stage.noteField())
        await stage.waitFor(panel: false)
        await stage.restAfterClose()
        try await stage.openOver()
      case .button:
        stage.model.closeSidePanel()
        await stage.waitFor(panel: false)
        await stage.restAfterClose()
        try await stage.openOver()
      case .otherSession:
        stage.show(sessionWithNote("s2"))
        await settle { stage.model.openSidePanel == nil }
        stage.show(sessionWithNote())
        await stage.rest()
        try await stage.openOver()
      }

      try check(stage)
    }
  }

  @Test(arguments: SidePanelPlace.allCases, NoteFieldChange.allCases)
  func theTypedTextStays(_ place: SidePanelPlace, _ change: NoteFieldChange) async throws {
    try await afterChange(change, in: place) { stage in
      try stage.type(Self.text)
    } _: { stage in
      try #expect(stage.noteField().stringValue == Self.text)
    }
  }

  @Test(arguments: SidePanelPlace.allCases, [NoteFieldChange.widen, .escape])
  func theToDoCheckboxStaysChecked(_ place: SidePanelPlace, _ change: NoteFieldChange) async throws {
    try await afterChange(change, in: place) { stage in
      try #require(try stage.todoCheckbox().press())
      try #require(try stage.todoIsChecked())
    } _: { stage in
      try #expect(stage.todoIsChecked())
    }
  }

  @Test(arguments: SidePanelPlace.allCases)
  func anotherSessionsFieldStartsEmpty(_ place: SidePanelPlace) async throws {
    try await withStage(place) { stage in
      try await stage.openOver()
      try stage.type(Self.text)
      try #require(try stage.todoCheckbox().press())

      stage.show(sessionWithNote("s2"))
      await settle { stage.model.openSidePanel == nil }
      stage.model.openSidePanel = "s2"
      await stage.waitFor(panel: true)

      #expect(try stage.noteField().stringValue.isEmpty)
      #expect(try !stage.todoIsChecked())
    }
  }
}

// MARK: - The panel's width and text sizes

@MainActor
private final class OfferedWidth {
  var width: CGFloat = 0
}

@MainActor
@Suite struct SidePanelBesideWidth {
  /// The content takes the width that it is offered, as the Inbox's card does.
  @Test(arguments: [(580, 340), (581, 341), (700, 460), (579, 579)] as [(CGFloat, CGFloat)])
  func theContentBesideThePanelGetsTheViewsWidthLessThePanels(_ width: CGFloat, _ content: CGFloat) throws {
    let offered = OfferedWidth()
    let hosted = HostedView(
      SidePanelSplit(
        session: sessionWithNote(), showsBeside: true, placement: .constant(.over), contentMinWidth: { _ in 340 },
        focusContent: {}
      ) { width, _ in
        let _ = offered.width = width
        Color.clear.frame(maxWidth: .infinity, maxHeight: .infinity).accessibilityElement()
          .accessibilityLabel("content")
      }
      .frame(width: width, height: 600)
      .accessibilityElement(children: .contain).accessibilityLabel("pane")
      .environment(\.isWideWindow, true)
      .environmentObject(offlineModel()))
    let elements = hosted.elements
    let shown = try #require(elements.first { $0.label == "content" }?.frame)
    let pane = try #require(elements.first { $0.label == "pane" }?.frame)

    #expect(shown.width == content)
    #expect(offered.width == content)
    #expect(pane.width == width)
  }
}

@MainActor
@Suite struct SidePanelLargestText {
  private static let goal = "Stop expired coupons."
  private static let heading = "Note heading"

  private func session(level: Int) -> SessionSummary {
    var session = emptySession()
    session.goal = Self.goal
    session.notes = [noteFixture("n1", String(repeating: "#", count: level) + " " + Self.heading)]
    return session
  }

  private func height(of text: String, in hosted: HostedView) throws -> CGFloat {
    try #require(hosted.staticTexts(text).first?.frame, "\(text) does not show").height
  }

  @Test(arguments: 1...6)
  func aNotesHeadingIsNotTallerThanTheGoal(level: Int) throws {
    let hosted = HostedView(
      SidePanelView(session: session(level: level)).environmentObject(offlineModel())
        .frame(width: SidePanel.widthOver, height: 600))

    let heading = try height(of: Self.heading, in: hosted)
    let goal = try height(of: Self.goal, in: hosted)

    #expect(heading <= goal)
  }

  /// The popover has no goal to stay under.
  @Test func aNotesHeadingKeepsItsSizeInThePopover() throws {
    let hosted = HostedView(NotesPopover(session: session(level: 1)).environmentObject(offlineModel()))
    let title = NSHostingView(rootView: Text(verbatim: Self.heading).font(.title2.bold()).fixedSize()).fittingSize

    let heading = try height(of: Self.heading, in: hosted)

    #expect(abs(heading - title.height) < 1)
  }

  /// The sentence is wider than the column, so it wraps instead of ending in an ellipsis.
  @Test func theEmptyPanelsMessageShowsWholeInTheColumn() throws {
    let hosted = HostedView(
      SidePanelView(session: emptySession()).environmentObject(offlineModel()).frame(
        width: SidePanel.width, height: 600))
    let message = try #require(hosted.staticTexts(SidePanel.empty).first?.frame)
    let line = NSHostingView(rootView: Text(verbatim: "No").secondaryText().fixedSize()).fittingSize.height

    #expect(message.width <= SidePanel.width - 20)
    #expect(message.height > line * 1.5)
  }
}
