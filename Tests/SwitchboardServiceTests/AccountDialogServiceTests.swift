import Foundation
import SwitchboardCore
import Testing

@testable import SwitchboardService

/// What sbd does with one capture of a moved session's Claude pane, and with a paste that started before the
/// account card opened.
@Suite struct AccountDialogServiceTests {
  static let login = "user@example.com"
  static let copyItem = "Copy to \(login) and continue"
  static let wholeCopy = ["  ❯ \(copyItem)"]
  static let wrappedCopy = ["  ❯ Copy to \(login) and", "    continue"]

  /// The screen of Claude Code 2.1.345's account dialog with the given rows for its Copy item.
  static func dialogScreen(copy: [String] = wholeCopy) -> String {
    let head = [
      "⏺ Done: first", String(repeating: "▔", count: 60), "  This session belongs to another account", "",
      "  Started as    another account", "  Logged in as  \(login)", "", "    Exit Claude Code", "    Change login",
    ]
    return (head + copy + ["", "", "  enter to confirm · esc to exit"]).joined(separator: "\n")
  }

  /// The screen of claude's empty prompt box.
  static let promptScreen: String = {
    let rule = String(repeating: "─", count: 60)
    return ["⏺ Done: first", rule, "❯\u{A0}", rule, "  ? for shortcuts"].joined(separator: "\n")
  }()

  /// Adds a session that sbd moved to another account and resumed without a prompt, whose claude reported
  /// SessionStart. It returns the launch.
  static func movedAndResumed(_ service: Service) throws -> Int64 {
    let s = Session(id: "s1", name: "t", cwd: "/tmp", branch: nil, claudeSessionId: "c-s1", model: nil, created: 0)
    try service.store.save(s)
    return try service.queue.sync {
      service.entries["s1"] = Service.Entry(session: s)
      service.record("s1", "account-moved", ["from": "/accounts/.claude-work", "to": "/accounts/.claude-max"])
      service.record("s1", "resumed", ["trigger": .string(LaunchTrigger.send.rawValue)])
      service.record("s1", "SessionStart", ["source": "resume"])
      return try #require(service.entries["s1"]?.facts.lastLaunch)
    }
  }

  static func accountCard(_ service: Service) -> Card? { service.entries["s1"]?.facts.accountCard }

  @Test func aCaptureOfTheDialogOpensTheCard() throws {
    try withService { service, _ in
      let launch = try Self.movedAndResumed(service)

      let card = service.queue.sync {
        service.noteAccountDialog("s1", launch: launch, screen: Self.dialogScreen())
        return Self.accountCard(service)
      }

      #expect(card?.accountDialog?.copyItem == Self.copyItem)
    }
  }

  /// A narrow pane wraps the Copy item, so the card offers no Copy. A wider pane draws the item whole, and the
  /// next capture must give the card that menu.
  @Test func aWiderCaptureGivesTheOpenCardItsCopyItem() throws {
    try withService { service, _ in
      let launch = try Self.movedAndResumed(service)
      let cards = service.queue.sync { () -> [Card?] in
        service.noteAccountDialog("s1", launch: launch, screen: Self.dialogScreen(copy: Self.wrappedCopy))
        let narrow = Self.accountCard(service)
        service.noteAccountDialog("s1", launch: launch, screen: Self.dialogScreen())
        return [narrow, Self.accountCard(service)]
      }
      let narrow = try #require(cards[0])
      let wide = try #require(cards[1])

      #expect(narrow.accountDialog?.copyItem == nil)
      #expect(wide.id == narrow.id)
      #expect(wide.accountDialog?.copyItem == Self.copyItem)
    }
  }

  /// Copy in the terminal starts the fork, whose SessionStart schedules the delivery while the card still holds
  /// every paste. The card's close must schedule the delivery again.
  @Test func aCardWhoseDialogLeftSchedulesTheQueuedMessages() throws {
    try withService { service, _ in
      let launch = try Self.movedAndResumed(service)
      let generations = service.queue.sync { () -> [Int?] in
        service.noteAccountDialog("s1", launch: launch, screen: Self.dialogScreen())
        service.entries["s1"]?.pending = [Service.QueuedMessage(text: "next", sent: nil)]
        let before = service.entries["s1"]?.deliveryGeneration
        service.noteAccountDialog("s1", launch: launch, screen: Self.promptScreen)
        let afterOneMiss = service.entries["s1"]?.deliveryGeneration
        service.noteAccountDialog("s1", launch: launch, screen: Self.promptScreen)
        let closed = Self.accountCard(service) == nil ? service.entries["s1"]?.deliveryGeneration : nil
        // The scheduled delivery would paste into a pane that the test never made.
        service.entries["s1"]?.pending = []
        return [before, afterOneMiss, closed]
      }
      let before = try #require(generations[0])

      #expect(generations[1] == before)
      #expect(generations[2] == before + 1)
    }
  }

  /// The paste queue reads the prompt box before the state queue starts the paste. Claude can draw the dialog,
  /// and the tick can open its card, between the two.
  @Test func aCardThatOpenedAfterThePasteWasScheduledHoldsThePaste() throws {
    try withService { service, _ in
      let launch = try Self.movedAndResumed(service)
      let result = service.queue.sync { () -> (started: Bool, pending: [String], pasting: Bool) in
        service.noteAccountDialog("s1", launch: launch, screen: Self.dialogScreen())
        let started = service.startPaste("s1", Service.QueuedMessage(text: "next", sent: nil))
        let pending = service.entries["s1"]?.pending.map(\.text) ?? []
        service.entries["s1"]?.pending = []
        let pasting = (try? service.store.events(session: "s1").contains { $0.kind == "pasting" }) ?? true
        return (started, pending, pasting)
      }

      #expect(!result.started)
      #expect(result.pending == ["next"])
      #expect(!result.pasting)
    }
  }
}
