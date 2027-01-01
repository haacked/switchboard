import AppKit
import SwiftUI
import SwitchboardCore
import Testing

@testable import SwitchboardApp

private func conversation(_ id: String, unread: Int) -> SessionSummary {
  var s = needsItem(id, manager: true, state: .waiting)
  s.triage = nil
  s.activity = ChatActivity(replies: unread + 1, unread: unread, lastMessageAt: 10)
  return s
}

private func projectChat(_ id: String, unread: Int) -> SessionSummary {
  var s = conversation(id, unread: unread)
  s.manager = nil
  s.kind = .chat
  s.chat = "g1"
  return s
}

private func operatorChat(_ id: String, unread: Int) -> SessionSummary {
  var s = conversation(id, unread: unread)
  s.kind = .operatorChat
  return s
}

private let conversationsWith: [Named<@Sendable (Int) -> SessionSummary>] = [
  Named("a Manager conversation", { conversation("m", unread: $0) }),
  Named("a project chat", { projectChat("c", unread: $0) }),
  Named("the Operator chat", { operatorChat("oc", unread: $0) }),
]

@Suite struct RailMarkText {
  @Test(arguments: [(1, "1"), (42, "42"), (99, "99"), (100, "99+"), (1_000, "99+")])
  func aCountStopsAt99(_ count: Int, _ text: String) {
    #expect(RailMark.needsYou(count).text == text)
    #expect(RailMark.count(count).text == text)
  }

  @Test(arguments: [.none, .waits("Permission"), .unread] as [RailMark])
  func aMarkWithoutACountHasNoText(_ mark: RailMark) {
    #expect(mark.text == nil)
  }

  @Test(arguments: [(1, "1 item"), (4, "4 items"), (120, "120 items")])
  func voiceOverReadsTheItemsThatNeedYou(_ count: Int, _ spoken: String) {
    #expect(RailMark.needsYou(count).spoken == spoken)
  }

  @Test func voiceOverReadsNothingWithoutAMark() {
    #expect(RailMark.none.spoken.isEmpty)
  }

  @Test(arguments: [.count(3), .waits("Permission"), .unread] as [RailMark])
  func voiceOverReadsEveryOtherMark(_ mark: RailMark) {
    #expect(!mark.spoken.isEmpty)
  }

  @Test func voiceOverReadsWhyAConversationWaits() {
    #expect(RailMark.waits("Wants to push").spoken.contains("Wants to push"))
  }
}

@MainActor
@Suite struct RailMarkOfAView {
  @Test(arguments: [1, 3])
  func theInboxShowsHowManyItemsNeedYou(_ count: Int) {
    let model = appliedModel((0..<count).map { needsItem("s\($0)") })

    #expect(model.railMark(.inbox, now: 0) == .needsYou(count))
  }

  @Test func selfDrivingShowsItsCount() {
    let model = selfDrivingModel([reportFixture("aa01"), reportFixture("aa02")])

    #expect(model.railMark(.selfDriving, now: 0) == .count(2))
  }

  @Test(arguments: zip([0, 7], [.none, .count(7)] as [RailMark]))
  func aSourceShowsItsCount(_ count: Int, _ mark: RailMark) {
    var source = SourceDescriptor(
      id: "fixture", title: "Fixture", symbol: "shippingbox", kind: .extension,
      views: [.init(id: "open", title: "Open")], state: .ready)
    source.count = count
    let model = offlineModel()
    model.apply(itemSources: [source])

    #expect(model.railMark(.source("fixture"), now: 0) == mark)
  }

  @Test(arguments: MainView.allCases)
  func aViewWithNothingToSayHasNoMark(_ view: MainView) {
    #expect(selfDrivingModel().railMark(view, now: 0) == .none)
  }

  @Test(arguments: conversationsWith)
  func chatsShowsThatAConversationWaitsOnYou(_ make: Named<@Sendable (Int) -> SessionSummary>) throws {
    let waiting = try carded(make.value(0), kind: .permission)
    let reason = try #require(ChatMark(waiting).needsMeReason)

    #expect(appliedModel([waiting]).railMark(.chats, now: 0) == .waits(reason))
  }

  @Test(arguments: conversationsWith)
  func chatsShowsUnreadReplies(_ make: Named<@Sendable (Int) -> SessionSummary>) {
    #expect(appliedModel([make.value(2)]).railMark(.chats, now: 0) == .unread)
  }

  @Test(arguments: conversationsWith)
  func chatsShowsNothingOnceEveryReplyIsRead(_ make: Named<@Sendable (Int) -> SessionSummary>) {
    #expect(appliedModel([make.value(0)]).railMark(.chats, now: 0) == .none)
  }

  @Test func aConversationThatWaitsComesBeforeUnreadReplies() throws {
    let waiting = try carded(conversation("m", unread: 0), kind: .permission)
    let reason = try #require(ChatMark(waiting).needsMeReason)
    let model = appliedModel([projectChat("c", unread: 2), operatorChat("oc", unread: 1), waiting])

    #expect(model.railMark(.chats, now: 0) == .waits(reason))
  }

  @Test func aWorkSessionThatNeedsYouLeavesChatsUnmarked() throws {
    let model = appliedModel([try needsItem("a", waitingOn: .permission)])

    #expect(model.railMark(.chats, now: 0) == .none)
  }
}

@MainActor
@Suite struct RailLayout {
  @Test(arguments: MainView.allCases)
  func aBuiltInTitleFits(_ view: MainView) {
    let font = NSFont.systemFont(ofSize: RailLabel.titleSize * RailLabel.minimumTitleScale, weight: .medium)

    #expect((view.title as NSString).size(withAttributes: [.font: font]).width <= RailLabel.width)
  }

  /// The tabs' scroll view covers the room between the last tab and the account.
  @Test func theRoomUnderTheTabsDragsTheWindow() throws {
    let hosted = HostedView(Rail().environmentObject(offlineModel()).frame(width: Rail.width, height: 900))
    hosted.window.setContentSize(NSSize(width: Rail.width, height: 900))
    let host = try #require(hosted.window.contentView)
    host.layoutSubtreeIfNeeded()

    #expect(host.hitTest(NSPoint(x: Rail.width / 2, y: 300)) is WindowDragView)
  }
}

@MainActor
@Suite struct TitleBarButtonNames {
  @Test(arguments: ["Back", "Forward"])
  func voiceOverReadsTheTitleOfAnIconButton(_ title: String) {
    let buttons = HStack {
      NavButton(direction: .back)
      NavButton(direction: .forward)
    }
    let hosted = HostedView(buttons.headerButtons().environmentObject(offlineModel()))

    #expect(hosted.buttons(naming: title).count == 1)
  }
}

@MainActor
@Suite struct TitleBarDoubleClick {
  @Test(
    arguments: [
      ("Minimize", .minimize), ("None", .nothing), ("Maximize", .zoom), (nil, .zoom), ("", .zoom), ("Fill", .zoom),
    ] as [(String?, WindowDragView.DoubleClick)])
  func theSystemSettingPicksTheAction(_ setting: String?, _ action: WindowDragView.DoubleClick) {
    #expect(WindowDragView.DoubleClick(setting: setting) == action)
  }
}
