import AppKit
import SwiftUI
import SwitchboardCore
import Testing

@testable import SwitchboardApp

/// The sidebar's Conversations section, whose header starts a Manager conversation.
@MainActor
@Suite struct ConversationsSectionTests {
  /// `HostedView` cannot walk a `List`'s rows, whose accessibility objects have no `accessibilityChildren` key. A
  /// stack lays out the section's header and rows instead.
  func host(_ model: BoardModel) -> HostedView {
    HostedView(VStack { ConversationsSection(activeAccount: "", removableSelection: 0) }.environmentObject(model))
  }

  @Test func withNoConversationsTheHeaderStillStartsOne() async throws {
    let (model, sent) = recordingModel([needsItem("w", state: .working)])
    #expect(model.sidebarConversations.isEmpty)
    let hosted = host(model)

    let button = try #require(hosted.buttons(naming: "New Manager conversation").first)
    #expect(button.press())
    await sent.wait(for: "manager")
    #expect(sent.value.first { $0.op == "manager" }?.args["new"] == .bool(true))
  }

  /// A sidebar `List` gives an empty section's header a row of its own.
  @Test func aSidebarListShowsTheHeaderOfNoConversations() throws {
    let (model, _) = recordingModel([needsItem("w", state: .working)])
    let host = NSHostingView(
      rootView: List { ConversationsSection(activeAccount: "", removableSelection: 0) }
        .listStyle(.sidebar)
        .frame(width: 300, height: 300)
        .environmentObject(model))
    let window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 300, height: 300), styleMask: [.titled], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = host
    host.layoutSubtreeIfNeeded()

    func outline(in view: NSView) -> NSOutlineView? {
      view as? NSOutlineView ?? view.subviews.lazy.compactMap(outline).first
    }
    let list = try #require(outline(in: host))
    #expect(list.numberOfRows == 1)
  }

  /// A chat of g1 named "Deploy plan".
  func deployPlanChat(pinned: Bool? = nil) -> SessionSummary {
    var c = chatItem("c", group: "g1", state: .working)
    c.name = "Deploy plan"
    c.pinned = pinned
    return c
  }

  /// The labels of the section's buttons, with sbd listing g1 as Infra.
  func buttonLabels(_ list: [SessionSummary]) -> [String] {
    let (model, _) = recordingModel(list)
    model.applyGroups([GroupSummary(SessionGroup(id: "g1", name: "Infra", created: 0), sessions: [])])
    let hosted = host(model)
    return hosted.elements.filter { $0.role == "AXButton" }.map(\.label)
  }

  @Test func thePinLabelsTitleAChatWithItsGroupAndAConversationWithItsBareName() {
    let labels = buttonLabels([needsItem("m", manager: true, state: .working), deployPlanChat()])

    #expect(labels.contains("Pin Infra chat: Deploy plan"))
    #expect(!labels.contains("Pin Deploy plan"))
    #expect(labels.contains("Pin m"))
    #expect(!labels.contains { $0.hasPrefix("Pin Manager") })
  }

  @Test func aPinnedChatRowNamesItsGroupInTheUnpinLabel() {
    #expect(buttonLabels([deployPlanChat(pinned: true)]).contains("Unpin Infra chat: Deploy plan"))
  }

  @Test func withConversationsTheHeaderShowsOnceWithTheirRows() throws {
    let (model, _) = recordingModel([needsItem("m", manager: true, state: .working)])
    let hosted = host(model)

    #expect(hosted.buttons(naming: "New Manager conversation").count == 1)
    #expect(!hosted.buttons(naming: "Pin m").isEmpty)
  }
}

/// Where a group chat shows its conversations (Decision 9): a column beside the terminals when the detail has room
/// for both, else a Conversations menu in the chat's header.
@Suite struct ConversationsSectionTestsColumnFit {
  /// The two terminals' minimum widths with the shell open.
  static let terminals = SessionView.claudeMinWidth + SessionView.shellMinWidth
  /// A 1024 pt window leaves this much for the detail beside the rail, the list, its divider, and the sheet's margin.
  static let detailAt1024 =
    1024 - Rail.width - WindowShell.listIdealWidth(isWideWindow: false) - 1 - WindowShell.sheetMargin

  @Test func theColumnIs200PointsWide() {
    #expect(GroupConversationsColumn.width == 200)
  }

  @Test func at1024TheColumnFitsBesideClaudeAlone() {
    #expect(GroupConversationsColumn.fits(width: Self.detailAt1024, beside: SessionView.claudeMinWidth))
    #expect(!GroupConversationsColumn.fits(width: Self.detailAt1024, beside: Self.terminals))
  }

  @Test func theColumnFitsAtExactlyItsWidthPlusTheTerminals() {
    #expect(
      GroupConversationsColumn.fits(width: GroupConversationsColumn.width + Self.terminals, beside: Self.terminals))
  }

  @Test func aDetailOnePointTooNarrowShowsTheMenu() {
    #expect(
      !GroupConversationsColumn.fits(width: GroupConversationsColumn.width + Self.terminals - 1, beside: Self.terminals)
    )
  }

  @Test func withTheShellClosedTheColumnFitsInANarrowerDetail() {
    #expect(GroupConversationsColumn.fits(width: 560, beside: SessionView.claudeMinWidth))
    #expect(!GroupConversationsColumn.fits(width: 560, beside: Self.terminals))
  }

  /// The column takes room before the side panel. At 1024 pt the side panel no longer fits beside the column and
  /// both terminals.
  @Test func theSidePanelDoesNotFitBesideTheColumnAndBothTerminalsAt1024() {
    #expect(!SidePanel.fits(width: Self.detailAt1024 - GroupConversationsColumn.width, beside: Self.terminals))
  }
}
